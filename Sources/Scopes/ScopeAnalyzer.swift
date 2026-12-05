import CoreGraphics
import Foundation

/// Resultado precalculado de Waveform / RGB Parade / Histograma para renderizar a 60 fps en SwiftUI Canvas.
struct ScopeData {
    static let columns = 96
    static let rows = 48
    static let histBins = 64

    /// Matriz plana [col * rows + row] con intensidad normalizada 0..1 para Waveform Luma.
    let lumaWaveform: [Float]
    /// Matrices planas para RGB Parade (mismas dimensiones que lumaWaveform).
    let rParade: [Float]
    let gParade: [Float]
    let bParade: [Float]
    /// Histogramas normalizados 0..1 de 64 bins.
    let histLuma: [Float]
    let histR: [Float]
    let histG: [Float]
    let histB: [Float]

    static let empty = ScopeData(
        lumaWaveform: [Float](repeating: 0, count: columns * rows),
        rParade: [Float](repeating: 0, count: columns * rows),
        gParade: [Float](repeating: 0, count: columns * rows),
        bParade: [Float](repeating: 0, count: columns * rows),
        histLuma: [Float](repeating: 0, count: histBins),
        histR: [Float](repeating: 0, count: histBins),
        histG: [Float](repeating: 0, count: histBins),
        histB: [Float](repeating: 0, count: histBins)
    )
}

/// Analizador ligero en hilo secundario (< 1 ms por cuadro) para Waveform, RGB Parade e Histograma.
final class ScopeAnalyzer {
    private let queue = DispatchQueue(label: "com.nikonz6monitor.scopes", qos: .utility)
    private let lock = NSLock()
    private var busy = false

    func analyze(image: CGImage, mode: ScopeMode, completion: @escaping (ScopeData) -> Void) {
        guard mode != .off else { return }

        lock.lock()
        if busy {
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()

        queue.async { [weak self] in
            defer {
                self?.lock.lock()
                self?.busy = false
                self?.lock.unlock()
            }

            let data = Self.computeScopeData(from: image)
            DispatchQueue.main.async {
                completion(data)
            }
        }
    }

    private static func computeScopeData(from image: CGImage) -> ScopeData {
        let w = ScopeData.columns
        let h = 64
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: h * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return .empty
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let rows = ScopeData.rows
        let bins = ScopeData.histBins
        var lumaWfm = [Float](repeating: 0, count: w * rows)
        var rWfm = [Float](repeating: 0, count: w * rows)
        var gWfm = [Float](repeating: 0, count: w * rows)
        var bWfm = [Float](repeating: 0, count: w * rows)

        var histL = [Float](repeating: 0, count: bins)
        var histR = [Float](repeating: 0, count: bins)
        var histG = [Float](repeating: 0, count: bins)
        var histB = [Float](repeating: 0, count: bins)

        let rowScale = Float(rows - 1) / 255.0
        let binScale = Float(bins - 1) / 255.0

        for y in 0..<h {
            let rowOffset = y * bytesPerRow
            for x in 0..<w {
                let idx = rowOffset + x * 4
                let r = Float(pixels[idx])
                let g = Float(pixels[idx + 1])
                let b = Float(pixels[idx + 2])
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b

                let colBase = x * rows
                lumaWfm[colBase + Int(luma * rowScale)] += 1
                rWfm[colBase + Int(r * rowScale)] += 1
                gWfm[colBase + Int(g * rowScale)] += 1
                bWfm[colBase + Int(b * rowScale)] += 1

                histL[Int(luma * binScale)] += 1
                histR[Int(r * binScale)] += 1
                histG[Int(g * binScale)] += 1
                histB[Int(b * binScale)] += 1
            }
        }

        // Normalización suave para visibilidad estilo monitor broadcast
        let wfmNorm: Float = 1.0 / 6.0
        for i in 0..<lumaWfm.count {
            lumaWfm[i] = min(lumaWfm[i] * wfmNorm, 1.0)
            rWfm[i] = min(rWfm[i] * wfmNorm, 1.0)
            gWfm[i] = min(gWfm[i] * wfmNorm, 1.0)
            bWfm[i] = min(bWfm[i] * wfmNorm, 1.0)
        }

        let maxHist = max(histL.max() ?? 1, max(histR.max() ?? 1, max(histG.max() ?? 1, histB.max() ?? 1)))
        let invHist = maxHist > 0 ? 1.0 / maxHist : 1.0
        for i in 0..<bins {
            histL[i] *= invHist
            histR[i] *= invHist
            histG[i] *= invHist
            histB[i] *= invHist
        }

        return ScopeData(
            lumaWaveform: lumaWfm,
            rParade: rWfm,
            gParade: gWfm,
            bParade: bWfm,
            histLuma: histL,
            histR: histR,
            histG: histG,
            histB: histB
        )
    }
}
