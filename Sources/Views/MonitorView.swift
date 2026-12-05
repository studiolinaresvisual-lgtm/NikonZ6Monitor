import SwiftUI
import UIKit

/// MonitorFlow v2.0 — Vista principal:
/// - Video SIEMPRE fijo en horizontal (sin rotar ni deformarse al girar el rig en vertical).
/// - Los íconos de los controles rotan suavemente si giras el iPhone a vertical.
/// - Respuesta táctil instantánea de 1 toque (0 ms de espera, sin conflictos con botones).
/// - Limpieza total e inmediata de la UI al desconectar la cámara.
struct MonitorView: View {
    @StateObject private var camera = NikonUSBCameraManager()
    @StateObject private var settings = MonitorSettings()
    @StateObject private var lutLibrary = LUTLibrary()

    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var showColorEditor: Bool = false
    @State private var touchAFMode: Bool = false
    @State private var baseZoomScale: CGFloat = 1.0
    @State private var scopeData: ScopeData = .empty

    // Ángulo suave solo para los íconos/etiquetas del HUD cuando se gira la cámara a vertical
    @State private var controlRotationDegrees: Double = 0

    // Retícula animada de enfoque táctil
    @State private var focusReticlePoint: CGPoint?
    @State private var focusReticleVisible: Bool = false
    @State private var focusHideWorkItem: DispatchWorkItem?

    // Control de exposición abierto (VEL, F/, ISO, EV, WB)
    @State private var editingControl: ExposureControl?

    private let scopeAnalyzer = ScopeAnalyzer()

    private var activeLUT: CubeLUT? {
        lutLibrary.lut(for: settings.selectedLUTID)
    }

    private var hasActiveCameraSignal: Bool {
        camera.connectionState.isConnectedOrStreaming && camera.currentFrame != nil
    }

    var body: some View {
        ZStack {
            // CAPA DE FONDO (100% pantalla completa horizontal fija):
            // Video Metal, receptor de toque del lienzo, guías y retícula de Touch AF.
            GeometryReader { fullGeo in
                ZStack {
                    Color.black

                    if camera.connectionState.isConnectedOrStreaming {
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
                            colorGrade: settings.colorGrade,
                            focusPeakingEnabled: settings.focusPeakingEnabled,
                            peakingColor: settings.peakingColor,
                            peakingSensitivity: settings.peakingSensitivity,
                            falseColorEnabled: settings.falseColorEnabled,
                            zebrasEnabled: settings.zebrasEnabled,
                            zebraThreshold: settings.zebraThreshold,
                            monochromeEnabled: settings.monochromeEnabled
                        )
                    }

                    // Gestos SOLO sobre el lienzo libre detrás de los botones (1 toque inmediato, 0 ms de retardo)
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture(count: 1)
                                .onEnded { value in
                                    if touchAFMode && hasActiveCameraSignal {
                                        handleTouchAutoFocus(at: value.location, in: fullGeo.size)
                                    } else {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            if editingControl != nil {
                                                editingControl = nil
                                            } else if showColorEditor {
                                                showColorEditor = false
                                            } else if hasActiveCameraSignal {
                                                showHUD.toggle()
                                            }
                                        }
                                    }
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    guard hasActiveCameraSignal else { return }
                                    let updated = baseZoomScale * value
                                    settings.zoomScale = min(max(updated, 1.0), 4.0)
                                }
                                .onEnded { _ in
                                    baseZoomScale = settings.zoomScale
                                }
                        )

                    if hasActiveCameraSignal {
                        OverlayGuidesView(settings: settings)
                    }

                    if hasActiveCameraSignal, focusReticleVisible, let pt = focusReticlePoint {
                        focusReticleView
                            .position(pt)
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            // CAPA SUPERIOR (segura respecto al notch y con prioridad total en cada botón)
            if !hasActiveCameraSignal {
                disconnectedOverlay
            } else {
                scopesAndLegendsLayer

                if !showHUD {
                    hiddenHUDMiniOverlay
                }

                if showHUD {
                    hudOverlay
                        .transition(.opacity.animation(.easeInOut(duration: 0.16)))
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(settings: settings, camera: camera, lutLibrary: lutLibrary)
        }
        .onChange(of: camera.connectionState) { newState in
            // Limpieza total inmediata al desconectar la cámara (cero controles colgados)
            if !newState.isConnectedOrStreaming {
                editingControl = nil
                showColorEditor = false
                touchAFMode = false
                focusReticleVisible = false
                focusReticlePoint = nil
                scopeData = .empty
                settings.zoomScale = 1.0
                baseZoomScale = 1.0
                showHUD = true
            }
        }
        .onChange(of: camera.frameTick) { _ in
            if settings.scopeMode != .off, hasActiveCameraSignal, let frame = camera.currentFrame {
                scopeAnalyzer.analyze(image: frame, mode: settings.scopeMode) { updated in
                    if hasActiveCameraSignal {
                        scopeData = updated
                    }
                }
            }
        }
        .onChange(of: settings.scopeMode) { newMode in
            if newMode != .off, hasActiveCameraSignal, let frame = camera.currentFrame {
                scopeAnalyzer.analyze(image: frame, mode: newMode) { updated in
                    if hasActiveCameraSignal {
                        scopeData = updated
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            updateControlRotation()
        }
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            updateControlRotation()
            camera.startDiscovery()
        }
        .onDisappear {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            camera.stopDiscovery()
        }
    }

    /// Rota suavemente los íconos del HUD si giras la cámara + iPhone a vertical,
    /// mientras la ventana y el video permanecen bloqueados en horizontal.
    private func updateControlRotation() {
        let orientation = UIDevice.current.orientation
        let target: Double
        switch orientation {
        case .portrait:
            target = -90
        case .portraitUpsideDown:
            target = 90
        case .landscapeLeft, .landscapeRight:
            target = 0
        default:
            return
        }
        withAnimation(.easeInOut(duration: 0.22)) {
            controlRotationDegrees = target
        }
    }

    // MARK: - Enfoque Táctil (Touch AF 0x9205 + 0x90C1)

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
            if imgAspect > viewAspect { scaleX = imgAspect / viewAspect }
            else { scaleY = viewAspect / imgAspect }
        } else {
            if imgAspect > viewAspect { scaleY = viewAspect / imgAspect }
            else { scaleX = imgAspect / viewAspect }
        }

        let zoom = max(settings.zoomScale, 1.0)
        let u = (cx / (scaleX * zoom)) + 0.5
        let v = (cy / (scaleY * zoom)) + 0.5

        guard (0.0...1.0).contains(u) && (0.0...1.0).contains(v) else { return }

        focusReticlePoint = location
        withAnimation(.spring(response: 0.20, dampingFraction: 0.72)) {
            focusReticleVisible = true
        }
        focusHideWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.28)) {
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
                        withAnimation(.easeInOut(duration: 0.16)) { showHUD = true }
                    } label: {
                        Label("HUD", systemImage: "eye")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.65), in: Capsule())
                    }
                    .rotationEffect(.degrees(controlRotationDegrees))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            Spacer()
        }
    }

    // MARK: - Scopes y Leyenda False Color

    private var scopesAndLegendsLayer: some View {
        VStack {
            if settings.falseColorEnabled {
                HStack {
                    Spacer()
                    FalseColorLegendView()
                    Spacer()
                }
                .padding(.top, showHUD ? 52 : 10)
            }

            Spacer()

            if settings.scopeMode != .off {
                HStack {
                    WaveformView(mode: settings.scopeMode, data: scopeData)
                        .padding(.leading, 12)
                        .padding(.bottom, showHUD ? (showColorEditor ? 210 : 112) : 12)
                    Spacer()
                }
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - HUD Principal (1 Toque Instantáneo en Cada Botón)

    private var hudOverlay: some View {
        VStack(spacing: 7) {
            // Barra superior
            HStack(spacing: 8) {
                statusPill

                if camera.isRecordingMovie {
                    recIndicatorBadge
                }

                if settings.showTelemetry {
                    telemetryBadge
                }

                if settings.lutEnabled, let lut = activeLUT {
                    activeLUTBadge(name: lut.name)
                }

                Spacer()

                // Zoom rápido 1x / 2x (reemplaza doble toque para tener respuesta 0 ms en cada toque)
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        settings.zoomScale = settings.zoomScale > 1.05 ? 1.0 : 2.0
                        baseZoomScale = settings.zoomScale
                    }
                } label: {
                    Text(String(format: "%.0fx", settings.zoomScale))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(settings.zoomScale > 1.05 ? .black : .white)
                        .frame(width: 34, height: 34)
                        .background(settings.zoomScale > 1.05 ? Color.yellow : Color.black.opacity(0.55), in: Circle())
                        .rotationEffect(.degrees(controlRotationDegrees))
                }

                // Ocultar HUD
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        editingControl = nil
                        showColorEditor = false
                        showHUD = false
                    }
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .rotationEffect(.degrees(controlRotationDegrees))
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
                        .rotationEffect(.degrees(controlRotationDegrees))
                }

                // Ajustes completos
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .rotationEffect(.degrees(controlRotationDegrees))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Spacer()

            // Panel flotante de Edición de LUT / Color en vivo (Iluminación, Contraste, Sombras, Blancos…)
            if showColorEditor {
                LiveLUTEditorPanel(settings: settings, lutLibrary: lutLibrary) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showColorEditor = false
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Selector horizontal de valores de exposición cuando tocas VEL / F/ / ISO / EV / WB
            if let ctrl = editingControl, let state = camera.exposureStates[ctrl] {
                propertyValuePickerBar(control: ctrl, state: state)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Barra de exposición real de la cámara (Foto o Video detectado automáticamente)
            if !showColorEditor {
                cameraExposureBar
            }

            // Barra inferior Atomos + controles rápidos
            atomosBottomBar
        }
    }

    // MARK: - Barra de Exposición Real (VEL, F/, ISO, EV, WB)

    private var cameraExposureBar: some View {
        HStack(spacing: 6) {
            Text(camera.isMovieMode ? "VID" : "FOT")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.yellow)
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))

            ForEach(ExposureControl.allCases) { control in
                let state = camera.exposureStates[control]
                let isSelected = editingControl == control
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        showColorEditor = false
                        if editingControl == control {
                            editingControl = nil
                        } else {
                            editingControl = control
                            if state == nil {
                                camera.refreshCameraProperties()
                            }
                        }
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(control.shortTitle)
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
                        isSelected ? Color.yellow : Color.black.opacity(0.58),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(isSelected ? 0 : 0.18), lineWidth: 0.8)
                    )
                }
            }

            Button {
                camera.refreshCameraProperties()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 32)
                    .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 12)
    }

    private func propertyValuePickerBar(control: ExposureControl, state: CameraPropertyState) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text("\(control.shortTitle) (\(camera.isMovieMode ? "Video" : "Foto")) — Toca un valor")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.82))
                Spacer()
                Button {
                    withAnimation { editingControl = nil }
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
                                camera.setExposureControl(control, rawValue: rawVal)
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
        .background(Color.black.opacity(0.80), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.yellow.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 12)
    }

    // MARK: - Barra Inferior Atomos + Editor Color + REC / Foto

    private var atomosBottomBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 1. Enfoque táctil en pantalla
                atomosToolButton(title: "TOUCH AF", icon: "scope", isActive: touchAFMode) {
                    touchAFMode.toggle()
                }

                // 2. Editor de LUT / Color en vivo
                atomosToolButton(
                    title: "COLOR",
                    icon: "dial.medium",
                    isActive: showColorEditor || !settings.colorGrade.isDefault
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        editingControl = nil
                        showColorEditor.toggle()
                    }
                }

                // 3. LUT 3D ON/OFF
                atomosToolButton(title: "LUT", icon: "camera.filters", isActive: settings.lutEnabled) {
                    settings.lutEnabled.toggle()
                }

                // 4. Split Antes/Después
                if settings.lutEnabled || !settings.colorGrade.isDefault {
                    atomosToolButton(title: "SPLIT", icon: "rectangle.split.2x1", isActive: settings.lutSplitScreen) {
                        settings.lutSplitScreen.toggle()
                    }
                }

                // 5. Focus Peaking
                atomosToolButton(title: "PEAK", icon: "viewfinder", isActive: settings.focusPeakingEnabled) {
                    settings.focusPeakingEnabled.toggle()
                }

                // 6. False Color
                atomosToolButton(title: "FALSE", icon: "paintpalette", isActive: settings.falseColorEnabled) {
                    settings.falseColorEnabled.toggle()
                }

                // 7. Zebras
                atomosToolButton(title: "ZEBRA", icon: "line.diagonal", isActive: settings.zebrasEnabled) {
                    settings.zebrasEnabled.toggle()
                }

                // 8. Scopes
                atomosToolButton(
                    title: settings.scopeMode == .off ? "SCOPE" : settings.scopeMode.shortLabel,
                    icon: "waveform.path.ecg",
                    isActive: settings.scopeMode != .off
                ) {
                    settings.scopeMode = settings.scopeMode.next()
                }

                // 9. Monocromo
                atomosToolButton(title: "MONO", icon: "circle.lefthalf.filled", isActive: settings.monochromeEnabled) {
                    settings.monochromeEnabled.toggle()
                }

                // 10. Espejo
                atomosToolButton(title: "MIRROR", icon: "arrow.left.and.right.righttriangle.left.righttriangle.right", isActive: settings.mirrorHorizontal) {
                    settings.mirrorHorizontal.toggle()
                }

                Divider()
                    .frame(height: 24)
                    .overlay(Color.white.opacity(0.25))
                    .padding(.horizontal, 2)

                // REC Video (0x920A / 0x920B)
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
                    .background(camera.isRecordingMovie ? Color.red.opacity(0.85) : Color.white.opacity(0.14), in: Capsule())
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

                // Obturador Foto (0x9207)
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(Color.black.opacity(0.56), in: Capsule())
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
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
                    .rotationEffect(.degrees(controlRotationDegrees))
                Text(title)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(isActive ? .black : .white)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(isActive ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
        }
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

    // MARK: - Pantalla limpia de espera (sin controles colgados cuando no hay cámara)

    private var disconnectedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.yellow.opacity(0.9))

            Text("MonitorFlow")
                .font(.title3.bold())
                .foregroundStyle(.white)

            Text(camera.connectionState.title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))

            VStack(alignment: .leading, spacing: 5) {
                Label("Cámara en USB → MTP/PTP", systemImage: "cable.connector")
                Label("Desactiva USB Power Delivery en la cámara", systemImage: "bolt.slash")
                Label("Apaga Bluetooth / Wi-Fi para evitar conflictos", systemImage: "wifi.slash")
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.75))
            .padding(12)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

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
        .padding(20)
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
