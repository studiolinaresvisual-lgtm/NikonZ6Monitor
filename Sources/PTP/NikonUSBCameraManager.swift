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
        case .searching: return "Buscando cámara USB…"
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

    var isConnectedOrStreaming: Bool {
        switch self {
        case .connected, .streaming: return true
        default: return false
        }
    }
}

/// Gestor USB (`ImageCaptureCore`) optimizado para máximo rendimiento y control físico libre en cámara:
/// - Mantiene la Nikon Z6 II en su modo nativo de cámara (sin bloquear diales ni botón REC físico con Host Mode `0x90C2 = 1`).
/// - Dedica el 100 % del ancho de banda USB al flujo Live View (`0x9203`) con política *drop-old-frames*.
/// - Limpieza instantánea de estado al desconectar el cable USB.
@MainActor
final class NikonUSBCameraManager: NSObject, ObservableObject {

    // MARK: - Estado publicado
    @Published private(set) var connectionState: CameraConnectionState = .searching
    @Published private(set) var currentFrame: CGImage?
    @Published private(set) var frameTick: UInt64 = 0
    @Published private(set) var fps: Double = 0
    @Published private(set) var lastLatencyMs: Int = 0
    @Published private(set) var frameResolution: String = "—"
    @Published private(set) var logs: [String] = []
    @Published private(set) var isLiveViewRunning: Bool = false

    // MARK: - ImageCaptureCore y Cola Serializada USB
    private var deviceBrowser: ICDeviceBrowser?
    private var connectedCamera: ICCameraDevice?
    private var transactionCounter: UInt32 = 1

    private var shouldStreamLiveView: Bool = false
    private var usbBusy: Bool = false
    private var decodeInFlight: Bool = false
    private var targetQuality: LiveViewQuality = .high
    private var consecutiveBusyCount: Int = 0
    private var consecutiveErrorCount: Int = 0

    private var priorityQueue: [(@escaping () -> Void) -> Void] = []

    private let decodeQueue = DispatchQueue(label: "com.monitorflow.jpeg.decode", qos: .userInteractive)

    private var framesInWindow: Int = 0
    private var fpsWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    // MARK: - Ciclo de vida y Desconexión Limpia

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

        browser.requestControlAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.log("Autorización USB: \(status.rawValue)")
                browser.start()
            }
        }
    }

    func stopDiscovery() {
        let cam = connectedCamera
        resetDisconnectedState(keepBrowser: false)
        if let cam {
            cam.requestCloseSession()
        }
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
    }

    /// Limpia TODO el estado de UI, caché de frames y cola USB de inmediato al desconectar.
    private func resetDisconnectedState(keepBrowser: Bool) {
        shouldStreamLiveView = false
        isLiveViewRunning = false
        usbBusy = false
        decodeInFlight = false
        consecutiveBusyCount = 0
        consecutiveErrorCount = 0
        priorityQueue.removeAll()
        connectedCamera = nil
        currentFrame = nil
        fps = 0
        lastLatencyMs = 0
        frameResolution = "—"
        if keepBrowser {
            connectionState = .searching
        }
    }

    // MARK: - Cola Serializada USB

    private func enqueuePriority(_ action: @escaping (@escaping () -> Void) -> Void) {
        priorityQueue.append(action)
        drainNextUSBAction()
    }

    private func drainNextUSBAction() {
        guard !usbBusy, connectedCamera != nil else { return }

        if !priorityQueue.isEmpty {
            let nextAction = priorityQueue.removeFirst()
            usbBusy = true
            nextAction { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.usbBusy = false
                    self.drainNextUSBAction()
                }
            }
            return
        }

        if shouldStreamLiveView {
            pullNextLiveViewFrame()
        }
    }

    // MARK: - Live View en Modo Nativo de Cámara (Sin Bloquear Controles Físicos)

    func startLiveView(quality: LiveViewQuality? = nil) {
        if let quality { targetQuality = quality }
        guard let camera = connectedCamera else { return }
        let cameraName = camera.name ?? "Cámara USB"

        // Paso 1: Asegurar Camera Mode (0x90C2 = 0) para que todos los diales y el botón REC de la cámara funcionen libremente
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: .changeCameraMode, parameters: [0]) { code, _, _ in
                Task { @MainActor [weak self] in
                    self?.log("Modo físico de cámara libre (0x90C2=0) → \(self?.formatCode(code) ?? "—")")
                    done()
                }
            }
        }

        // Paso 2: Configurar calidad Live View (0xD1AC) usando el formato exacto del firmware
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [NikonPTPProperty.liveViewImageSize.rawValue]) { _, payload, _ in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    let desiredPayload: Data
                    if let desc = PTPDevicePropDescParser.parse(property: .liveViewImageSize, data: payload) {
                        let chosen = (self.targetQuality == .high)
                            ? (desc.supportedValues.max() ?? Int64(self.targetQuality.rawValue))
                            : (desc.supportedValues.min() ?? Int64(self.targetQuality.rawValue))
                        self.log("0xD1AC soporta \(desc.supportedValues) → fijando \(chosen)")
                        desiredPayload = desc.dataType.encode(chosen)
                    } else {
                        var fallback = self.targetQuality.rawValue
                        desiredPayload = Data(bytes: &fallback, count: 1)
                    }

                    self.sendPTP(
                        to: camera,
                        opcode: .setDevicePropValue,
                        parameters: [NikonPTPProperty.liveViewImageSize.rawValue],
                        outData: desiredPayload
                    ) { setCode, _, _ in
                        Task { @MainActor [weak self] in
                            self?.log("Set 0xD1AC → \(self?.formatCode(setCode) ?? "—")")
                            done()
                        }
                    }
                }
            }
        }

        // Paso 3: Iniciar Live View (0x9201) y dedicar el 100 % del bus USB a los fotogramas
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: .startLiveView) { startCode, _, startError in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    if let startError {
                        self.log("Error StartLiveView: \(startError.localizedDescription)")
                        self.connectionState = .error("Error al iniciar Live View")
                        done()
                        return
                    }
                    self.log("StartLiveView (0x9201) → \(self.formatCode(startCode))")
                    self.shouldStreamLiveView = true
                    self.isLiveViewRunning = true
                    self.consecutiveBusyCount = 0
                    self.consecutiveErrorCount = 0
                    self.framesInWindow = 0
                    self.fpsWindowStart = CFAbsoluteTimeGetCurrent()
                    self.connectionState = .streaming(cameraName)

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                        done()
                    }
                }
            }
        }
    }

    func stopLiveView() {
        shouldStreamLiveView = false
        isLiveViewRunning = false
        fps = 0
        guard let camera = connectedCamera else { return }
        enqueuePriority { [weak self] done in
            self?.sendPTP(to: camera, opcode: .endLiveView) { code, _, _ in
                Task { @MainActor [weak self] in
                    self?.log("EndLiveView (0x9202) → \(self?.formatCode(code) ?? "—")")
                    if let name = self?.connectedCamera?.name {
                        self?.connectionState = .connected(name)
                    }
                    done()
                }
            }
        }
    }

    func updateLiveViewQuality(_ quality: LiveViewQuality) {
        guard targetQuality != quality else { return }
        targetQuality = quality
        if isLiveViewRunning {
            stopLiveView()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.startLiveView(quality: quality)
            }
        }
    }

    // MARK: - Bucle Live View de Máximo Rendimiento (0x9203)

    private func pullNextLiveViewFrame() {
        guard shouldStreamLiveView, !usbBusy, let camera = connectedCamera else { return }
        usbBusy = true
        let startTime = CFAbsoluteTimeGetCurrent()

        sendPTP(to: camera, opcode: .getLiveViewImage) { [weak self] code, payload, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.usbBusy = false

                guard self.shouldStreamLiveView, self.connectedCamera != nil else { return }

                if let error {
                    self.consecutiveErrorCount += 1
                    self.log("Error USB LiveView (\(self.consecutiveErrorCount)): \(error.localizedDescription)")
                    if self.consecutiveErrorCount >= 4 {
                        self.log("Conexión USB perdida — limpiando interfaz.")
                        self.resetDisconnectedState(keepBrowser: true)
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        self?.drainNextUSBAction()
                    }
                    return
                }

                self.consecutiveErrorCount = 0

                if code == PTPResponseCode.deviceBusy.rawValue {
                    self.consecutiveBusyCount += 1
                    let backoff = min(0.02 * Double(self.consecutiveBusyCount), 0.10)
                    DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { [weak self] in
                        self?.drainNextUSBAction()
                    }
                    return
                }

                self.consecutiveBusyCount = 0
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0)

                // Pedir el siguiente fotograma de inmediato para solapar USB y decodificación JPEG
                self.drainNextUSBAction()

                guard !self.decodeInFlight, !payload.isEmpty else { return }
                self.decodeInFlight = true

                self.decodeQueue.async { [weak self] in
                    let extracted = LiveViewFrameExtractor.extractFrame(from: payload)
                    let cgImage = extracted.flatMap { LiveViewFrameExtractor.decodeCGImage(from: $0.jpegData) }

                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.decodeInFlight = false
                        guard self.connectedCamera != nil, self.shouldStreamLiveView else { return }
                        if let cgImage {
                            self.currentFrame = cgImage
                            self.frameTick &+= 1
                            self.lastLatencyMs = elapsedMs
                            self.frameResolution = "\(cgImage.width) × \(cgImage.height)"
                            self.updateFPSCounter()
                        }
                    }
                }
            }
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

    // MARK: - Logs de diagnóstico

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
            if self.connectedCamera == device || self.connectedCamera == nil {
                self.log("Cámara desconectada: \(device.name ?? "USB")")
                self.resetDisconnectedState(keepBrowser: true)
            }
        }
    }
}

// MARK: - ICCameraDeviceDelegate

extension NikonUSBCameraManager: ICCameraDeviceDelegate {
    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let name = device.name ?? "Cámara USB"
            if let error {
                self.log("Error abriendo sesión USB: \(error.localizedDescription)")
                self.connectionState = .error("No se pudo abrir sesión USB")
                return
            }
            self.log("Sesión USB abierta con \(name). Iniciando Live View con controles físicos libres…")
            self.connectionState = .connected(name)
            self.startLiveView()
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.log("Sesión USB cerrada.")
            if self.connectedCamera == device {
                self.resetDisconnectedState(keepBrowser: true)
            }
        }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.connectedCamera == device {
                self.log("Dispositivo removido del bus USB.")
                self.resetDisconnectedState(keepBrowser: true)
            }
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        Task { @MainActor [weak self] in
            self?.log("Catálogo de archivos listo.")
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
