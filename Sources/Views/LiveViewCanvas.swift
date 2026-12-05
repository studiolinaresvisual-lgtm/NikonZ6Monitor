import CoreGraphics
import Metal
import MetalKit
import SwiftUI
import simd

/// Uniforms idénticos en layout (6 x SIMD4<Float>) a `MonitorUniforms` en `MonitorShaders.metal`.
struct MonitorUniforms {
    var geometry: SIMD4<Float>
    var lutParams: SIMD4<Float>
    var peakingParams: SIMD4<Float>
    var peakingColor: SIMD4<Float>
    var exposureParams: SIMD4<Float>
    var miscParams: SIMD4<Float>
}

/// Lienzo acelerado por GPU (Metal) que procesa en tiempo real:
/// 3D LUT (.cube), Focus Peaking, False Color, Zebras, Monocromo, Anamorphic De-squeeze, Zoom y Espejo.
struct LiveViewCanvas: UIViewRepresentable {
    let image: CGImage?
    let activeLUT: CubeLUT?
    let fillMode: DisplayFillMode
    let mirrorHorizontal: Bool
    let mirrorVertical: Bool
    let anamorphicRatio: AnamorphicRatio
    let zoomScale: CGFloat

    // Herramientas Atomos Ninja
    let lutEnabled: Bool
    let lutIntensity: Double
    let lutSplitScreen: Bool
    let focusPeakingEnabled: Bool
    let peakingColor: PeakingColor
    let peakingSensitivity: Double
    let falseColorEnabled: Bool
    let zebrasEnabled: Bool
    let zebraThreshold: Double
    let monochromeEnabled: Bool

    func makeCoordinator() -> MonitorMetalRenderer {
        MonitorMetalRenderer()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.framebufferOnly = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.backgroundColor = .black
        // Dibujamos bajo demanda cuando llega un frame o cambia un ajuste (excepto con cebras animadas).
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.preferredFramesPerSecond = 60
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        let renderer = context.coordinator
        renderer.updateState(
            image: image,
            activeLUT: activeLUT,
            fillMode: fillMode,
            mirrorHorizontal: mirrorHorizontal,
            mirrorVertical: mirrorVertical,
            anamorphicRatio: anamorphicRatio,
            zoomScale: zoomScale,
            lutEnabled: lutEnabled,
            lutIntensity: lutIntensity,
            lutSplitScreen: lutSplitScreen,
            focusPeakingEnabled: focusPeakingEnabled,
            peakingColor: peakingColor,
            peakingSensitivity: peakingSensitivity,
            falseColorEnabled: falseColorEnabled,
            zebrasEnabled: zebrasEnabled,
            zebraThreshold: zebraThreshold,
            monochromeEnabled: monochromeEnabled
        )

        // Si las cebras están activas y hay señal, animamos suavemente a 30 fps; si no, render bajo demanda (0% GPU en reposo).
        let shouldAnimate = zebrasEnabled && image != nil
        uiView.isPaused = !shouldAnimate
        uiView.enableSetNeedsDisplay = !shouldAnimate
        if shouldAnimate {
            uiView.preferredFramesPerSecond = 30
        } else {
            uiView.setNeedsDisplay()
        }
    }
}

final class MonitorMetalRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private let textureLoader: MTKTextureLoader?

    private var videoTexture: MTLTexture?
    private var lastCGImageID: ObjectIdentifier?
    private var imageSize: CGSize = .zero

    private var lutTexture: MTLTexture?
    private var fallbackLUTTexture: MTLTexture?
    private var loadedLUTID: String?
    private var loadedLUTSize: Float = 2.0

    // Estado de render actual
    private var fillMode: DisplayFillMode = .fill
    private var mirrorH = false
    private var mirrorV = false
    private var anamorphic: Double = 1.0
    private var zoom: Float = 1.0

    private var lutEnabled = false
    private var lutIntensity: Float = 1.0
    private var lutSplitScreen = false

    private var peakingEnabled = false
    private var peakingColor = SIMD4<Float>(1, 0.15, 0.15, 1)
    private var peakingSensitivity: Float = 0.55

    private var falseColorEnabled = false
    private var zebrasEnabled = false
    private var zebraThreshold: Float = 0.90
    private var monochromeEnabled = false

    private let startTime = CFAbsoluteTimeGetCurrent()

    override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        self.textureLoader = dev.map { MTKTextureLoader(device: $0) }
        super.init()

        if let dev {
            buildPipeline(device: dev)
            fallbackLUTTexture = makeIdentityLUTTexture(device: dev)
        }
    }

    private func buildPipeline(device: MTLDevice) {
        guard let library = device.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "monitorVertexShader"),
              let fragmentFn = library.makeFunction(name: "monitorFragmentShader") else {
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }

    /// LUT 3D identidad 2×2×2 para que el slot de textura 3D nunca sea nil en Metal.
    private func makeIdentityLUTTexture(device: MTLDevice) -> MTLTexture? {
        let identity = CubeLUT(
            id: "identity",
            name: "Identity",
            size: 2,
            rgbaData: [
                0, 0, 0, 1,  1, 0, 0, 1,
                0, 1, 0, 1,  1, 1, 0, 1,
                0, 0, 1, 1,  1, 0, 1, 1,
                0, 1, 1, 1,  1, 1, 1, 1
            ],
            isCustom: false,
            fileURL: nil
        )
        return CubeLUTParser.makeMetalTexture(from: identity, device: device)
    }

    func updateState(
        image: CGImage?,
        activeLUT: CubeLUT?,
        fillMode: DisplayFillMode,
        mirrorHorizontal: Bool,
        mirrorVertical: Bool,
        anamorphicRatio: AnamorphicRatio,
        zoomScale: CGFloat,
        lutEnabled: Bool,
        lutIntensity: Double,
        lutSplitScreen: Bool,
        focusPeakingEnabled: Bool,
        peakingColor: PeakingColor,
        peakingSensitivity: Double,
        falseColorEnabled: Bool,
        zebrasEnabled: Bool,
        zebraThreshold: Double,
        monochromeEnabled: Bool
    ) {
        self.fillMode = fillMode
        self.mirrorH = mirrorHorizontal
        self.mirrorV = mirrorVertical
        self.anamorphic = anamorphicRatio.rawValue
        self.zoom = Float(max(1.0, zoomScale))

        self.lutEnabled = lutEnabled
        self.lutIntensity = Float(lutIntensity)
        self.lutSplitScreen = lutSplitScreen

        self.peakingEnabled = focusPeakingEnabled
        self.peakingColor = peakingColor.simdColor
        self.peakingSensitivity = Float(peakingSensitivity)

        self.falseColorEnabled = falseColorEnabled
        self.zebrasEnabled = zebrasEnabled
        self.zebraThreshold = Float(zebraThreshold)
        self.monochromeEnabled = monochromeEnabled

        // Subir nueva textura 2D solo cuando cambia el CGImage
        if let image {
            let objID = ObjectIdentifier(image)
            if objID != lastCGImageID {
                lastCGImageID = objID
                imageSize = CGSize(width: image.width, height: image.height)
                if let loader = textureLoader {
                    let opts: [MTKTextureLoader.Option: Any] = [
                        .SRGB: false,
                        .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                        .textureStorageMode: MTLStorageMode.shared.rawValue
                    ]
                    videoTexture = try? loader.newTexture(cgImage: image, options: opts)
                }
            }
        } else {
            lastCGImageID = nil
            videoTexture = nil
        }

        // Subir nueva textura 3D solo cuando cambia el LUT seleccionado
        if let activeLUT, let device {
            if loadedLUTID != activeLUT.id {
                if let tex = CubeLUTParser.makeMetalTexture(from: activeLUT, device: device) {
                    lutTexture = tex
                    loadedLUTID = activeLUT.id
                    loadedLUTSize = Float(activeLUT.size)
                }
            }
        } else {
            lutTexture = nil
            loadedLUTID = nil
            loadedLUTSize = 2.0
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let commandQueue,
              let pipelineState,
              let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        if let videoTexture, imageSize.width > 0, imageSize.height > 0 {
            let drawableSize = view.drawableSize
            let viewAspect = Float(drawableSize.width / max(drawableSize.height, 1))
            let imgAspect = Float((imageSize.width * anamorphic) / max(imageSize.height, 1))

            var scaleX: Float = 1.0
            var scaleY: Float = 1.0

            if fillMode == .fill {
                if imgAspect > viewAspect {
                    scaleX = imgAspect / viewAspect
                } else {
                    scaleY = viewAspect / imgAspect
                }
            } else {
                if imgAspect > viewAspect {
                    scaleY = viewAspect / imgAspect
                } else {
                    scaleX = imgAspect / viewAspect
                }
            }

            let mirrorBits = Float((mirrorH ? 1 : 0) | (mirrorV ? 2 : 0))
            // Sensibilidad alta (0.9) -> umbral Sobel bajo (0.12); sensibilidad baja (0.1) -> umbral alto (0.75)
            let peakingThreshold = max(0.10, 0.82 - peakingSensitivity * 0.72)

            let effectiveLUTEnabled: Float = (lutEnabled && lutTexture != nil) ? 1.0 : 0.0
            let boundLUT = lutTexture ?? fallbackLUTTexture

            var uniforms = MonitorUniforms(
                geometry: SIMD4<Float>(scaleX, scaleY, zoom, mirrorBits),
                lutParams: SIMD4<Float>(effectiveLUTEnabled, lutIntensity, loadedLUTSize, lutSplitScreen ? 1.0 : 0.0),
                peakingParams: SIMD4<Float>(peakingEnabled ? 1.0 : 0.0, peakingThreshold, 1.0 / Float(videoTexture.width), 1.0 / Float(videoTexture.height)),
                peakingColor: peakingColor,
                exposureParams: SIMD4<Float>(falseColorEnabled ? 1.0 : 0.0, zebrasEnabled ? 1.0 : 0.0, zebraThreshold, monochromeEnabled ? 1.0 : 0.0),
                miscParams: SIMD4<Float>(Float(CFAbsoluteTimeGetCurrent() - startTime), 0, 0, 0)
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentTexture(videoTexture, index: 0)
            if let boundLUT {
                encoder.setFragmentTexture(boundLUT, index: 1)
            }
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MonitorUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
    }
}
