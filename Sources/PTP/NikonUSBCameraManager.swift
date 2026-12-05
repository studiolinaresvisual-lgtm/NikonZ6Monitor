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

/// Gestor USB (`ImageCaptureCore`) + bucle optimizado Live View PTP + AF táctil (`0x9205`)
/// + control de exposición (ISO, F/, Velocidad, EV, WB) y grabación de video (`0x920A`/`0x920B`).
@MainActor
final class NikonUSBCameraManager: NSObject, ObservableObject {

    // MARK: - Estado publicado para la interfaz
    @Published private(set) var connectionState: CameraConnectionState = .searching
    @Published private(set) var currentFrame: CGImage?
    @Published private(set) var frameTick: UInt64 = 0
    @Published private(set) var fps: Double = 0
    @Published private(set) var lastLatencyMs: Int = 0
    @Published private(set) var frameResolution: String = "—"
    @Published private(set) var logs: [String] = []
    @Published private(set) var isLiveViewRunning: Bool = false
    @Published private(set) var isRecordingMovie: Bool = false

    // Propiedades de exposición leídas directamente de la Nikon Z6 II
    @Published private(set) var cameraProperties: [NikonPTPProperty: CameraPropertyState] = [:]

    // Dimensiones del sensor reportadas en la cabecera Live View (para Touch AF 0x9205)
    private var activeSensorWidth: Int = 6048
    private var activeSensorHeight: Int = 4032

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

    private let decodeQueue = DispatchQueue(label: "com.nikonz6monitor.jpeg.decode", qos: .userInteractive)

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

    // MARK: - Control de Live View (con detección automática del formato 0xD1AC)

    func startLiveView(quality: LiveViewQuality? = nil) {
        if let quality { targetQuality = quality }
        guard let camera = connectedCamera else {
            log("No hay cámara conectada para iniciar Live View.")
            return
        }

        let cameraName = camera.name ?? "Nikon Z6 II"
        log("Consultando descriptor LiveViewImageSize (0xD1AC)…")

        // 1. Leer el tipo de dato real y valores soportados de 0xD1AC antes de escribirlo
        sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [NikonPTPProperty.liveViewImageSize.rawValue]) { [weak self] _, payload, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }

                let desiredPayload: Data
                if let desc = PTPDevicePropDescParser.parse(property: .liveViewImageSize, data: payload) {
                    let chosen: Int64
                    if self.targetQuality == .high, let maxVal = desc.supportedValues.max() {
                        chosen = maxVal
                    } else if let minVal = desc.supportedValues.min() {
                        chosen = minVal
                    } else {
                        chosen = Int64(self.targetQuality.rawValue)
                    }
                    self.log("0xD1AC soporta \(desc.supportedValues) (tipo \(desc.dataType)) → fijando \(chosen)")
                    desiredPayload = desc.dataType.encode(chosen)
                } else {
                    var fallback = self.targetQuality.rawValue
                    desiredPayload = Data(bytes: &fallback, count: 1)
                }

                // 2. Aplicar calidad de Live View
                self.sendPTP(
                    to: camera,
                    opcode: .setDevicePropValue,
                    parameters: [NikonPTPProperty.liveViewImageSize.rawValue],
                    outData: desiredPayload
                ) { [weak self] code, _, error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let error {
                            self.log("Aviso 0xD1AC: \(error.localizedDescription)")
                        } else {
                            self.log("Set 0xD1AC → \(self.formatCode(code))")
                        }

                        // 3. Iniciar Live View (0x9201)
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

                                // Leer ISO, Diafragma, Velocidad, EV y WB de la cámara
                                self.refreshCameraProperties()

                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                                    self?.requestNextFrame()
                                }
                            }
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

    // MARK: - Enfoque Táctil (Touch AF 0x9205 + 0x90C1)

    /// Coloca el punto de enfoque en la coordenada normalizada (0..1, 0..1) de la imagen
    /// y dispara el auto-foco en la Nikon Z6 II.
    func touchAutoFocus(normalizedX: CGFloat, normalizedY: CGFloat) {
        guard let camera = connectedCamera else { return }

        let clampedX = min(max(normalizedX, 0.02), 0.98)
        let clampedY = min(max(normalizedY, 0.02), 0.98)

        let sensorX = UInt32(clampedX * CGFloat(activeSensorWidth))
        let sensorY = UInt32(clampedY * CGFloat(activeSensorHeight))

        log("Touch AF → sensor (\(sensorX), \(sensorY)) de \(activeSensorWidth)×\(activeSensorHeight)")

        // 1. Mover zona de enfoque (0x9205 ChangeAfArea)
        sendPTP(to: camera, opcode: .changeAfArea, parameters: [sensorX, sensorY]) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.log("Error ChangeAfArea (0x9205): \(error.localizedDescription)")
                    return
                }
                self.log("ChangeAfArea (0x9205) → \(self.formatCode(code))")

                // 2. Ejecutar auto-foco en el nuevo punto (0x90C1 AfDrive)
                self.sendPTP(to: camera, opcode: .afDrive) { [weak self] afCode, _, afError in
                    Task { @MainActor [weak self] in
                        if let afError {
                            self?.log("Error AfDrive: \(afError.localizedDescription)")
                        } else {
                            self?.log("AfDrive (0x90C1) → \(self?.formatCode(afCode) ?? "—")")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Lectura y Modificación de Ajustes de la Cámara (ISO, F/, Velocidad, EV, WB)

    private let controllableProperties: [NikonPTPProperty] = [
        .exposureIndexISO,
        .fNumber,
        .shutterSpeed,
        .exposureBias,
        .whiteBalance
    ]

    func refreshCameraProperties() {
        guard let camera = connectedCamera else { return }
        for prop in controllableProperties {
            fetchPropertyDescriptor(prop, from: camera)
        }
    }

    private func fetchPropertyDescriptor(_ property: NikonPTPProperty, from camera: ICCameraDevice) {
        sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [property.rawValue]) { [weak self] code, payload, error in
            Task { @MainActor [weak self] in
                guard let self, error == nil else { return }
                if let parsed = PTPDevicePropDescParser.parse(property: property, data: payload) {
                    self.cameraProperties[property] = parsed
                } else if let code, code != PTPResponseCode.ok.rawValue {
                    self.log("Prop \(property.shortTitle) → \(self.formatCode(code))")
                }
            }
        }
    }

    func setCameraProperty(_ property: NikonPTPProperty, rawValue: Int64) {
        guard let camera = connectedCamera,
              let state = cameraProperties[property] else { return }

        let encoded = state.dataType.encode(rawValue)
        let label = PTPValueFormatter.format(property: property, rawValue: rawValue)
        log("Cambiando \(property.shortTitle) → \(label)…")

        sendPTP(
            to: camera,
            opcode: .setDevicePropValue,
            parameters: [property.rawValue],
            outData: encoded
        ) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.log("Error al cambiar \(property.shortTitle): \(error.localizedDescription)")
                } else {
                    self.log("Set \(property.shortTitle) → \(self.formatCode(code))")
                    // Refrescar el valor real confirmado por la cámara
                    self.fetchPropertyDescriptor(property, from: camera)
                }
            }
        }
    }

    // MARK: - Controles rápidos (AF, Foto, Grabación de Video)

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
        log("Disparando foto en tarjeta (0x9207)…")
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

    func toggleMovieRecording() {
        guard let camera = connectedCamera else { return }
        let starting = !isRecordingMovie
        let opcode: NikonPTPOpcode = starting ? .startMovieRecInCard : .endMovieRec
        log(starting ? "Iniciando grabación de video en tarjeta (0x920A)…" : "Deteniendo grabación de video (0x920B)…")

        sendPTP(to: camera, opcode: opcode) { [weak self] code, _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.log("Error REC video: \(error.localizedDescription)")
                    return
                }
                self.log("\(starting ? "StartMovieRec" : "EndMovieRec") → \(self.formatCode(code))")
                if code == nil || code == PTPResponseCode.ok.rawValue {
                    self.isRecordingMovie = starting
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

                if code == PTPResponseCode.deviceBusy.rawValue {
                    self.consecutiveBusyCount += 1
                    let backoff = min(0.02 * Double(self.consecutiveBusyCount), 0.12)
                    self.scheduleRetry(delay: backoff)
                    return
                }

                self.consecutiveBusyCount = 0
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0)

                // Pedimos el siguiente cuadro inmediatamente para solapar transferencia USB y decodificación JPEG
                self.requestNextFrame()

                guard !self.decodeInFlight, !payload.isEmpty else { return }
                self.decodeInFlight = true

                self.decodeQueue.async { [weak self] in
                    let extracted = LiveViewFrameExtractor.extractFrame(from: payload)
                    let cgImage = extracted.flatMap { LiveViewFrameExtractor.decodeCGImage(from: $0.jpegData) }

                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.decodeInFlight = false
                        if let extracted {
                            self.activeSensorWidth = extracted.sensorWidth
                            self.activeSensorHeight = extracted.sensorHeight
                        }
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
                self.isRecordingMovie = false
                self.requestInFlight = false
                self.connectedCamera = nil
                self.currentFrame = nil
                self.cameraProperties.removeAll()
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
            self.isRecordingMovie = false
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
                self.isRecordingMovie = false
                self.connectedCamera = nil
                self.currentFrame = nil
                self.cameraProperties.removeAll()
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
