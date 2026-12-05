import SwiftUI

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

    /// Ancho / Alto del marco guía.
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

/// Configuración visual y de rendimiento editable desde la app o desde el código.
/// Puedes cambiar los valores por defecto aquí mismo para personalizar tu monitor.
@MainActor
final class MonitorSettings: ObservableObject {
    /// Ajustar (muestra el 100% del sensor) o Llenar (ocupa toda la pantalla sin bordes negros).
    @Published var fillMode: DisplayFillMode = .fill

    /// Volteo horizontal (útil cuando usas el iPhone para grabarte a ti mismo).
    @Published var mirrorHorizontal: Bool = false

    /// Volteo vertical (útil si montas el iPhone invertido en un rig).
    @Published var mirrorVertical: Bool = false

    /// Mostrar cuadrícula de regla de tercios.
    @Published var showRuleOfThirds: Bool = true

    /// Mostrar cruz en el centro del encuadre.
    @Published var showCenterCrosshair: Bool = false

    /// Marco de aspecto cinematográfico / vertical.
    @Published var aspectGuide: AspectGuide = .none

    /// Opacidad de las bandas negras fuera del marco de aspecto (0.0 a 0.9).
    @Published var guideMaskOpacity: Double = 0.6

    /// Mostrar barra compacta con FPS, resolución y latencia en una esquina.
    @Published var showTelemetry: Bool = true

    /// Calidad objetivo de Live View PTP (0xD1AC).
    @Published var liveViewQuality: LiveViewQuality = .high

    /// Nivel de zoom digital local para revisar el enfoque (1.0x a 4.0x).
    @Published var zoomScale: CGFloat = 1.0
}
