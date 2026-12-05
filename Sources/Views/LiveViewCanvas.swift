import CoreGraphics
import QuartzCore
import SwiftUI
import UIKit

/// Lienzo de alto rendimiento que dibuja cada `CGImage` directo en un `CALayer`
/// sin animaciones implícitas ni re-renderizado de SwiftUI para mínima latencia.
struct LiveViewCanvas: UIViewRepresentable {
    let image: CGImage?
    let fillMode: DisplayFillMode
    let mirrorHorizontal: Bool
    let mirrorVertical: Bool
    let zoomScale: CGFloat

    func makeUIView(context: Context) -> LiveViewLayerView {
        let view = LiveViewLayerView()
        view.backgroundColor = .black
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ uiView: LiveViewLayerView, context: Context) {
        uiView.update(
            image: image,
            fillMode: fillMode,
            mirrorHorizontal: mirrorHorizontal,
            mirrorVertical: mirrorVertical,
            zoomScale: zoomScale
        )
    }
}

final class LiveViewLayerView: UIView {
    private let imageLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageLayer.backgroundColor = UIColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspectFill
        layer.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func update(
        image: CGImage?,
        fillMode: DisplayFillMode,
        mirrorHorizontal: Bool,
        mirrorVertical: Bool,
        zoomScale: CGFloat
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageLayer.contents = image
        imageLayer.contentsGravity = (fillMode == .fill) ? .resizeAspectFill : .resizeAspect

        let sx: CGFloat = (mirrorHorizontal ? -1.0 : 1.0) * max(1.0, zoomScale)
        let sy: CGFloat = (mirrorVertical ? -1.0 : 1.0) * max(1.0, zoomScale)
        imageLayer.transform = CATransform3DMakeScale(sx, sy, 1.0)

        CATransaction.commit()
    }
}
