import SwiftUI
import simd

/// Modo de ajuste de imagen en pantalla completa.
enum DisplayFillMode: String, CaseIterable, Identifiable {
    case fit = "Ajustar (Sin recorte)"
    case fill = "Llenar pantalla"

    var id: String { rawValue }
}

/// Relación de aspecto para las guías de encuadre (cine / redes).
enum AspectGuide: String, CaseIterable, Identifiable {
    case none = "Sin marco"
    case ratio16x9 = "16:9 (Video)"
    case ratio239 = "2.39:1 (Cine)"
    case ratio9x16 = "9:16 (Vertical)"
    case ratio4x5 = "4:5 (Retrato)"

    var id: String { rawValue }

    var aspectRatio: CGFloat? {
        switch self {
        case .none: return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio239: return 2.39
        case .ratio9x16: return 9.0 / 16.0
        case .ratio4x5: return 4.0 / 5.0
        }
    }
}

/// Calidad del flujo Live View (propiedad Nikon PTP 0xD1AC).
enum LiveViewQuality: UInt8, CaseIterable, Identifiable {
    case high = 2      // XGA (~1024x680 en Nikon Z6 II)
    case standard = 1  // VGA (~640x426, menor tamaño por cuadro)

    var id: UInt8 { rawValue }

    var label: String {
        switch self {
        case .high: return "Máxima (XGA ~1024×680)"
        case .standard: return "Estándar (VGA ~640×426)"
        }
    }
}

/// Color de resaltado para Focus Peaking (estilo Atomos Ninja).
enum PeakingColor: String, CaseIterable, Identifiable {
    case red = "Rojo"
    case green = "Verde"
    case yellow = "Amarillo"
    case cyan = "Cian"
    case white = "Blanco"

    var id: String { rawValue }

    var simdColor: SIMD4<Float> {
        switch self {
        case .red: return SIMD4<Float>(1.0, 0.15, 0.15, 1.0)
        case .green: return SIMD4<Float>(0.15, 1.0, 0.30, 1.0)
        case .yellow: return SIMD4<Float>(1.0, 0.90, 0.10, 1.0)
        case .cyan: return SIMD4<Float>(0.10, 0.92, 1.0, 1.0)
        case .white: return SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
        }
    }
}

/// Descompresión anamórfica (Anamorphic De-squeeze).
enum AnamorphicRatio: Double, CaseIterable, Identifiable {
    case none = 1.0
    case x133 = 1.33
    case x150 = 1.50
    case x180 = 1.80
    case x200 = 2.00

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .none: return "1.0x (Normal)"
        case .x133: return "1.33x"
        case .x150: return "1.5x"
        case .x180: return "1.8x"
        case .x200: return "2.0x"
        }
    }
}

/// Modos de monitorización técnica (Scopes estilo Atomos Ninja).
enum ScopeMode: String, CaseIterable, Identifiable {
    case off = "Desactivado"
    case lumaWaveform = "Waveform (Luma)"
    case rgbParade = "RGB Parade"
    case histogram = "Histograma"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .lumaWaveform: return "WFM"
        case .rgbParade: return "RGB"
        case .histogram: return "HIST"
        }
    }

    func next() -> ScopeMode {
        let all = ScopeMode.allCases
        guard let idx = all.firstIndex(of: self) else { return .off }
        return all[(idx + 1) % all.count]
    }
}

/// Configuración visual y herramientas estilo Atomos Ninja.
@MainActor
final class MonitorSettings: ObservableObject {
    // MARK: - Encuadre y Pantalla Completa
    @Published var fillMode: DisplayFillMode = .fill
    @Published var mirrorHorizontal: Bool = false
    @Published var mirrorVertical: Bool = false
    @Published var anamorphicRatio: AnamorphicRatio = .none
    @Published var zoomScale: CGFloat = 1.0

    // MARK: - Guías y Telemetría
    @Published var showRuleOfThirds: Bool = true
    @Published var showCenterCrosshair: Bool = false
    @Published var aspectGuide: AspectGuide = .none
    @Published var guideMaskOpacity: Double = 0.6
    @Published var showTelemetry: Bool = true

    // MARK: - 3D LUT en Tiempo Real (.cube y presets)
    @Published var lutEnabled: Bool = false
    @Published var selectedLUTID: String = "preset:nlog709"
    @Published var lutIntensity: Double = 1.0
    @Published var lutSplitScreen: Bool = false

    // MARK: - Herramientas de Exposición y Enfoque (Atomos Ninja)
    @Published var focusPeakingEnabled: Bool = false
    @Published var peakingColor: PeakingColor = .red
    /// Sensibilidad de 0.1 (solo bordes muy nítidos) a 0.9 (muy sensible).
    @Published var peakingSensitivity: Double = 0.55

    @Published var falseColorEnabled: Bool = false
    @Published var zebrasEnabled: Bool = false
    /// Umbral de cebras IRE (0.70 = piel / 70%, 0.95 = altas luces / 95%).
    @Published var zebraThreshold: Double = 0.90

    @Published var monochromeEnabled: Bool = false

    // MARK: - Scopes (Waveform / RGB Parade / Histograma)
    @Published var scopeMode: ScopeMode = .off

    // MARK: - Nikon PTP
    @Published var liveViewQuality: LiveViewQuality = .high
}
