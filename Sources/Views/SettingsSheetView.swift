import SwiftUI
import UniformTypeIdentifiers

/// Panel completo de ajustes de MonitorFlow:
/// Catálogo LUTs Cinema 2026 + .cube, herramientas Atomos, Óptica, Guías y Diagnóstico USB.
struct SettingsSheetView: View {
    @ObservedObject var settings: MonitorSettings
    @ObservedObject var camera: NikonUSBCameraManager
    @ObservedObject var lutLibrary: LUTLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var showCubeImporter: Bool = false

    private var cubeContentTypes: [UTType] {
        var types: [UTType] = [.data, .plainText]
        if let cubeType = UTType(filenameExtension: "cube") {
            types.insert(cubeType, at: 0)
        }
        return types
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - 3D LUTs Cinematográficos 2026 + Importar .cube
                Section("3D LUTs Cinematográficos 2026 (.cube)") {
                    Toggle("Activar LUT", isOn: $settings.lutEnabled)

                    Picker("Look / LUT", selection: $settings.selectedLUTID) {
                        ForEach(lutLibrary.allLUTs) { lut in
                            Text(lut.isCustom ? "★ \(lut.name)" : lut.name)
                                .tag(lut.id)
                        }
                    }

                    VStack(alignment: .leading) {
                        Text("Intensidad: \(Int(settings.lutIntensity * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.lutIntensity, in: 0.0...1.0, step: 0.05)
                    }

                    Toggle("Pantalla dividida (Antes / Después)", isOn: $settings.lutSplitScreen)

                    if !settings.colorGrade.isDefault {
                        Button("Restablecer ajuste de color en vivo", role: .destructive) {
                            settings.colorGrade.reset()
                        }
                    }

                    Button {
                        showCubeImporter = true
                    } label: {
                        Label("Importar archivo .cube desde Archivos…", systemImage: "square.and.arrow.down")
                    }

                    if let error = lutLibrary.lastImportError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !lutLibrary.customLUTs.isEmpty {
                        ForEach(lutLibrary.customLUTs) { custom in
                            HStack {
                                Text(custom.name)
                                    .font(.subheadline)
                                Spacer()
                                Text("\(custom.size)³")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .swipeActions {
                                Button("Borrar", role: .destructive) {
                                    lutLibrary.deleteCustomLUT(custom)
                                    if settings.selectedLUTID == custom.id {
                                        settings.selectedLUTID = lutLibrary.presets.first?.id ?? ""
                                    }
                                }
                            }
                        }
                    }
                }

                // MARK: - Herramientas de Enfoque y Exposición
                Section("Herramientas de Monitor (Atomos)") {
                    Toggle("Focus Peaking", isOn: $settings.focusPeakingEnabled)
                    if settings.focusPeakingEnabled {
                        Picker("Color de Peaking", selection: $settings.peakingColor) {
                            ForEach(PeakingColor.allCases) { color in
                                Text(color.rawValue).tag(color)
                            }
                        }
                        VStack(alignment: .leading) {
                            Text("Sensibilidad: \(Int(settings.peakingSensitivity * 100))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $settings.peakingSensitivity, in: 0.1...0.9, step: 0.05)
                        }
                    }

                    Toggle("False Color (IRE)", isOn: $settings.falseColorEnabled)

                    Toggle("Zebras (Sobreexposición)", isOn: $settings.zebrasEnabled)
                    if settings.zebrasEnabled {
                        VStack(alignment: .leading) {
                            Text("Umbral Zebras: \(Int(settings.zebraThreshold * 100)) IRE")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $settings.zebraThreshold, in: 0.65...1.0, step: 0.05)
                        }
                    }

                    Picker("Monitor de Scopes", selection: $settings.scopeMode) {
                        ForEach(ScopeMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Toggle("Monocromo (Solo Luma)", isOn: $settings.monochromeEnabled)
                }

                // MARK: - Visualización y Óptica
                Section("Visualización y Óptica") {
                    Picker("Encuadre", selection: $settings.fillMode) {
                        ForEach(DisplayFillMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Picker("Descompresión anamórfica", selection: $settings.anamorphicRatio) {
                        ForEach(AnamorphicRatio.allCases) { ratio in
                            Text(ratio.label).tag(ratio)
                        }
                    }

                    Toggle("Espejo horizontal (selfie / vlog)", isOn: $settings.mirrorHorizontal)
                    Toggle("Voltear verticalmente (rig invertido)", isOn: $settings.mirrorVertical)
                    Toggle("Mostrar FPS y resolución", isOn: $settings.showTelemetry)
                }

                // MARK: - Guías de Encuadre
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

                // MARK: - Cámara USB (PTP)
                Section("Cámara USB (PTP)") {
                    Picker("Calidad Live View (0xD1AC)", selection: $settings.liveViewQuality) {
                        ForEach(LiveViewQuality.allCases) { quality in
                            Text(quality.label).tag(quality)
                        }
                    }
                    .onChange(of: settings.liveViewQuality) { newValue in
                        camera.updateLiveViewQuality(newValue)
                    }

                    Button("Refrescar controles de cámara") {
                        camera.refreshCameraProperties()
                    }

                    Button("Reiniciar búsqueda USB") {
                        camera.startDiscovery()
                    }
                }

                // MARK: - Consola de Diagnóstico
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
                        .frame(height: 160)

                        Button("Limpiar logs", role: .destructive) {
                            camera.clearLogs()
                        }
                    }
                }
            }
            .navigationTitle("MonitorFlow")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showCubeImporter,
                allowedContentTypes: cubeContentTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let first = urls.first {
                    if let imported = lutLibrary.importCubeFile(from: first) {
                        settings.selectedLUTID = imported.id
                        settings.lutEnabled = true
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
