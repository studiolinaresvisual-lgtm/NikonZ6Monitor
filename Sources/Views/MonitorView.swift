import SwiftUI
import UIKit

/// MonitorFlow v2.1 — Monitor dedicado de máximo rendimiento:
/// - Deja el 100 % del control de disparo, enfoque, exposición y grabación en los botones físicos de la cámara.
/// - Video SIEMPRE fijo en horizontal (sin rotar ni deformarse al girar la cámara en vertical).
/// - Barra inferior limpia y directa: COLOR, LUT, SPLIT, PEAK, ZEBRA, SCOPE y MIRROR
///   (sin TOUCH AF; FALSE y MONO ocultos de la barra principal pero disponibles en Ajustes).
struct MonitorView: View {
    @StateObject private var camera = NikonUSBCameraManager()
    @StateObject private var settings = MonitorSettings()
    @StateObject private var lutLibrary = LUTLibrary()

    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var showColorEditor: Bool = false
    @State private var baseZoomScale: CGFloat = 1.0
    @State private var scopeData: ScopeData = .empty

    // Ángulo suave solo para íconos del HUD cuando se gira la cámara a vertical
    @State private var controlRotationDegrees: Double = 0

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
            // Video Metal, receptor de 1 toque para mostrar/ocultar HUD y guías de encuadre.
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

                // Gestos SOLO sobre el lienzo libre detrás de los botones (1 toque inmediato, 0 ms)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        TapGesture(count: 1)
                            .onEnded {
                                guard hasActiveCameraSignal else { return }
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    if showColorEditor {
                                        showColorEditor = false
                                    } else {
                                        showHUD.toggle()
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
            if !newState.isConnectedOrStreaming {
                showColorEditor = false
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

    // MARK: - Overlay mínimo cuando el HUD está oculto

    private var hiddenHUDMiniOverlay: some View {
        VStack {
            HStack(spacing: 8) {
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
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    // MARK: - Scopes y Leyenda False Color (si se activa desde Ajustes)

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
                        .padding(.bottom, showHUD ? (showColorEditor ? 185 : 68) : 12)
                    Spacer()
                }
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - HUD Flotante Limpio (Solo Monitoreo)

    private var hudOverlay: some View {
        VStack(spacing: 8) {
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

                // Zoom rápido 1x / 2x para revisar enfoque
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

                // Ajustes completos (incluye False Color, Monocromo, Guías, .cube y Logs)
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

            if let banner = camera.statusBannerMessage {
                Text(banner)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.85), in: Capsule())
                    .transition(.opacity)
            }

            Spacer()

            // Panel flotante de Edición de LUT / Color en vivo
            if showColorEditor {
                LiveLUTEditorPanel(settings: settings, lutLibrary: lutLibrary) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showColorEditor = false
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Barra inferior minimalista de monitoreo puro
            monitorBottomBar
        }
    }

    private var monitorBottomBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 1. Editor de LUT / Color en vivo
                toolButton(
                    title: "COLOR",
                    icon: "dial.medium",
                    isActive: showColorEditor || !settings.colorGrade.isDefault
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showColorEditor.toggle()
                    }
                }

                // 2. LUT 3D ON/OFF
                toolButton(title: "LUT", icon: "camera.filters", isActive: settings.lutEnabled) {
                    settings.lutEnabled.toggle()
                }

                // 3. Split Antes/Después (cuando LUT o ajuste de color está activo)
                if settings.lutEnabled || !settings.colorGrade.isDefault {
                    toolButton(title: "SPLIT", icon: "rectangle.split.2x1", isActive: settings.lutSplitScreen) {
                        settings.lutSplitScreen.toggle()
                    }
                }

                // 4. Focus Peaking
                toolButton(title: "PEAK", icon: "viewfinder", isActive: settings.focusPeakingEnabled) {
                    settings.focusPeakingEnabled.toggle()
                }

                // 5. Zebras
                toolButton(title: "ZEBRA", icon: "line.diagonal", isActive: settings.zebrasEnabled) {
                    settings.zebrasEnabled.toggle()
                }

                // 6. Scopes (OFF → WFM → RGB → HIST)
                toolButton(
                    title: settings.scopeMode == .off ? "SCOPE" : settings.scopeMode.shortLabel,
                    icon: "waveform.path.ecg",
                    isActive: settings.scopeMode != .off
                ) {
                    settings.scopeMode = settings.scopeMode.next()
                }

                // 7. Espejo horizontal
                toolButton(
                    title: "MIRROR",
                    icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    isActive: settings.mirrorHorizontal
                ) {
                    settings.mirrorHorizontal.toggle()
                }

                Divider()
                    .frame(height: 24)
                    .overlay(Color.white.opacity(0.25))
                    .padding(.horizontal, 2)

                // 8. Único control remoto: REC / STOP directo a la tarjeta (0x920A / 0x920B)
                Button {
                    camera.toggleMovieRecording()
                } label: {
                    HStack(spacing: 5) {
                        if camera.isRecordingMovie {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.white)
                                .frame(width: 9, height: 9)
                        } else {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 10, height: 10)
                        }
                        Text(camera.isRecordingMovie ? "STOP" : "REC")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(
                        camera.isRecordingMovie ? Color.red.opacity(0.90) : Color.white.opacity(0.16),
                        in: Capsule()
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(Color.black.opacity(0.56), in: Capsule())
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func toolButton(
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
        let mins = camera.recordingElapsedSeconds / 60
        let secs = camera.recordingElapsedSeconds % 60
        return HStack(spacing: 5) {
            Circle()
                .fill(Color.white)
                .frame(width: 7, height: 7)
            Text(String(format: "REC %02d:%02d", mins, secs))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.red.opacity(0.88), in: Capsule())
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

    // MARK: - Pantalla limpia de espera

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
