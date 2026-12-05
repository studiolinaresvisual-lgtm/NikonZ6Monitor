import CoreGraphics
import Foundation
import ImageCaptureCore

enum CameraConnectionState: Equatable {
    case searching
    case connecting(String)
    case connected(String)
    case streaming(String)
    case error(String)

    var title: String {
        switch self {
        case .searching: return "Buscando Nikon Z6 II por USB…"
        case .connecting(let name): return "Conectando a \(name)…"
        case .connected(let name): return "\(name) lista"
        case .streaming(let name): return name
        case .error(let msg): return msg
        }
    }

    var isLive: Bool {
        if case .streaming = self { return true }
        return false
    }
}

/// Gestor principal USB (ImageCaptureCore) + bucle optimizado de Live View PTP para Nikon Z6 II.
@MainActor
final class NikonUSBCameraManager: NSObject, ObservableObject {

    // MARK: - Estado publicado para la interfaz
    @Published private(set) var connectionState: CameraConnectionState = .searching
    @Published private(set) var currentFrame: CGImage?
    @Published private(set) var fps: Double = 0
    @Published private(set) var lastLatencyMs: Int = 0
    @Published private(set) var frameResolution: String = "—"
    @Published private(set) var logs: [String] = []
    @Published private(set) var isLiveViewRunning: Bool = false

    // MARK: - Propiedades internas de ImageCaptureCore
    private var deviceBrowser: ICDeviceBrowser?
    private var connectedCamera: ICCameraDevice?
    private var transactionCounter: UInt32 = 1

    // Control del bucle de baja latencia
    private var shouldStreamLiveView: Bool = false
    private var requestInFlight: Bool = false
    private var decodeInFlight: Bool = false
    private var targetQuality: LiveViewQuality = .high
    private var consecutiveBusyCount: Int = 0

    // Cola dedicada para decodificación JPEG sin bloquear el hilo principal ni el bus USB
    private let decodeQueue = DispatchQueue(label: "com.nikonz6monitor.jpeg.decode", qos: .userInteractive)

    // Métricas de FPS
    private var framesInWindow: Int = 0
    private var fpsWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    // MARK: - Ciclo de vida

    func startDiscovery() {
        stopDiscovery()
        log("Iniciando búsqueda de cámara USB (ImageCaptureCore)…")
        connectionState = .searching

        let browser = ICDeviceBrowser()
        browser.delegate = self

        let maskRaw = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        if let mask = ICDeviceTypeMask(rawValue: maskRaw) {
            browser.browsedDeviceTypeMask = mask
        }

        self.deviceBrowser = browser

        // Solicitar permiso de control de cámara externa (iOS 14+) antes de iniciar el escaneo
        browser.requestControlAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.log("Autorización de control USB: \(status.rawValue)")
                browser.start()
                self.log("Escáner USB activo. Conecta tu Nikon Z6 II en modo MTP/PTP.")
            }
        }
    }

    func stopDiscovery() {
        stopLiveView()
        if let camera = connectedCamera {
            camera.requestCloseSession()
            connectedCamera = nil
        }
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
    }

    // MARK: - Control de Live View

    func startLiveView(quality: LiveViewQuality? = nil) {
        if let quality { targetQuality = quality }
        guard let camera = connectedCamera else {
            log("No hay cámara conectada para iniciar Live View.")
            return
        }

        let cameraName = camera.name ?? "Nikon Z6 II"
        log("Configurando calidad Live View (0xD1AC = \(targetQuality.rawValue))…")

        // 1. Subir calidad al máximo configurado (0xD1AC: 2 = XGA ~1024x680, 1 = VGA ~640x426)
        var sizeValue = targetQuality.rawValue
        let sizePayload = Data(bytes: &sizeValue, count: 1)

        sendPTP(
            to: camera,
            opcode: .setDevicePropValue,
            parameters: [NikonPTPProperty.liveViewImageSize.rawValue],
            outData: sizePayload
        ) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.log("Aviso al fijar 0xD1AC: \(error.localizedDescription) (continuando)")
                } else {
                    self.log("Respuesta 0xD1AC: \(self.formatCode(code))")
                }

                // 2. Iniciar Live View (0x9201)
                self.sendPTP(to: camera, opcode: .startLiveView) { [weak self] startCode, _, startError in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let startError {
                            self.log("Error en StartLiveView (0x9201): \(startError.localizedDescription)")
                            self.connectionState = .error("Error al iniciar Live View")
                            return
                        }

                        self.log("StartLiveView (0x9201) → \(self.formatCode(startCode))")
                        self.shouldStreamLiveView = true
                        self.isLiveViewRunning = true
                        self.consecutiveBusyCount = 0
                        self.framesInWindow = 0
                        self.fpsWindowStart = CFAbsoluteTimeGetCurrent()
                        self.connectionState = .streaming(cameraName)

                        // Pequeña pausa inicial de 120 ms para que el sensor abra el buffer Live View
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                            self?.requestNextFrame()
                        }
                    }
                }
            }
        }
    }

    func stopLiveView() {
        shouldStreamLiveView = false
        isLiveViewRunning = false
        requestInFlight = false
        fps = 0

        guard let camera = connectedCamera else { return }
        log("Deteniendo Live View (0x9202)…")
        sendPTP(to: camera, opcode: .endLiveView) { [weak self] code, _, _ in
            Task { @MainActor [weak self] in
                self?.log("EndLiveView (0x9202) → \(self?.formatCode(code) ?? "—")")
                if let name = self?.connectedCamera?.name {
                    self?.connectionState = .connected(name)
                }
            }
        }
    }

    func updateLiveViewQuality(_ quality: LiveViewQuality) {
        guard targetQuality != quality else { return }
        targetQuality = quality
        if isLiveViewRunning {
            stopLiveView()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.startLiveView(quality: quality)
            }
        }
    }

    // MARK: - Controles rápidos (AF y Disparo)

    func triggerAutoFocus() {
        guard let camera = connectedCamera else { return }
        log("Enviando Auto-Foco (0x90C1)…")
        sendPTP(to: camera, opcode: .afDrive) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.log("Error AF: \(error.localizedDescription)")
                } else {
                    self?.log("AF (0x90C1) → \(self?.formatCode(code) ?? "—")")
                }
            }
        }
    }

    func triggerCapture() {
        guard let camera = connectedCamera else { return }
        log("Disparando foto en tarjeta SD/CFexpress (0x9207)…")
        // Parámetro 1 = 0xFFFFFFFF (sin AF previo para respuesta rápida), Parámetro 2 = 0 (guardar en tarjeta)
        sendPTP(to: camera, opcode: .initiateCaptureRecInMedia, parameters: [0xFFFFFFFF, 0x00000000]) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.log("Error disparo: \(error.localizedDescription)")
                } else {
                    self?.log("Disparo (0x9207) → \(self?.formatCode(code) ?? "—")")
                }
            }
        }
    }

    // MARK: - Bucle optimizado de baja latencia (0x9203)

    private func requestNextFrame() {
        guard shouldStreamLiveView, !requestInFlight, let camera = connectedCamera else { return }
        requestInFlight = true
        let startTime = CFAbsoluteTimeGetCurrent()

        sendPTP(to: camera, opcode: .getLiveViewImage) { [weak self] code, payload, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.requestInFlight = false

                guard self.shouldStreamLiveView else { return }

                if let error {
                    self.log("Error en GetLiveViewImage: \(error.localizedDescription)")
                    self.scheduleRetry(delay: 0.15)
                    return
                }

                // Si la cámara responde Busy (0x2019), esperar brevemente sin saturar el bus USB
                if code == PTPResponseCode.deviceBusy.rawValue {
                    self.consecutiveBusyCount += 1
                    let backoff = min(0.02 * Double(self.consecutiveBusyCount), 0.12)
                    self.scheduleRetry(delay: backoff)
                    return
                }

                self.consecutiveBusyCount = 0
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0)

                // Disparamos la siguiente petición USB INMEDIATAMENTE para solapar red USB y decodificación JPEG
                self.requestNextFrame()

                // Política drop-old-frames: si aún estamos decodificando el cuadro anterior, descartamos este
                guard !self.decodeInFlight, !payload.isEmpty else { return }
                self.decodeInFlight = true

                self.decodeQueue.async { [weak self] in
                    let cgImage: CGImage?
                    if let jpegData = LiveViewFrameExtractor.extractJPEGData(from: payload) {
                        cgImage = LiveViewFrameExtractor.decodeCGImage(from: jpegData)
                    } else {
                        cgImage = nil
                    }

                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.decodeInFlight = false
                        if let cgImage {
                            self.currentFrame = cgImage
                            self.lastLatencyMs = elapsedMs
                            self.frameResolution = "\(cgImage.width) × \(cgImage.height)"
                            self.updateFPSCounter()
                        }
                    }
                }
            }
        }
    }

    private func scheduleRetry(delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.requestNextFrame()
        }
    }

    private func updateFPSCounter() {
        framesInWindow += 1
        let now = CFAbsoluteTimeGetCurrent()
        let delta = now - fpsWindowStart
        if delta >= 0.5 {
            fps = Double(framesInWindow) / delta
            framesInWindow = 0
            fpsWindowStart = now
        }
    }

    // MARK: - Envío de comandos PTP sobre ImageCaptureCore

    private func nextTransactionID() -> UInt32 {
        defer {
            transactionCounter = transactionCounter == UInt32.max ? 1 : transactionCounter + 1
        }
        return transactionCounter
    }

    private func sendPTP(
        to camera: ICCameraDevice,
        opcode: NikonPTPOpcode,
        parameters: [UInt32] = [],
        outData: Data? = nil,
        completion: @escaping (UInt16?, Data, Error?) -> Void
    ) {
        let txID = nextTransactionID()
        let command = PTPCommandBuilder.makeCommand(
            opcode: opcode,
            transactionID: txID,
            parameters: parameters
        )

        camera.requestSendPTPCommand(command, outData: outData) { firstData, secondData, error in
            if let error {
                completion(nil, Data(), error)
                return
            }
            let parsed = PTPResponseParser.separateResponseAndPayload(first: firstData, second: secondData)
            completion(parsed.responseCode, parsed.payload, nil)
        }
    }

    // MARK: - Logs de diagnóstico en pantalla

    func clearLogs() {
        logs.removeAll()
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let entry = "[\(formatter.string(from: Date()))] \(message)"
        logs.append(entry)
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
    }

    private func formatCode(_ raw: UInt16?) -> String {
        guard let raw else { return "sin código" }
        if let known = PTPResponseCode(rawValue: raw) {
            return known.description
        }
        return String(format: "0x%04X", raw)
    }
}

// MARK: - ICDeviceBrowserDelegate

extension NikonUSBCameraManager: ICDeviceBrowserDelegate {
    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let name = camera.name ?? "Cámara USB"
            self.log("Cámara detectada: \(name)")
            self.connectedCamera = camera
            camera.delegate = self
            self.connectionState = .connecting(name)
            camera.requestOpenSession()
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.connectedCamera == device {
                self.log("Cámara desconectada: \(device.name ?? "USB")")
                self.shouldStreamLiveView = false
                self.isLiveViewRunning = false
                self.requestInFlight = false
                self.connectedCamera = nil
                self.currentFrame = nil
                self.fps = 0
                self.frameResolution = "—"
                self.connectionState = .searching
            }
        }
    }
}

// MARK: - ICCameraDeviceDelegate

extension NikonUSBCameraManager: ICCameraDeviceDelegate {
    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let name = device.name ?? "Nikon Z6 II"
            if let error {
                self.log("Error abriendo sesión USB: \(error.localizedDescription)")
                self.connectionState = .error("No se pudo abrir sesión USB")
                return
            }
            self.log("Sesión USB abierta con \(name). Iniciando Live View automáticamente…")
            self.connectionState = .connected(name)
            self.startLiveView()
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.log("Sesión USB cerrada.")
            self.shouldStreamLiveView = false
            self.isLiveViewRunning = false
            self.requestInFlight = false
            if self.connectedCamera == device {
                self.connectionState = .searching
            }
        }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.connectedCamera == device {
                self.log("Dispositivo removido del bus USB.")
                self.shouldStreamLiveView = false
                self.isLiveViewRunning = false
                self.connectedCamera = nil
                self.currentFrame = nil
                self.connectionState = .searching
            }
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        Task { @MainActor [weak self] in
            self?.log("Catálogo de archivos de cámara listo.")
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, shouldGetThumbnailOf item: ICCameraItem) -> Bool { false }
    nonisolated func cameraDevice(_ camera: ICCameraDevice, shouldGetMetadataOf item: ICCameraItem) -> Bool { false }
}
