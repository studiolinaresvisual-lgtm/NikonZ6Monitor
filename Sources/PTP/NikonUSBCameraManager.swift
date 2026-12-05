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

/// Gestor USB (`ImageCaptureCore`) con:
/// - Modo anfitrión Nikon (`0x90C2 = 1`) para control real de ISO, Diafragma, Velocidad, EV y WB en Foto Y Video (`0xD1A8..0xD1AB`).
/// - Cola prioritaria serializada para que ningún ajuste choque con el bucle `0x9203` (cero errores `DeviceBusy`).
/// - Limpieza instantánea de estado al desconectar el cable USB (sin controles colgados).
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
    @Published private(set) var isRecordingMovie: Bool = false
    @Published private(set) var isMovieMode: Bool = false
    @Published private(set) var hostModeActive: Bool = false

    /// Propiedades activas mapeadas a los 5 controles lógicos (VEL, F/, ISO, EV, WB).
    @Published private(set) var exposureStates: [ExposureControl: CameraPropertyState] = [:]

    private var activeSensorWidth: Int = 6048
    private var activeSensorHeight: Int = 4032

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

    /// Cola prioritaria: cualquier acción del usuario se ejecuta antes del siguiente cuadro `0x9203`.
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
            // Restaurar diales físicos de la cámara (Camera Mode = 0) al cerrar sesión
            let endCmd = PTPCommandBuilder.makeCommand(opcode: .changeCameraMode, transactionID: nextTransactionID(), parameters: [0])
            cam.requestSendPTPCommand(endCmd, outData: nil) { _, _, _ in
                cam.requestCloseSession()
            }
        }
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
    }

    /// Limpia TODO el estado de UI, caché de frames, controles y cola USB de inmediato al desconectar.
    private func resetDisconnectedState(keepBrowser: Bool) {
        shouldStreamLiveView = false
        isLiveViewRunning = false
        isRecordingMovie = false
        isMovieMode = false
        hostModeActive = false
        usbBusy = false
        decodeInFlight = false
        consecutiveBusyCount = 0
        consecutiveErrorCount = 0
        priorityQueue.removeAll()
        exposureStates.removeAll()
        connectedCamera = nil
        currentFrame = nil
        fps = 0
        lastLatencyMs = 0
        frameResolution = "—"
        if keepBrowser {
            connectionState = .searching
        }
    }

    // MARK: - Cola Serializada Prioritaria (Cero Colisiones USB)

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

    // MARK: - Inicialización: Host Mode (0x90C2) + Calidad 0xD1AC + Live View (0x9201)

    func startLiveView(quality: LiveViewQuality? = nil) {
        if let quality { targetQuality = quality }
        guard let camera = connectedCamera else { return }
        let cameraName = camera.name ?? "Cámara USB"

        // Paso 1: Activar Nikon Host Mode (0x90C2, param = 1) para que la Z6 II acepte cambios desde el iPhone
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.log("Activando modo control anfitrión (0x90C2 = 1)…")
            self.sendPTP(to: camera, opcode: .changeCameraMode, parameters: [1]) { code, _, error in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    if let error {
                        self.log("Aviso HostMode 0x90C2: \(error.localizedDescription)")
                    } else {
                        self.hostModeActive = (code == nil || code == PTPResponseCode.ok.rawValue)
                        self.log("HostMode (0x90C2) → \(self.formatCode(code))")
                    }
                    done()
                }
            }
        }

        // Paso 2: Leer LiveViewSelector (0xD1A6) para detectar si la cámara está en modo Foto (0) o Video (1)
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [NikonPTPProperty.liveViewSelector.rawValue]) { _, payload, _ in
                Task { @MainActor [weak self] in
                    if let self, let desc = PTPDevicePropDescParser.parse(property: .liveViewSelector, data: payload) {
                        self.isMovieMode = (desc.currentValue == 1)
                        self.log("Modo cámara detectado (0xD1A6): \(self.isMovieMode ? "VIDEO" : "FOTO")")
                    }
                    done()
                }
            }
        }

        // Paso 3: Configurar tamaño Live View (0xD1AC) usando el tipo de dato exacto reportado por el firmware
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

        // Paso 4: Iniciar Live View (0x9201) y cargar controles de exposición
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
                    self.refreshCameraProperties()

                    // Breve respiro de 100 ms para que el sensor abra el buffer Live View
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

    // MARK: - Lectura y Escritura Real de Controles de Cámara (Foto y Video)

    func refreshCameraProperties() {
        guard let camera = connectedCamera else { return }

        // Primero refrescamos el modo actual Foto/Video (0xD1A6)
        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [NikonPTPProperty.liveViewSelector.rawValue]) { _, payload, _ in
                Task { @MainActor [weak self] in
                    if let self, let desc = PTPDevicePropDescParser.parse(property: .liveViewSelector, data: payload) {
                        self.isMovieMode = (desc.currentValue == 1)
                    }
                    done()
                }
            }
        }

        // Luego leemos cada control usando la propiedad de Video (0xD1A8..AB) o Foto según el modo actual
        for control in ExposureControl.allCases {
            enqueuePriority { [weak self] done in
                guard let self else { done(); return }
                let primary = control.preferredProperty(isMovieMode: self.isMovieMode)
                self.sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [primary.rawValue]) { _, payload, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { done(); return }
                        if let parsed = PTPDevicePropDescParser.parse(property: primary, data: payload),
                           parsed.supportedValues.count > 1 || parsed.isWritable {
                            self.exposureStates[control] = parsed
                            done()
                            return
                        }

                        // Si la propiedad primaria no devolvió opciones, probar alternativa (Foto <-> Video)
                        if let fallback = control.fallbackProperty(isMovieMode: self.isMovieMode) {
                            self.sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [fallback.rawValue]) { _, fbPayload, _ in
                                Task { @MainActor [weak self] in
                                    if let self, let fbParsed = PTPDevicePropDescParser.parse(property: fallback, data: fbPayload) {
                                        self.exposureStates[control] = fbParsed
                                    }
                                    done()
                                }
                            }
                        } else {
                            done()
                        }
                    }
                }
            }
        }
    }

    func setExposureControl(_ control: ExposureControl, rawValue: Int64) {
        guard let camera = connectedCamera,
              let state = exposureStates[control] else { return }

        let targetProp = state.property
        let encoded = state.dataType.encode(rawValue)
        let label = PTPValueFormatter.format(property: targetProp, rawValue: rawValue)

        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.log("Aplicando \(control.shortTitle) (\(String(format: "0x%04X", targetProp.rawValue))) → \(label)…")

            self.sendPTP(
                to: camera,
                opcode: .setDevicePropValue,
                parameters: [targetProp.rawValue],
                outData: encoded
            ) { code, _, error in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    if let error {
                        self.log("Error \(control.shortTitle): \(error.localizedDescription)")
                        done()
                        return
                    }

                    self.log("Set \(control.shortTitle) → \(self.formatCode(code))")

                    // Si respondió AccessDenied (0x200F), reactivar HostMode (0x90C2 = 1) y reintentar una vez
                    if code == PTPResponseCode.accessDenied.rawValue {
                        self.sendPTP(to: camera, opcode: .changeCameraMode, parameters: [1]) { _, _, _ in
                            self.sendPTP(
                                to: camera,
                                opcode: .setDevicePropValue,
                                parameters: [targetProp.rawValue],
                                outData: encoded
                            ) { retryCode, _, _ in
                                Task { @MainActor [weak self] in
                                    self?.log("Reintento \(control.shortTitle) → \(self?.formatCode(retryCode) ?? "—")")
                                    self?.readBackControl(control, property: targetProp, camera: camera, done: done)
                                }
                            }
                        }
                    } else {
                        self.readBackControl(control, property: targetProp, camera: camera, done: done)
                    }
                }
            }
        }
    }

    private func readBackControl(
        _ control: ExposureControl,
        property: NikonPTPProperty,
        camera: ICCameraDevice,
        done: @escaping () -> Void
    ) {
        sendPTP(to: camera, opcode: .getDevicePropDesc, parameters: [property.rawValue]) { [weak self] _, payload, _ in
            Task { @MainActor [weak self] in
                if let self, let parsed = PTPDevicePropDescParser.parse(property: property, data: payload) {
                    self.exposureStates[control] = parsed
                }
                done()
            }
        }
    }

    // MARK: - Enfoque Táctil (Touch AF 0x9205 + 0x90C1), Foto y REC Video

    func touchAutoFocus(normalizedX: CGFloat, normalizedY: CGFloat) {
        guard let camera = connectedCamera else { return }
        let cx = min(max(normalizedX, 0.02), 0.98)
        let cy = min(max(normalizedY, 0.02), 0.98)
        let sensorX = UInt32(cx * CGFloat(activeSensorWidth))
        let sensorY = UInt32(cy * CGFloat(activeSensorHeight))

        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.log("Touch AF → (\(sensorX), \(sensorY))")
            self.sendPTP(to: camera, opcode: .changeAfArea, parameters: [sensorX, sensorY]) { code, _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    self.log("ChangeAfArea → \(self.formatCode(code))")
                    self.sendPTP(to: camera, opcode: .afDrive) { afCode, _, _ in
                        Task { @MainActor [weak self] in
                            self?.log("AfDrive → \(self?.formatCode(afCode) ?? "—")")
                            done()
                        }
                    }
                }
            }
        }
    }

    func triggerAutoFocus() {
        guard let camera = connectedCamera else { return }
        enqueuePriority { [weak self] done in
            self?.sendPTP(to: camera, opcode: .afDrive) { code, _, _ in
                Task { @MainActor [weak self] in
                    self?.log("AF (0x90C1) → \(self?.formatCode(code) ?? "—")")
                    done()
                }
            }
        }
    }

    func triggerCapture() {
        guard let camera = connectedCamera else { return }
        enqueuePriority { [weak self] done in
            self?.sendPTP(to: camera, opcode: .initiateCaptureRecInMedia, parameters: [0xFFFFFFFF, 0x00000000]) { code, _, _ in
                Task { @MainActor [weak self] in
                    self?.log("Disparo Foto (0x9207) → \(self?.formatCode(code) ?? "—")")
                    done()
                }
            }
        }
    }

    func toggleMovieRecording() {
        guard let camera = connectedCamera else { return }
        let starting = !isRecordingMovie
        let opcode: NikonPTPOpcode = starting ? .startMovieRecInCard : .endMovieRec

        enqueuePriority { [weak self] done in
            guard let self else { done(); return }
            self.sendPTP(to: camera, opcode: opcode) { code, _, error in
                Task { @MainActor [weak self] in
                    guard let self else { done(); return }
                    if let error {
                        self.log("Error REC: \(error.localizedDescription)")
                    } else {
                        self.log("\(starting ? "REC Start" : "REC Stop") → \(self.formatCode(code))")
                        if code == nil || code == PTPResponseCode.ok.rawValue {
                            self.isRecordingMovie = starting
                        }
                    }
                    done()
                }
            }
        }
    }

    // MARK: - Bucle Live View Serializado (0x9203) con Watchdog de Desconexión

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

                // Ejecutar inmediatamente la siguiente acción prioritaria o el siguiente frame USB
                self.drainNextUSBAction()

                guard !self.decodeInFlight, !payload.isEmpty else { return }
                self.decodeInFlight = true

                self.decodeQueue.async { [weak self] in
                    let extracted = LiveViewFrameExtractor.extractFrame(from: payload)
                    let cgImage = extracted.flatMap { LiveViewFrameExtractor.decodeCGImage(from: $0.jpegData) }

                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.decodeInFlight = false
                        // Si la cámara se desconectó mientras decodificábamos, descartar el cuadro viejo
                        guard self.connectedCamera != nil, self.shouldStreamLiveView else { return }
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
            self.log("Sesión USB abierta con \(name). Iniciando Live View y Host Mode…")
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
