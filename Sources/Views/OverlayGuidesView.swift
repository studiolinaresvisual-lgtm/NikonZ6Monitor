import SwiftUI

/// Guías visuales personalizables sobre la imagen a pantalla completa:
/// regla de tercios, cruz central y marcos de relación de aspecto (16:9, 2.39:1, 9:16, 4:5).
struct OverlayGuidesView: View {
    @ObservedObject var settings: MonitorSettings

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 1. Máscara de relación de aspecto (cine / redes)
                if let targetRatio = settings.aspectGuide.aspectRatio {
                    aspectMask(in: geo.size, targetRatio: targetRatio)
                }

                // 2. Cuadrícula de regla de tercios
                if settings.showRuleOfThirds {
                    ruleOfThirdsGrid(in: geo.size)
                }

                // 3. Cruz central para encuadre y foco
                if settings.showCenterCrosshair {
                    centerCrosshair(in: geo.size)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func ruleOfThirdsGrid(in size: CGSize) -> some View {
        Path { path in
            let w = size.width
            let h = size.height

            // Líneas verticales
            path.move(to: CGPoint(x: w / 3, y: 0))
            path.addLine(to: CGPoint(x: w / 3, y: h))
            path.move(to: CGPoint(x: 2 * w / 3, y: 0))
            path.addLine(to: CGPoint(x: 2 * w / 3, y: h))

            // Líneas horizontales
            path.move(to: CGPoint(x: 0, y: h / 3))
            path.addLine(to: CGPoint(x: w, y: h / 3))
            path.move(to: CGPoint(x: 0, y: 2 * h / 3))
            path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
        }
        .stroke(Color.white.opacity(0.32), lineWidth: 0.75)
    }

    private func centerCrosshair(in size: CGSize) -> some View {
        let cx = size.width / 2
        let cy = size.height / 2
        let arm: CGFloat = 14

        return Path { path in
            path.move(to: CGPoint(x: cx - arm, y: cy))
            path.addLine(to: CGPoint(x: cx + arm, y: cy))
            path.move(to: CGPoint(x: cx, y: cy - arm))
            path.addLine(to: CGPoint(x: cx, y: cy + arm))
        }
        .stroke(Color.yellow.opacity(0.85), lineWidth: 1.2)
    }

    private func aspectMask(in size: CGSize, targetRatio: CGFloat) -> some View {
        let currentRatio = size.width / max(size.height, 1)
        let boxWidth: CGFloat
        let boxHeight: CGFloat

        if currentRatio > targetRatio {
            boxHeight = size.height
            boxWidth = boxHeight * targetRatio
        } else {
            boxWidth = size.width
            boxHeight = boxWidth / targetRatio
        }

        let rect = CGRect(
            x: (size.width - boxWidth) / 2,
            y: (size.height - boxHeight) / 2,
            width: boxWidth,
            height: boxHeight
        )

        return ZStack {
            // Sombra exterior al marco
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
            }
            .fill(Color.black.opacity(settings.guideMaskOpacity), style: FillStyle(eoFill: true))

            // Borde sutil del encuadre
            Rectangle()
                .stroke(Color.white.opacity(0.65), lineWidth: 1)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
    }
}
