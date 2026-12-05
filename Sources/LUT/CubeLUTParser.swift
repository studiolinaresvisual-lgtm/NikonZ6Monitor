import Foundation
import Metal
import simd

/// Representa un LUT 3D listo para cargar en GPU como `MTLTexture` (.type3D).
struct CubeLUT: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int
    /// Datos en formato RGBA Float32 (4 floats por voxel: R, G, B, 1.0).
    let rgbaData: [Float]
    let isCustom: Bool
    let fileURL: URL?

    static func == (lhs: CubeLUT, rhs: CubeLUT) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.size == rhs.size
    }
}

enum CubeLUTError: LocalizedError {
    case invalidFile
    case unsupportedSize(Int)
    case incompleteData(expected: Int, found: Int)

    var errorDescription: String? {
        switch self {
        case .invalidFile:
            return "El archivo no es un LUT 3D .cube válido."
        case .unsupportedSize(let s):
            return "Tamaño LUT_3D_SIZE no soportado (\(s)). Debe estar entre 2 y 65."
        case .incompleteData(let expected, let found):
            return "El archivo .cube tiene datos incompletos (esperados \(expected), encontrados \(found))."
        }
    }
}

/// Parser de archivos `.cube` estándar (DaVinci Resolve, Nikon N-Log, Premiere, etc.)
/// y generador de presets cinematográficos integrados.
enum CubeLUTParser {

    /// Parsea un archivo `.cube` desde disco.
    static func parse(url: URL, customID: String? = nil) throws -> CubeLUT {
        let rawText = try String(contentsOf: url, encoding: .utf8)
        let defaultName = url.deletingPathExtension().lastPathComponent
        return try parse(
            text: rawText,
            fallbackName: defaultName,
            id: customID ?? "custom:\(url.lastPathComponent)",
            isCustom: true,
            fileURL: url
        )
    }

    static func parse(
        text: String,
        fallbackName: String,
        id: String,
        isCustom: Bool,
        fileURL: URL?
    ) throws -> CubeLUT {
        var title = fallbackName
        var size = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var values: [Float] = []

        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { return }

            if line.hasPrefix("TITLE") {
                let cleaned = line
                    .dropFirst("TITLE".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !cleaned.isEmpty { title = cleaned }
                return
            }

            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2, let parsed = Int(parts[1]) {
                    size = parsed
                    values.reserveCapacity(parsed * parsed * parsed * 4)
                }
                return
            }

            if line.hasPrefix("DOMAIN_MIN") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMin = SIMD3<Float>(r, g, b)
                }
                return
            }

            if line.hasPrefix("DOMAIN_MAX") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMax = SIMD3<Float>(r, g, b)
                }
                return
            }

            // Ignorar otras cabeceras (ej. LUT_1D_SIZE o palabras clave)
            if let firstChar = line.first, !(firstChar.isNumber || firstChar == "-" || firstChar == ".") {
                return
            }

            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 3,
                  let r = Float(parts[0]),
                  let g = Float(parts[1]),
                  let b = Float(parts[2]) else { return }

            let span = max(domainMax - domainMin, SIMD3<Float>(repeating: 0.0001))
            let nr = min(max((r - domainMin.x) / span.x, 0), 1)
            let ng = min(max((g - domainMin.y) / span.y, 0), 1)
            let nb = min(max((b - domainMin.z) / span.z, 0), 1)

            values.append(nr)
            values.append(ng)
            values.append(nb)
            values.append(1.0)
        }

        guard size >= 2 && size <= 65 else {
            throw size == 0 ? CubeLUTError.invalidFile : CubeLUTError.unsupportedSize(size)
        }

        let expectedVoxels = size * size * size
        let foundVoxels = values.count / 4
        guard foundVoxels == expectedVoxels else {
            throw CubeLUTError.incompleteData(expected: expectedVoxels, found: foundVoxels)
        }

        return CubeLUT(
            id: id,
            name: title,
            size: size,
            rgbaData: values,
            isCustom: isCustom,
            fileURL: fileURL
        )
    }

    /// Crea una `MTLTexture` 3D (`.rgba16Float` para filtrado trilineal por hardware en todos los iPhones).
    static func makeMetalTexture(from lut: CubeLUT, device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = lut.size
        descriptor.height = lut.size
        descriptor.depth = lut.size
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        // Convertir Float32 -> Float16 (IEEE 754 half-precision) para compatibilidad total con sampler linear en Metal iOS
        var halfData = [UInt16](repeating: 0, count: lut.rgbaData.count)
        for i in 0..<lut.rgbaData.count {
            halfData[i] = floatToHalf(lut.rgbaData[i])
        }

        let bytesPerRow = lut.size * 4 * MemoryLayout<UInt16>.size
        let bytesPerImage = bytesPerRow * lut.size

        halfData.withUnsafeBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: baseAddress,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }

        return texture
    }

    // MARK: - Presets integrados (listos sin importar ningún archivo)

    static func builtInPresets() -> [CubeLUT] {
        [
            makeProceduralLUT(id: "preset:nlog709", name: "N-Log → Rec.709", size: 17) { rgb in
                // Curva S de contraste + expansión de saturación pensada para perfiles planos / N-Log
                let lifted = clamp3((rgb - SIMD3<Float>(repeating: 0.08)) / 0.86)
                let contrasted = sCurve(lifted, strength: 0.55)
                let graded = adjustSaturation(contrasted, factor: 1.32)
                return clamp3(graded)
            },
            makeProceduralLUT(id: "preset:kodak2383", name: "Cine Film 2383", size: 17) { rgb in
                let contrasted = sCurve(rgb, strength: 0.45)
                let warmHighlights = SIMD3<Float>(
                    contrasted.x * 1.04 + 0.01,
                    contrasted.y * 1.00,
                    contrasted.z * 0.92 + 0.02
                )
                return clamp3(adjustSaturation(warmHighlights, factor: 1.12))
            },
            makeProceduralLUT(id: "preset:tealOrange", name: "Teal & Orange", size: 17) { rgb in
                let luma = dot(rgb, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let shadowWeight = clamp(1.0 - luma * 1.6, 0, 1)
                let highlightWeight = clamp((luma - 0.35) * 1.5, 0, 1)
                var c = sCurve(rgb, strength: 0.35)
                // Sombras frías (teal) + luces cálidas (naranja/piel)
                c += SIMD3<Float>(-0.06, 0.03, 0.08) * shadowWeight
                c += SIMD3<Float>(0.09, 0.02, -0.07) * highlightWeight
                return clamp3(adjustSaturation(c, factor: 1.18))
            },
            makeProceduralLUT(id: "preset:bwCine", name: "B&N Alto Contraste", size: 17) { rgb in
                let luma = dot(rgb, SIMD3<Float>(0.26, 0.65, 0.09))
                let v = sCurveScalar(luma, strength: 0.65)
                return SIMD3<Float>(v, v, v)
            }
        ]
    }

    private static func makeProceduralLUT(
        id: String,
        name: String,
        size: Int,
        transform: (SIMD3<Float>) -> SIMD3<Float>
    ) -> CubeLUT {
        var data: [Float] = []
        data.reserveCapacity(size * size * size * 4)
        let denom = Float(size - 1)

        // Orden estándar .cube: R cambia más rápido, luego G, luego B
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let input = SIMD3<Float>(Float(r) / denom, Float(g) / denom, Float(b) / denom)
                    let out = transform(input)
                    data.append(out.x)
                    data.append(out.y)
                    data.append(out.z)
                    data.append(1.0)
                }
            }
        }

        return CubeLUT(id: id, name: name, size: size, rgbaData: data, isCustom: false, fileURL: nil)
    }

    // MARK: - Helpers matemáticos

    private static func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(v, lo), hi)
    }

    private static func clamp3(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(clamp(v.x, 0, 1), clamp(v.y, 0, 1), clamp(v.z, 0, 1))
    }

    private static func sCurveScalar(_ x: Float, strength: Float) -> Float {
        let t = clamp(x, 0, 1)
        let smooth = t * t * (3 - 2 * t)
        return t * (1 - strength) + smooth * strength
    }

    private static func sCurve(_ v: SIMD3<Float>, strength: Float) -> SIMD3<Float> {
        SIMD3<Float>(
            sCurveScalar(v.x, strength: strength),
            sCurveScalar(v.y, strength: strength),
            sCurveScalar(v.z, strength: strength)
        )
    }

    private static func adjustSaturation(_ rgb: SIMD3<Float>, factor: Float) -> SIMD3<Float> {
        let luma = dot(rgb, SIMD3<Float>(0.2126, 0.7152, 0.0722))
        let gray = SIMD3<Float>(repeating: luma)
        return gray + (rgb - gray) * factor
    }

    /// Conversión IEEE-754 Float32 → Float16 sin depender de Float16 en arquitecturas antiguas.
    private static func floatToHalf(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        var exp = Int((bits >> 23) & 0xFF) - 127 + 15
        var frac = (bits >> 13) & 0x03FF

        if exp <= 0 {
            if exp < -10 { return sign }
            let mantissa = (bits & 0x007FFFFF) | 0x00800000
            let shift = 14 - exp
            return sign | UInt16(mantissa >> shift)
        } else if exp >= 31 {
            return sign | 0x7C00
        }
        return sign | UInt16(exp << 10) | UInt16(frac)
    }
}

/// Biblioteca persistente de LUTs (presets integrados + archivos `.cube` importados por el usuario).
@MainActor
final class LUTLibrary: ObservableObject {
    @Published private(set) var presets: [CubeLUT] = []
    @Published private(set) var customLUTs: [CubeLUT] = []
    @Published var lastImportError: String?

    var allLUTs: [CubeLUT] {
        presets + customLUTs
    }

    private var customDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        presets = CubeLUTParser.builtInPresets()
        reloadCustomLUTs()
    }

    func lut(for id: String?) -> CubeLUT? {
        guard let id else { return nil }
        return allLUTs.first(where: { $0.id == id })
    }

    func reloadCustomLUTs() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: customDirectory, includingPropertiesForKeys: nil) else {
            return
        }

        let loaded = files
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { try? CubeLUTParser.parse(url: $0) }

        customLUTs = loaded
    }

    /// Importa un archivo `.cube` seleccionado por el usuario desde Archivos / iCloud Drive.
    func importCubeFile(from sourceURL: URL) -> CubeLUT? {
        lastImportError = nil
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        do {
            // Validar antes de copiar
            _ = try CubeLUTParser.parse(url: sourceURL)

            let destURL = customDirectory.appendingPathComponent(sourceURL.lastPathComponent)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destURL)

            reloadCustomLUTs()
            return customLUTs.first(where: { $0.fileURL == destURL })
        } catch {
            lastImportError = error.localizedDescription
            return nil
        }
    }

    func deleteCustomLUT(_ lut: CubeLUT) {
        guard lut.isCustom, let url = lut.fileURL else { return }
        try? FileManager.default.removeItem(at: url)
        reloadCustomLUTs()
    }
}
