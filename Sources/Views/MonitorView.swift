import SwiftUI

/// Vista principal del monitor: 100% pantalla completa edge-to-edge.
/// - 1 toque: oculta o muestra los controles flotantes (modo monitor limpio).
/// - 2 toques: alterna zoom 1x / 2x para revisar enfoque.
/// - Pellizco: zoom continuo de 1x a 4x.
struct MonitorView: View {
    @StateObject private var camera = NikonUSBCameraManager()
    @StateObject private var settings = MonitorSettings()

    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var baseZoomScale: CGFloat = 1.0

    var body: some View {
        ZStack {
            // Fondo negro puro
            Color.black.ignoresSafeArea()

            // 1. Señal Live View a pantalla completa
            LiveViewCanvas(
                image: camera.currentFrame,
                fillMode: settings.fillMode,
                mirrorHorizontal: settings.mirrorHorizontal,
                mirrorVertical: settings.mirrorVertical,
                zoomScale: settings.zoomScale
            )
            .ignoresSafeArea()

            // 2. Guías de encuadre (tercios, cruz, marcos 16:9 / cine)
            if camera.currentFrame != nil {
                OverlayGuidesView(settings: settings)
            }

            // 3. Estado sin señal (mientras se conecta la Nikon Z6 II)
            if camera.currentFrame == nil {
                disconnectedOverlay
            }

            // 4. Telemetría discreta en esquina superior izquierda (siempre visible si está activada)
            if settings.showTelemetry && camera.isLiveViewRunning && !showHUD {
                VStack {
                    HStack {
                        telemetryBadge
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            // 5. Controles flotantes (se ocultan con un solo toque)
            if showHUD {
                hudOverlay
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            withAnimation(.easeOut(duration: 0.15)) {
                settings.zoomScale = settings.zoomScale > 1.05 ? 1.0 : 2.0
                baseZoomScale = settings.zoomScale
            }
        }
        .onTapGesture(count: 1) {
            withAnimation(.easeInOut(duration: 0.2)) {
                showHUD.toggle()
            }
        }
        .gesture(
            MagnificationGesture()
                .onChanged { value in
                    let updated = baseZoomScale * value
                    settings.zoomScale = min(max(updated, 1.0), 4.0)
                }
                .onEnded { _ in
                    baseZoomScale = settings.zoomScale
                }
        )
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(settings: settings, camera: camera)
        }
        .onAppear {
            camera.startDiscovery()
        }
        .onDisappear {
            camera.stopDiscovery()
        }
    }

    // MARK: - HUD Flotante

    private var hudOverlay: some View {
        VStack {
            // Barra superior
            HStack(spacing: 12) {
                statusPill

                if settings.showTelemetry && camera.isLiveViewRunning {
                    telemetryBadge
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

                // Botón rápido Llenar / Ajustar pantalla
                Button {
                    settings.fillMode = (settings.fillMode == .fill) ? .fit : .fill
                } label: {
                    Image(systemName: settings.fillMode == .fill
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }

                // Botón de ajustes y logs
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.top, 14)

            Spacer()

            // Barra inferior de acciones rápidas (cuando la cámara está conectada)
            if case .streaming = camera.connectionState {
                bottomControlsBar
            } else if case .connected = camera.connectionState {
                bottomControlsBar
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(camera.connectionState.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var telemetryBadge: some View {
        HStack(spacing: 8) {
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
        .background(Color.black.opacity(0.55), in: Capsule())
    }

    private var bottomControlsBar: some View {
        HStack(spacing: 16) {
            // Espejo rápido
            Button {
                settings.mirrorHorizontal.toggle()
            } label: {
                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(settings.mirrorHorizontal ? .yellow : .white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }

            // Enfoque automático (AF)
            Button {
                camera.triggerAutoFocus()
            } label: {
                Text("AF")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 44)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            // Disparo de foto
            Button {
                camera.triggerCapture()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3)
                        .frame(width: 54, height: 54)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 42, height: 42)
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
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.35), in: Capsule())
        .padding(.bottom, 18)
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

                Button("Ver logs") {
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
