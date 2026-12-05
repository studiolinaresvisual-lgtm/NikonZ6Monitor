import SwiftUI

/// Panel personalizable de visualización, guías, calidad PTP y consola de diagnóstico USB.
struct SettingsSheetView: View {
    @ObservedObject var settings: MonitorSettings
    @ObservedObject var camera: NikonUSBCameraManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Visualización a pantalla completa") {
                    Picker("Encuadre", selection: $settings.fillMode) {
                        ForEach(DisplayFillMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Toggle("Espejo horizontal (selfie / vlog)", isOn: $settings.mirrorHorizontal)
                    Toggle("Voltear verticalmente (rig invertido)", isOn: $settings.mirrorVertical)
                    Toggle("Mostrar FPS y resolución", isOn: $settings.showTelemetry)
                }

                Section("Guías de encuadre") {
                    Toggle("Regla de tercios", isOn: $settings.showRuleOfThirds)
                    Toggle("Cruz central", isOn: $settings.showCenterCrosshair)

                    Picker("Marco de aspecto", selection: $settings.aspectGuide) {
                        ForEach(AspectGuide.allCases) { guide in
                            Text(guide.rawValue).tag(guide)
                        }
                    }

                    if settings.aspectGuide != .none {
                        VStack(alignment: .leading) {
                            Text("Opacidad de máscara: \(Int(settings.guideMaskOpacity * 100))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $settings.guideMaskOpacity, in: 0.1...0.9, step: 0.05)
                        }
                    }
                }

                Section("Nikon Z6 II — Flujo USB (PTP)") {
                    Picker("Calidad Live View (0xD1AC)", selection: $settings.liveViewQuality) {
                        ForEach(LiveViewQuality.allCases) { quality in
                            Text(quality.label).tag(quality)
                        }
                    }
                    .onChange(of: settings.liveViewQuality) { newValue in
                        camera.updateLiveViewQuality(newValue)
                    }

                    Button("Reiniciar búsqueda USB") {
                        camera.startDiscovery()
                    }
                }

                Section("Consola de diagnóstico USB / PTP") {
                    if camera.logs.isEmpty {
                        Text("Sin eventos todavía.")
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(camera.logs.reversed().enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 180)

                        Button("Limpiar logs", role: .destructive) {
                            camera.clearLogs()
                        }
                    }
                }
            }
            .navigationTitle("Ajustes del Monitor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
