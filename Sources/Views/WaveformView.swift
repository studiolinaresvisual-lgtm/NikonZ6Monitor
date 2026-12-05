import SwiftUI

/// Ventana flotante de Scopes estilo Atomos Ninja: Waveform (Luma), RGB Parade e Histograma.
struct WaveformView: View {
    let mode: ScopeMode
    let data: ScopeData

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(mode.rawValue.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                if mode != .histogram {
                    Text("0–100 IRE")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            Canvas { context, size in
                drawGrid(in: &context, size: size)
                switch mode {
                case .off:
                    break
                case .lumaWaveform:
                    drawWaveform(in: &context, size: size, values: data.lumaWaveform, color: Color(red: 0.25, green: 0.95, blue: 0.55), xOffset: 0, widthFraction: 1.0)
                case .rgbParade:
                    let third: CGFloat = 1.0 / 3.0
                    drawWaveform(in: &context, size: size, values: data.rParade, color: Color(red: 1.0, green: 0.28, blue: 0.28), xOffset: 0, widthFraction: third)
                    drawWaveform(in: &context, size: size, values: data.gParade, color: Color(red: 0.25, green: 0.98, blue: 0.40), xOffset: size.width * third, widthFraction: third)
                    drawWaveform(in: &context, size: size, values: data.bParade, color: Color(red: 0.30, green: 0.62, blue: 1.0), xOffset: size.width * third * 2, widthFraction: third)
                case .histogram:
                    drawHistogram(in: &context, size: size)
                }
            }
            .frame(width: 210, height: 92)
        }
        .padding(8)
        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
        )
        .allowsHitTesting(false)
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        let levels: [CGFloat] = [0.0, 0.25, 0.5, 0.75, 1.0]
        for lvl in levels {
            let y = size.height * (1.0 - lvl)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(path, with: .color(.white.opacity(lvl == 0.5 ? 0.22 : 0.12)), lineWidth: 0.6)
        }
    }

    private func drawWaveform(
        in context: inout GraphicsContext,
        size: CGSize,
        values: [Float],
        color: Color,
        xOffset: CGFloat,
        widthFraction: CGFloat
    ) {
        let cols = ScopeData.columns
        let rows = ScopeData.rows
        let regionWidth = size.width * widthFraction
        let cellW = max(regionWidth / CGFloat(cols), 1.0)
        let cellH = max(size.height / CGFloat(rows), 1.2)

        for x in 0..<cols {
            let colBase = x * rows
            let px = xOffset + (CGFloat(x) / CGFloat(cols)) * regionWidth
            for r in 0..<rows {
                let intensity = values[colBase + r]
                guard intensity > 0.05 else { continue }
                let py = size.height - (CGFloat(r + 1) / CGFloat(rows)) * size.height
                let rect = CGRect(x: px, y: py, width: cellW, height: cellH)
                context.fill(Path(rect), with: .color(color.opacity(Double(intensity) * 0.95)))
            }
        }
    }

    private func drawHistogram(in context: inout GraphicsContext, size: CGSize) {
        drawHistCurve(in: &context, size: size, bins: data.histR, color: .red.opacity(0.45))
        drawHistCurve(in: &context, size: size, bins: data.histG, color: .green.opacity(0.45))
        drawHistCurve(in: &context, size: size, bins: data.histB, color: .blue.opacity(0.45))
        drawHistCurve(in: &context, size: size, bins: data.histLuma, color: .white.opacity(0.55))
    }

    private func drawHistCurve(in context: inout GraphicsContext, size: CGSize, bins: [Float], color: Color) {
        let count = bins.count
        guard count > 1 else { return }

        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for i in 0..<count {
            let x = (CGFloat(i) / CGFloat(count - 1)) * size.width
            let y = size.height * (1.0 - CGFloat(bins[i]))
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }
}

/// Barra leyenda IRE cuando False Color está activo (estilo Atomos Ninja).
struct FalseColorLegendView: View {
    private let stops: [(String, Color)] = [
        ("0", Color(red: 0.45, green: 0.0, blue: 0.78)),
        ("10", Color(red: 0.05, green: 0.30, blue: 0.95)),
        ("45", Color(red: 0.12, green: 0.82, blue: 0.25)),
        ("65", Color(red: 1.0, green: 0.48, blue: 0.68)),
        ("90", Color(red: 1.0, green: 0.88, blue: 0.10)),
        ("100", Color(red: 0.98, green: 0.08, blue: 0.08))
    ]

    var body: some View {
        HStack(spacing: 4) {
            Text("IRE")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
            ForEach(stops, id: \.0) { label, color in
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color)
                        .frame(width: 10, height: 8)
                    Text(label)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.72), in: Capsule())
        .allowsHitTesting(false)
    }
}
