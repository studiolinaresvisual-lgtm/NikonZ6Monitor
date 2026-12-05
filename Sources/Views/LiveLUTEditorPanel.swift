import SwiftUI

/// Panel flotante semitransparente para ajustar un LUT en vivo sobre la imagen real de la cámara:
/// selecciona LUTs 2026 (Sony FX3, ARRI, RED, Blackmagic…) y ajusta Iluminación, Contraste,
/// Altas Luces, Sombras, Blancos, Negros, Saturación y Temperatura en tiempo real (GPU).
struct LiveLUTEditorPanel: View {
    @ObservedObject var settings: MonitorSettings
    @ObservedObject var lutLibrary: LUTLibrary
    let onClose: () -> Void

    @State private var showSaveAlert: Bool = false
    @State private var newLookName: String = ""
    @State private var savedBanner: String?

    var body: some View {
        VStack(spacing: 8) {
            // Cabecera compacta
            HStack(spacing: 10) {
                Text("EDITOR LUT EN VIVO")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)

                Button {
                    settings.lutSplitScreen.toggle()
                } label: {
                    Text(settings.lutSplitScreen ? "SPLIT ON" : "SPLIT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(settings.lutSplitScreen ? .black : .white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(settings.lutSplitScreen ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
                }

                Button {
                    settings.colorGrade.reset()
                } label: {
                    Text("RESET")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }

                Button {
                    newLookName = "Look Z6 II"
                    showSaveAlert = true
                } label: {
                    Label("GUARDAR .cube", systemImage: "square.and.arrow.down")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.yellow, in: Capsule())
                }

                Spacer()

                if let savedBanner {
                    Text(savedBanner)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                }

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            // Carrusel rápido de LUTs cinematográficos 2026 + .cube propios
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button {
                        settings.lutEnabled = false
                    } label: {
                        Text("Original")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(!settings.lutEnabled ? .black : .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(!settings.lutEnabled ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                    }

                    ForEach(lutLibrary.allLUTs) { lut in
                        let isSelected = settings.lutEnabled && settings.selectedLUTID == lut.id
                        Button {
                            settings.selectedLUTID = lut.id
                            settings.lutEnabled = true
                        } label: {
                            Text(lut.isCustom ? "★ \(lut.name)" : lut.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isSelected ? .black : .white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(isSelected ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }

            // Controles deslizantes en tiempo real (2 filas compactas de 4 sliders)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if settings.lutEnabled {
                        compactSlider(title: "INTENSIDAD", value: $settings.lutIntensity, range: 0...1, format: { "\(Int($0 * 100))%" })
                    }
                    compactSlider(title: "ILUMINACIÓN", value: $settings.colorGrade.exposure, range: -2.0...2.0, format: { String(format: "%+.2f", $0) })
                    compactSlider(title: "CONTRASTE", value: $settings.colorGrade.contrast, range: 0.5...1.8, format: { String(format: "%.2f", $0) })
                    compactSlider(title: "ALTAS LUCES", value: $settings.colorGrade.highlights, range: -1.0...1.0, format: { String(format: "%+.0f", $0 * 100) })
                    compactSlider(title: "SOMBRAS", value: $settings.colorGrade.shadows, range: -1.0...1.0, format: { String(format: "%+.0f", $0 * 100) })
                    compactSlider(title: "BLANCOS", value: $settings.colorGrade.whites, range: -1.0...1.0, format: { String(format: "%+.0f", $0 * 100) })
                    compactSlider(title: "NEGROS", value: $settings.colorGrade.blacks, range: -1.0...1.0, format: { String(format: "%+.0f", $0 * 100) })
                    compactSlider(title: "SATURACIÓN", value: $settings.colorGrade.saturation, range: 0.0...2.0, format: { "\(Int($0 * 100))%" })
                    compactSlider(title: "TEMPERATURA", value: $settings.colorGrade.temperature, range: -1.0...1.0, format: { String(format: "%+.0f", $0 * 100) })
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.yellow.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .alert("Guardar LUT personalizado (.cube)", isPresented: $showSaveAlert) {
            TextField("Nombre del LUT", text: $newLookName)
            Button("Cancelar", role: .cancel) {}
            Button("Guardar") {
                let base = lutLibrary.lut(for: settings.selectedLUTID)
                if let saved = lutLibrary.saveCustomLookAsCube(
                    name: newLookName,
                    baseLUT: base,
                    applyBase: settings.lutEnabled,
                    intensity: settings.lutIntensity,
                    grade: settings.colorGrade
                ) {
                    settings.selectedLUTID = saved.id
                    settings.lutEnabled = true
                    settings.colorGrade.reset()
                    savedBanner = "Guardado: \(saved.name)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        savedBanner = nil
                    }
                }
            }
        } message: {
            Text("Se guardará el LUT actual con tus ajustes de iluminación, contraste, sombras y blancos como archivo .cube en tu iPhone.")
        }
    }

    private func compactSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: (Double) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
            }
            Slider(value: value, in: range)
                .tint(.yellow)
        }
        .frame(width: 122)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
