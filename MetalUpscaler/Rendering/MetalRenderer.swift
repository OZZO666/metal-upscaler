import CoreVideo
import Metal
import QuartzCore
import simd

/// Encodes one video frame into a `CAMetalLayer` drawable, aspect-fit on black.
/// Textures come from `CVMetalTextureCache`, so there is no pixel copy.
@MainActor
final class MetalRenderer {
    private struct ColorParams {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
        var scale: SIMD3<Float>
    }

    /// Keeps CVMetalTextures alive until the GPU is done with them.
    private final class TextureHold: @unchecked Sendable {
        let textures: [CVMetalTexture]
        init(_ textures: [CVMetalTexture]) { self.textures = textures }
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let yuvPipeline: MTLRenderPipelineState
    private let rgbPipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: ShaderSource.video, options: nil)
        else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }

        func pipeline(_ fragment: String) -> MTLRenderPipelineState? {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "videoVertex")
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try? device.makeRenderPipelineState(descriptor: desc)
        }
        guard let yuv = pipeline("videoFragmentYUV"), let rgb = pipeline("videoFragmentRGB") else { return nil }

        self.device = device
        self.queue = queue
        self.yuvPipeline = yuv
        self.rgbPipeline = rgb
        self.textureCache = cache
    }

    /// Renders `frame` (or black when nil). `onPresented` receives the
    /// drawable's on-glass time in `CACurrentMediaTime` base.
    func render(_ frame: VideoFrame?, to layer: CAMetalLayer,
                onPresented: (@Sendable (CFTimeInterval) -> Void)? = nil) {
        guard layer.drawableSize.width > 0, layer.drawableSize.height > 0,
              let drawable = layer.nextDrawable(),
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        var holds: [CVMetalTexture] = []
        if let frame {
            let pb = frame.pixelBuffer
            var rect = Self.aspectFitRect(frameWidth: frame.width, frameHeight: frame.height,
                                          drawable: layer.drawableSize)
            encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)

            if CVPixelBufferGetPlaneCount(pb) >= 2,
               let y = makeTexture(pb, plane: 0, format: .r8Unorm),
               let c = makeTexture(pb, plane: 1, format: .rg8Unorm) {
                holds = [y.cv, c.cv]
                var params = Self.colorParams(for: pb)
                encoder.setRenderPipelineState(yuvPipeline)
                encoder.setFragmentTexture(y.mtl, index: 0)
                encoder.setFragmentTexture(c.mtl, index: 1)
                encoder.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            } else if CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
                      let t = makeTexture(pb, plane: 0, format: .bgra8Unorm) {
                holds = [t.cv]
                encoder.setRenderPipelineState(rgbPipeline)
                encoder.setFragmentTexture(t.mtl, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
        encoder.endEncoding()

        if let onPresented {
            drawable.addPresentedHandler { d in
                if d.presentedTime > 0 { onPresented(d.presentedTime) }
            }
        }
        let hold = TextureHold(holds)
        commandBuffer.addCompletedHandler { _ in _ = hold }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    // MARK: - Helpers

    private func makeTexture(_ pb: CVPixelBuffer, plane: Int,
                             format: MTLPixelFormat) -> (cv: CVMetalTexture, mtl: MTLTexture)? {
        let planar = CVPixelBufferIsPlanar(pb)
        let width = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pb, nil, format, width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (cvTexture, texture)
    }

    private static func aspectFitRect(frameWidth: Int, frameHeight: Int, drawable: CGSize) -> SIMD4<Float> {
        guard frameWidth > 0, frameHeight > 0 else { return SIMD4(-1, -1, 1, 1) }
        let videoAspect = Double(frameWidth) / Double(frameHeight)
        let viewAspect = drawable.width / drawable.height
        var sx = 1.0, sy = 1.0
        if videoAspect > viewAspect { sy = viewAspect / videoAspect } else { sx = videoAspect / viewAspect }
        return SIMD4(Float(-sx), Float(-sy), Float(sx), Float(sy))
    }

    private static func colorParams(for pb: CVPixelBuffer) -> ColorParams {
        let matrixAttachment = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let is601 = matrixAttachment == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let matrix: simd_float3x3 = is601
            ? simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.344136, 1.772), SIMD3(1.402, -0.714136, 0)))
            : simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.1873, 1.8556), SIMD3(1.5748, -0.4681, 0)))

        let fullRange = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        if fullRange {
            return ColorParams(matrix: matrix, offset: SIMD3(0, 0.5, 0.5), scale: SIMD3(1, 1, 1))
        }
        return ColorParams(matrix: matrix,
                           offset: SIMD3(16.0 / 255, 128.0 / 255, 128.0 / 255),
                           scale: SIMD3(255.0 / 219, 255.0 / 224, 255.0 / 224))
    }
}
