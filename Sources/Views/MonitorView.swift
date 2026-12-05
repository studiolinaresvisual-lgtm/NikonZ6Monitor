import SwiftUI

/// Vista principal del monitor: 100% pantalla completa edge-to-edge con:
/// - Herramientas Atomos Ninja en GPU (Metal): 3D LUT (.cube), Focus Peaking, False Color, Zebras, Scopes, Anamórfico.
/// - Control táctil de punto de enfoque (`TOUCH AF` → Nikon PTP `0x9205` + `0x90C1`).
/// - Control en vivo de exposición (ISO, Diafragma, Velocidad, EV, Balance de Blancos) y REC Video (`0x920A`/`0x920B`).
struct MonitorView: View {
    @StateObject private var camera = NikonUSBCameraManager()
    @StateObject private var settings = MonitorSettings()
    @StateObject private var lutLibrary = LUTLibrary()

    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var touchAFMode: Bool = false
    @State private var baseZoomScale: CGFloat = 1.0
    @State private var scopeData: ScopeData = .empty

    // Retícula animada de enfoque táctil
    @State private var focusReticlePoint: CGPoint?
    @State private var focusReticleVisible: Bool = false
    @State private var focusHideWorkItem: DispatchWorkItem?

    // Propiedad de cámara abierta para edición rápida (ISO, F/, VEL, EV, WB)
    @State private var editingProperty: NikonPTPProperty?

    private let scopeAnalyzer = ScopeAnalyzer()

    private let exposureBarProperties: [NikonPTPProperty] = [
        .shutterSpeed,
        .fNumber,
        .exposureIndexISO,
        .exposureBias,
        .whiteBalance
    ]

    private var activeLUT: CubeLUT? {
        lutLibrary.lut(for: settings.selectedLUTID)
    }

    var body: some View {
        ZStack {
            // CAPA DE FONDO (100% pantalla completa edge-to-edge):
            // Video Metal, gestos táctiles del lienzo, guías y retícula de Touch AF.
            // Al mantener los gestos aquí debajo, ningún botón del HUD oculta los controles al tocarlo.
            GeometryReader { fullGeo in
                ZStack {
                    Color.black

                    LiveViewCanvas(
                        image: camera.currentFrame,
                        activeLUT: activeLUT,
                        fillMode: settings.fillMode,
                        mirrorHorizontal: settings.mirrorHorizontal,
                        mirrorVertical: settings.mirrorVertical,
                        anamorphicRatio: settings.anamorphicRatio,
                        zoomScale: settings.zoomScale,
                        lutEnabled: settings.lutEnabled,
                        lutIntensity: settings.lutIntensity,
                        lutSplitScreen: settings.lutSplitScreen,
                        focusPeakingEnabled: settings.focusPeakingEnabled,
                        peakingColor: settings.peakingColor,
                        peakingSensitivity: settings.peakingSensitivity,
                        falseColorEnabled: settings.falseColorEnabled,
                        zebrasEnabled: settings.zebrasEnabled,
                        zebraThreshold: settings.zebraThreshold,
                        monochromeEnabled: settings.monochromeEnabled
                    )

                    // Receptor de gestos SOLO sobre el área libre de video (detrás del HUD)
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture(count: 2)
                                .onEnded { _ in
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        settings.zoomScale = settings.zoomScale > 1.05 ? 1.0 : 2.0
                                        baseZoomScale = settings.zoomScale
                                    }
                                }
                                .exclusively(
                                    before: SpatialTapGesture(count: 1)
                                        .onEnded { value in
                                            if touchAFMode && camera.currentFrame != nil {
                                                handleTouchAutoFocus(at: value.location, in: fullGeo.size)
                                            } else {
                                                withAnimation(.easeInOut(duration: 0.2)) {
                                                    if editingProperty != nil {
                                                        editingProperty = nil
                                                    } else {
                                                        showHUD.toggle()
                                                    }
                                                }
                                            }
                                        }
                                )
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    let updated = baseZoomScale * value
                                    settings.zoomScale = min(max(updated, 1.0), 4.0)
                                }
                                .onEnded { _ in
                                    baseZoomScale = settings.zoomScale
                                }
                        )

                    if camera.currentFrame != nil {
                        OverlayGuidesView(settings: settings)
                    }

                    if focusReticleVisible, let pt = focusReticlePoint {
                        focusReticleView
                            .position(pt)
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            // CAPA SUPERIOR (respeta notch / barra inferior y recibe toques con prioridad total)
            if camera.currentFrame == nil {
                disconnectedOverlay
            }

            if camera.currentFrame != nil {
                scopesAndLegendsLayer
            }

            if !showHUD && camera.isLiveViewRunning {
                hiddenHUDMiniOverlay
            }

            if showHUD {
                hudOverlay
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(settings: settings, camera: camera, lutLibrary: lutLibrary)
        }
        .onChange(of: camera.frameTick) { _ in
            if settings.scopeMode != .off, let frame = camera.currentFrame {
                scopeAnalyzer.analyze(image: frame, mode: settings.scopeMode) { updated in
                    scopeData = updated
                }
            }
        }
        .onChange(of: settings.scopeMode) { newMode in
            if newMode != .off, let frame = camera.currentFrame {
                scopeAnalyzer.analyze(image: frame, mode: newMode) { updated in
                    scopeData = updated
                }
            }
        }
        .onAppear {
            camera.startDiscovery()
        }
        .onDisappear {
            camera.stopDiscovery()
        }
    }

    // MARK: - Mapeo exacto de Toque en Pantalla → Sensor Nikon Z6 II (Touch AF)

    private func handleTouchAutoFocus(at location: CGPoint, in viewSize: CGSize) {
        guard let frame = camera.currentFrame,
              viewSize.width > 0, viewSize.height > 0 else { return }

        var cx = (location.x / viewSize.width) - 0.5
        var cy = (location.y / viewSize.height) - 0.5
        if settings.mirrorHorizontal { cx = -cx }
        if settings.mirrorVertical { cy = -cy }

        let viewAspect = viewSize.width / max(viewSize.height, 1)
        let imgAspect = (CGFloat(frame.width) * settings.anamorphicRatio.rawValue) / max(CGFloat(frame.height), 1)

        var scaleX: CGFloat = 1.0
        var scaleY: CGFloat = 1.0
        if settings.fillMode == .fill {
            if imgAspect > viewAspect {
                scaleX = imgAspect / viewAspect
            } else {
                scaleY = viewAspect / imgAspect
            }
        } else {
            if imgAspect > viewAspect {
                scaleY = viewAspect / imgAspect
            } else {
                scaleX = imgAspect / viewAspect
            }
        }

        let zoom = max(settings.zoomScale, 1.0)
        let u = (cx / (scaleX * zoom)) + 0.5
        let v = (cy / (scaleY * zoom)) + 0.5

        guard (0.0...1.0).contains(u) && (0.0...1.0).contains(v) else { return }

        // Mostrar retícula amarilla animada donde tocó el usuario
        focusReticlePoint = location
        withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
            focusReticleVisible = true
        }
        focusHideWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.3)) {
                focusReticleVisible = false
            }
        }
        focusHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)

        camera.touchAutoFocus(normalizedX: u, normalizedY: v)
    }

    private var focusReticleView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.yellow, lineWidth: 2)
                .frame(width: 68, height: 68)
                .shadow(color: .black.opacity(0.8), radius: 2)

            Circle()
                .fill(Color.yellow)
                .frame(width: 5, height: 5)
        }
    }

    // MARK: - Overlay mínimo cuando HUD está oculto

    private var hiddenHUDMiniOverlay: some View {
        VStack {
            HStack(spacing: 8) {
                if settings.showTelemetry {
                    telemetryBadge
                }
                if camera.isRecordingMovie {
                    recIndicatorBadge
                }
                if settings.lutEnabled, let lut = activeLUT {
                    activeLUTBadge(name: lut.name)
                }
                Spacer()
                if touchAFMode {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showHUD = true }
                    } label: {
                        Label("HUD", systemImage: "eye")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.65), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            Spacer()
        }
    }

    // MARK: - Capa de Scopes y Leyenda False Color

    private var scopesAndLegendsLayer: some View {
        VStack {
            if settings.falseColorEnabled {
                HStack {
                    Spacer()
                    FalseColorLegendView()
                    Spacer()
                }
                .padding(.top, showHUD ? 58 : 12)
            }

            Spacer()

            if settings.scopeMode != .off {
                HStack {
                    WaveformView(mode: settings.scopeMode, data: scopeData)
                        .padding(.leading, 14)
                        .padding(.bottom, showHUD ? 124 : 16)
                    Spacer()
                }
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - HUD Flotante estilo Atomos Ninja + Control de Cámara

    private var hudOverlay: some View {
        VStack(spacing: 8) {
            // Barra superior
            HStack(spacing: 8) {
                statusPill

                if camera.isRecordingMovie {
                    recIndicatorBadge
                }

                if settings.showTelemetry && camera.isLiveViewRunning {
                    telemetryBadge
                }

                if settings.lutEnabled, let lut = activeLUT {
                    activeLUTBadge(name: lut.name)
                }

                Spacer()

                if settings.zoomScale > 1.05 {
                    Button {
                        settings.zoomScale = 1.0
                        baseZoomScale = 1.0
                    } label: {
                        Text(String(format: "%.1fx", settings.zoomScale))
                            .font(.caption.monospacedDigit().bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }

                // Ocultar HUD manualmente (útil cuando TOUCH AF está activo)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        editingProperty = nil
                        showHUD = false
                    }
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }

                // Alternar Llenar / Ajustar pantalla
                Button {
                    settings.fillMode = (settings.fillMode == .fill) ? .fit : .fill
                } label: {
                    Image(systemName: settings.fillMode == .fill
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }

                // Ajustes completos (LUTs .cube, Peaking, Scopes, Logs)
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.top, 12)

            Spacer()

            // Selector horizontal de valores cuando el usuario toca ISO / F/ / VEL / EV / WB
            if let prop = editingProperty, let state = camera.cameraProperties[prop] {
                propertyValuePickerBar(for: state)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Barra de exposición de la Nikon Z6 II (ISO, Diafragma, Velocidad, EV, WB)
            if camera.connectionState.isLive || isConnectedState {
                cameraExposureBar
            }

            // Barra inferior de herramientas Atomos Ninja + controles rápidos
            atomosBottomBar
        }
    }

    // MARK: - Barra de Exposición Nikon Z6 II (ISO, F/, VEL, EV, WB)

    private var cameraExposureBar: some View {
        HStack(spacing: 6) {
            ForEach(exposureBarProperties) { prop in
                let state = camera.cameraProperties[prop]
                let isSelected = editingProperty == prop
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if editingProperty == prop {
                            editingProperty = nil
                        } else {
                            editingProperty = prop
                            if state == nil {
                                camera.refreshCameraProperties()
                            }
                        }
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(prop.shortTitle)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSelected ? .black.opacity(0.75) : .white.opacity(0.65))
                        Text(state?.formattedCurrent ?? "—")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSelected ? .black : .white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isSelected ? Color.yellow : Color.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(isSelected ? 0 : 0.16), lineWidth: 0.8)
                    )
                }
            }

            // Botón refrescar parámetros de cámara
            Button {
                camera.refreshCameraProperties()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 32)
                    .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 12)
    }

    private func propertyValuePickerBar(for state: CameraPropertyState) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text("\(state.property.shortTitle) — Toca un valor para aplicar")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Button {
                    withAnimation { editingProperty = nil }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 14)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.supportedValues, id: \.self) { rawVal in
                            let isCurrent = rawVal == state.currentValue
                            Button {
                                camera.setCameraProperty(state.property, rawValue: rawVal)
                            } label: {
                                Text(PTPValueFormatter.format(property: state.property, rawValue: rawVal))
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundStyle(isCurrent ? .black : .white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        isCurrent ? Color.yellow : Color.white.opacity(0.14),
                                        in: Capsule()
                                    )
                            }
                            .id(rawVal)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .onAppear {
                    proxy.scrollTo(state.currentValue, anchor: .center)
                }
            }
        }
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.yellow.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 12)
    }

    // MARK: - Barra Inferior Atomos Ninja + Controles de Cámara

    private var atomosBottomBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 0. Enfoque táctil en pantalla (TOUCH AF)
                atomosToolButton(
                    title: "TOUCH AF",
                    icon: "scope",
                    isActive: touchAFMode
                ) {
                    touchAFMode.toggle()
                }

                // 1. LUT 3D ON/OFF
                atomosToolButton(
                    title: "LUT",
                    icon: "camera.filters",
                    isActive: settings.lutEnabled
                ) {
                    settings.lutEnabled.toggle()
                }

                // 2. Split Antes / Después (solo si LUT está activo)
                if settings.lutEnabled {
                    atomosToolButton(
                        title: "SPLIT",
                        icon: "rectangle.split.2x1",
                        isActive: settings.lutSplitScreen
                    ) {
                        settings.lutSplitScreen.toggle()
                    }
                }

                // 3. Focus Peaking
                atomosToolButton(
                    title: "PEAK",
                    icon: "viewfinder",
                    isActive: settings.focusPeakingEnabled
                ) {
                    settings.focusPeakingEnabled.toggle()
                }

                // 4. False Color (IRE)
                atomosToolButton(
                    title: "FALSE",
                    icon: "paintpalette",
                    isActive: settings.falseColorEnabled
                ) {
                    settings.falseColorEnabled.toggle()
                }

                // 5. Zebras
                atomosToolButton(
                    title: "ZEBRA",
                    icon: "line.diagonal",
                    isActive: settings.zebrasEnabled
                ) {
                    settings.zebrasEnabled.toggle()
                }

                // 6. Scopes (cicla OFF → WFM → RGB → HIST)
                atomosToolButton(
                    title: settings.scopeMode == .off ? "SCOPE" : settings.scopeMode.shortLabel,
                    icon: "waveform.path.ecg",
                    isActive: settings.scopeMode != .off
                ) {
                    settings.scopeMode = settings.scopeMode.next()
                }

                // 7. Monocromo
                atomosToolButton(
                    title: "MONO",
                    icon: "circle.lefthalf.filled",
                    isActive: settings.monochromeEnabled
                ) {
                    settings.monochromeEnabled.toggle()
                }

                // 8. Espejo rápido
                atomosToolButton(
                    title: "MIRROR",
                    icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    isActive: settings.mirrorHorizontal
                ) {
                    settings.mirrorHorizontal.toggle()
                }

                // Controles de cámara cuando está conectada
                if camera.connectionState.isLive || isConnectedState {
                    Divider()
                        .frame(height: 24)
                        .overlay(Color.white.opacity(0.25))
                        .padding(.horizontal, 2)

                    // Botón REC Video en tarjeta (0x920A / 0x920B)
                    Button {
                        camera.toggleMovieRecording()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 9, height: 9)
                            Text(camera.isRecordingMovie ? "STOP" : "REC")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(
                            camera.isRecordingMovie ? Color.red.opacity(0.85) : Color.white.opacity(0.14),
                            in: Capsule()
                        )
                    }

                    // Auto-Foco directo
                    Button {
                        camera.triggerAutoFocus()
                    } label: {
                        Text("AF")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 34)
                            .background(.ultraThinMaterial, in: Capsule())
                    }

                    // Disparo de foto
                    Button {
                        camera.triggerCapture()
                    } label: {
                        ZStack {
                            Circle()
                                .stroke(Color.white, lineWidth: 2.5)
                                .frame(width: 36, height: 36)
                            Circle()
                                .fill(Color.white)
                                .frame(width: 26, height: 26)
                        }
                    }

                    // Pausar / Reanudar Live View
                    Button {
                        if camera.isLiveViewRunning {
                            camera.stopLiveView()
                        } else {
                            camera.startLiveView(quality: settings.liveViewQuality)
                        }
                    } label: {
                        Image(systemName: camera.isLiveViewRunning ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(Color.black.opacity(0.52), in: Capsule())
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }

    private func atomosToolButton(
        title: String,
        icon: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(isActive ? .black : .white)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                isActive ? Color.yellow : Color.white.opacity(0.14),
                in: Capsule()
            )
        }
    }

    private var isConnectedState: Bool {
        if case .connected = camera.connectionState { return true }
        return false
    }

    private var statusPill: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(camera.connectionState.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var recIndicatorBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
            Text("REC")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.red.opacity(0.85), in: Capsule())
    }

    private var telemetryBadge: some View {
        HStack(spacing: 6) {
            Text(String(format: "%.0f fps", camera.fps))
            Text("·")
            Text(camera.frameResolution)
            Text("·")
            Text("\(camera.lastLatencyMs) ms")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.6), in: Capsule())
    }

    private func activeLUTBadge(name: String) -> some View {
        Text("LUT: \(name)")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(.black)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.yellow, in: Capsule())
    }

    // MARK: - Pantalla de espera / desconectado

    private var disconnectedOverlay: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.white.opacity(0.8))

            Text(camera.connectionState.title)
                .font(.headline)
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 6) {
                Label("En la Nikon Z6 II: USB → MTP/PTP", systemImage: "cable.connector")
                Label("Desactiva USB Power Delivery en la cámara", systemImage: "bolt.slash")
                Label("Apaga Bluetooth / Wi-Fi para evitar conflictos", systemImage: "wifi.slash")
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.75))
            .padding(14)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))

            HStack(spacing: 12) {
                Button("Reintentar USB") {
                    camera.startDiscovery()
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundStyle(.black)

                Button("Ajustes / LUTs") {
                    showSettings = true
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
        }
        .padding(24)
    }

    private var statusColor: Color {
        switch camera.connectionState {
        case .streaming: return .green
        case .connected: return .yellow
        case .connecting: return .orange
        case .searching: return .gray
        case .error: return .red
        }
    }
}
