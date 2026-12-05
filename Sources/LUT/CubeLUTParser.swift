import Foundation
import Metal
import simd

/// Representa un LUT 3D listo para cargar en GPU como `MTLTexture` (.type3D).
struct CubeLUT: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int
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

/// Parser de archivos `.cube` estándar + catálogo cinematográfico 2026 calibrado para Nikon Z6 II
/// (Sony FX3, ARRI Alexa, RED IPP2, Blackmagic Gen5, N-Log y Kodak 2383) + exportador `.cube`.
enum CubeLUTParser {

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

    // MARK: - Catálogo Cinematográfico 2026 calibrado para Nikon Z6 II

    static func builtInPresets() -> [CubeLUT] {
        [
            // 1. Sony FX3 — S-Cinetone (tonos de piel cremosos, luces suaves, verdes/azules limpios)
            makeProceduralLUT(id: "preset:fx3_scinetone", name: "Sony FX3 · S-Cinetone", size: 17) { rgb in
                var c = rollOffHighlights(rgb, knee: 0.72, amount: 0.22)
                c = sCurve(c, strength: 0.36)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                // Suave calidez orgánica en tonos medios (piel) + sombras neutras ligeramente limpias
                let midWeight = max(0, 1.0 - abs(luma - 0.52) * 2.4)
                c += SIMD3<Float>(0.022, 0.008, -0.015) * midWeight
                // Desplazamiento sutil tipo ciencia de color Sony Cinema Line
                c = SIMD3<Float>(
                    c.x * 1.02 + c.y * 0.01 - c.z * 0.01,
                    c.y * 1.00 + c.z * 0.012,
                    c.z * 0.99 + c.y * 0.015
                )
                return clamp3(adjustSaturation(c, factor: 1.08))
            },

            // 2. Sony FX3 — Cine S-Log3 Look (contraste comercial moderno, sombras teal sutiles)
            makeProceduralLUT(id: "preset:fx3_cine2026", name: "Sony FX3 · Cine 2026", size: 17) { rgb in
                let expanded = clamp3((rgb - SIMD3<Float>(repeating: 0.04)) / 0.92)
                var c = sCurve(expanded, strength: 0.50)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let shadowW = clamp(1.0 - luma * 1.9, 0, 1)
                let hiW = clamp((luma - 0.45) * 1.6, 0, 1)
                c += SIMD3<Float>(-0.025, 0.010, 0.032) * shadowW
                c += SIMD3<Float>(0.028, 0.010, -0.020) * hiW
                return clamp3(adjustSaturation(c, factor: 1.15))
            },

            // 3. ARRI Alexa — Reveal Rec.709 (compresión fílmica de luces + piel natural tipo Alexa 35)
            makeProceduralLUT(id: "preset:arri_reveal", name: "ARRI Alexa · Reveal 709", size: 17) { rgb in
                // Suavizado orgánico de altas luces y pie de sombras tipo ARRI LogC4 → Reveal
                var c = rollOffHighlights(rgb, knee: 0.68, amount: 0.30)
                c = liftShadowToe(c, amount: 0.025)
                c = sCurve(c, strength: 0.44)
                // Matriz de color inspirada en ARRI: rojos cálidos profundos, verdes naturales suaves
                c = SIMD3<Float>(
                    c.x * 1.03 + c.y * 0.015 - c.z * 0.02,
                    c.x * 0.01 + c.y * 0.99 + c.z * 0.01,
                    -c.x * 0.01 + c.y * 0.02 + c.z * 0.98
                )
                return clamp3(adjustSaturation(c, factor: 1.06))
            },

            // 4. ARRI Alexa — Warm Cinema (luces doradas de cine, sombras densas limpias)
            makeProceduralLUT(id: "preset:arri_warm", name: "ARRI Alexa · Warm Cinema", size: 17) { rgb in
                var c = rollOffHighlights(rgb, knee: 0.66, amount: 0.28)
                c = sCurve(c, strength: 0.52)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let hiW = clamp((luma - 0.35) * 1.4, 0, 1)
                let shW = clamp(1.0 - luma * 2.2, 0, 1)
                c += SIMD3<Float>(0.048, 0.022, -0.032) * hiW
                c += SIMD3<Float>(-0.012, 0.002, 0.018) * shW
                return clamp3(adjustSaturation(c, factor: 1.10))
            },

            // 5. RED V-Raptor — IPP2 Cinema (contraste contundente, negros limpios, color rico)
            makeProceduralLUT(id: "preset:red_ipp2", name: "RED V-Raptor · IPP2 Cine", size: 17) { rgb in
                var c = sCurve(rgb, strength: 0.60)
                c = rollOffHighlights(c, knee: 0.75, amount: 0.24)
                // Micro-empuje en rojos y azules profundos estilo IPP2 Medium Contrast / Soft Roll-Off
                c = SIMD3<Float>(
                    c.x * 1.05 - c.y * 0.015,
                    c.y * 0.985 + c.z * 0.01,
                    c.z * 1.03 - c.x * 0.015
                )
                return clamp3(adjustSaturation(c, factor: 1.18))
            },

            // 6. Blackmagic — Gen5 Film (documental / cine moderno, roll-off sedoso y sombras frías sutiles)
            makeProceduralLUT(id: "preset:bmd_gen5", name: "Blackmagic · Gen5 Film", size: 17) { rgb in
                var c = liftShadowToe(rgb, amount: 0.03)
                c = rollOffHighlights(c, knee: 0.65, amount: 0.32)
                c = sCurve(c, strength: 0.42)
                let luma = dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let shW = clamp(1.0 - luma * 1.8, 0, 1)
                c += SIMD3<Float>(-0.022, 0.012, 0.026) * shW
                return clamp3(adjustSaturation(c, factor: 1.09))
            },

            // 7. Nikon N-Log → Rec.709 (conversión neutra limpia)
            makeProceduralLUT(id: "preset:nlog709", name: "Nikon · N-Log → Rec.709", size: 17) { rgb in
                let lifted = clamp3((rgb - SIMD3<Float>(repeating: 0.07)) / 0.87)
                let contrasted = sCurve(lifted, strength: 0.52)
                return clamp3(adjustSaturation(contrasted, factor: 1.28))
            },

            // 8. Kodak 2383 — Theatrical Print Film
            makeProceduralLUT(id: "preset:kodak2383", name: "Kodak 2383 · Print Film", size: 17) { rgb in
                let contrasted = sCurve(rgb, strength: 0.56)
                let luma = dot(contrasted, SIMD3<Float>(0.2126, 0.7152, 0.0722))
                let shW = clamp(1.0 - luma * 1.7, 0, 1)
                let hiW = clamp((luma - 0.40) * 1.5, 0, 1)
                var c = contrasted
                c += SIMD3<Float>(-0.038, 0.014, 0.044) * shW
                c += SIMD3<Float>(0.052, 0.018, -0.048) * hiW
                return clamp3(adjustSaturation(c, factor: 1.14))
            },

            // 9. Noir B&N — Cine
            makeProceduralLUT(id: "preset:bwCine", name: "Noir B&N · Cine", size: 17) { rgb in
                let luma = dot(rgb, SIMD3<Float>(0.26, 0.65, 0.09))
                let v = sCurveScalar(luma, strength: 0.68)
                return SIMD3<Float>(v, v, v)
            }
        ]
    }

    /// Evalúa un `LiveColorGrade` en CPU con la misma matemática que `MonitorShaders.metal`
    /// para hornear (exportar) el look actual del usuario a un archivo `.cube` real.
    static func applyLiveGradeCPU(_ input: SIMD3<Float>, grade: LiveColorGrade) -> SIMD3<Float> {
        var c = input
        // Exposición
        let expMul = powf(2.0, Float(grade.exposure))
        c *= expMul

        // Temperatura
        let temp = Float(grade.temperature) * 0.14
        c += SIMD3<Float>(temp, temp * 0.15, -temp)

        // Sombras y Altas Luces
        let luma = dot(clamp3(c), SIMD3<Float>(0.2126, 0.7152, 0.0722))
        let shadowMask = powf(1.0 - luma, 2.0)
        let highlightMask = powf(luma, 2.0)
        c += SIMD3<Float>(repeating: Float(grade.shadows) * 0.25 * shadowMask)
        c += SIMD3<Float>(repeating: Float(grade.highlights) * 0.25 * highlightMask)

        // Blancos y Negros
        let blackPt = Float(-grade.blacks) * 0.15
        let whitePt = 1.0 - Float(grade.whites) * 0.15
        let denom = max(whitePt - blackPt, 0.1)
        c = (c - SIMD3<Float>(repeating: blackPt)) / denom

        // Contraste en torno al gris medio 0.5
        c = (c - SIMD3<Float>(repeating: 0.5)) * Float(grade.contrast) + SIMD3<Float>(repeating: 0.5)

        // Saturación
        c = adjustSaturation(clamp3(c), factor: Float(grade.saturation))
        return clamp3(c)
    }

    /// Genera texto `.cube` 17×17×17 combinando el LUT base (si está activo) + los ajustes en vivo.
    static func exportCubeText(title: String, baseLUT: CubeLUT?, applyBase: Bool, intensity: Double, grade: LiveColorGrade) -> String {
        let size = 17
        let denom = Float(size - 1)
        var lines: [String] = [
            "# Generado por MonitorFlow",
            "TITLE \"\(title)\"",
            "LUT_3D_SIZE \(size)",
            "DOMAIN_MIN 0.0 0.0 0.0",
            "DOMAIN_MAX 1.0 1.0 1.0"
        ]
        lines.reserveCapacity(size * size * size + 6)

        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    var c = SIMD3<Float>(Float(r) / denom, Float(g) / denom, Float(b) / denom)
                    if applyBase, let lut = baseLUT {
                        let sampled = sampleLUTCPU(lut, rgb: c)
                        let t = Float(min(max(intensity, 0), 1))
                        c = c * (1.0 - t) + sampled * t
                    }
                    c = applyLiveGradeCPU(c, grade: grade)
                    lines.append(String(format: "%.5f %.5f %.5f", c.x, c.y, c.z))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func sampleLUTCPU(_ lut: CubeLUT, rgb: SIMD3<Float>) -> SIMD3<Float> {
        let maxIdx = Float(lut.size - 1)
        let ri = Int(round(clamp(rgb.x, 0, 1) * maxIdx))
        let gi = Int(round(clamp(rgb.y, 0, 1) * maxIdx))
        let bi = Int(round(clamp(rgb.z, 0, 1) * maxIdx))
        let idx = ((bi * lut.size + gi) * lut.size + ri) * 4
        guard idx + 2 < lut.rgbaData.count else { return rgb }
        return SIMD3<Float>(lut.rgbaData[idx], lut.rgbaData[idx + 1], lut.rgbaData[idx + 2])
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

    // MARK: - Helpers de Ciencia de Color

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

    private static func rollOffHighlights(_ v: SIMD3<Float>, knee: Float, amount: Float) -> SIMD3<Float> {
        func compress(_ x: Float) -> Float {
            guard x > knee else { return x }
            let over = (x - knee) / max(1.0 - knee, 0.001)
            let soft = over / (1.0 + over * amount * 2.5)
            return knee + soft * (1.0 - knee)
        }
        return SIMD3<Float>(compress(v.x), compress(v.y), compress(v.z))
    }

    private static func liftShadowToe(_ v: SIMD3<Float>, amount: Float) -> SIMD3<Float> {
        v * (1.0 - amount) + SIMD3<Float>(repeating: amount)
    }

    private static func adjustSaturation(_ rgb: SIMD3<Float>, factor: Float) -> SIMD3<Float> {
        let luma = dot(rgb, SIMD3<Float>(0.2126, 0.7152, 0.0722))
        let gray = SIMD3<Float>(repeating: luma)
        return gray + (rgb - gray) * factor
    }

    private static func floatToHalf(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = (bits >> 13) & 0x03FF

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

/// Biblioteca persistente de LUTs (catálogo Cinema 2026 + `.cube` importados o guardados en vivo).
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

    func importCubeFile(from sourceURL: URL) -> CubeLUT? {
        lastImportError = nil
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        do {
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

    /// Guarda el ajuste de LUT + controles en vivo como un archivo `.cube` real en el iPhone.
    func saveCustomLookAsCube(
        name: String,
        baseLUT: CubeLUT?,
        applyBase: Bool,
        intensity: Double,
        grade: LiveColorGrade
    ) -> CubeLUT? {
        let safeTitle = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Mi Look" : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeFile = safeTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let destURL = customDirectory.appendingPathComponent("\(safeFile).cube")
        let cubeText = CubeLUTParser.exportCubeText(
            title: safeTitle,
            baseLUT: baseLUT,
            applyBase: applyBase,
            intensity: intensity,
            grade: grade
        )
        do {
            try cubeText.write(to: destURL, atomically: true, encoding: .utf8)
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
