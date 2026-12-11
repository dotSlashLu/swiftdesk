import AppKit
import Metal
import QuartzCore

/// Hardware-accelerated Metal renderer for remote desktop frames.
///
/// Renders straight into a `CAMetalLayer` without touching SwiftUI layout/diffing
/// or creating per-frame `CGImage` copies. When frames arrive through `ShmVideoRing`,
/// Apple Silicon's unified memory lets Metal bind the shared-memory slot directly
/// as a linear texture with zero CPU copies and zero GPU uploads.
final class MetalVideoRenderer {
    let metalLayer: CAMetalLayer

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private var linearAlignment: Int

    /// Reused texture for non-SHM fallback frames (`kind == 1` or unit tests).
    private var stagingTexture: MTLTexture?
    private var stagingWidth = 0
    private var stagingHeight = 0

    /// Cached frame metadata so resizes can immediately redraw without waiting for the peer.
    private var lastFrame: VideoFrame?

    private struct AspectUniforms {
        var scaleX: Float
        var scaleY: Float
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct AspectUniforms {
        float scaleX;
        float scaleY;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut videoVertex(uint vid [[vertex_id]],
                                 constant AspectUniforms &u [[buffer(0)]]) {
        const float2 corners[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(corners[vid].x * u.scaleX, corners[vid].y * u.scaleY, 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    fragment float4 videoFragment(VertexOut in [[stage_in]],
                                  texture2d<float> tex [[texture(0)]],
                                  sampler smp [[sampler(0)]]) {
        float4 c = tex.sample(smp, in.uv);
        return float4(c.rgb, 1.0);
    }
    """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue()
        else { return nil }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            return nil
        }
        guard let vertexFn = library.makeFunction(name: "videoVertex"),
              let fragmentFn = library.makeFunction(name: "videoFragment")
        else { return nil }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            return nil
        }

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .notMipmapped
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else { return nil }

        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.presentsWithTransaction = false
        layer.maximumDrawableCount = 3
        layer.displaySyncEnabled = true
        layer.backgroundColor = NSColor.black.cgColor
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            layer.colorspace = srgb
        }
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipeline
        self.samplerState = sampler
        self.metalLayer = layer
        self.linearAlignment = max(16, device.minimumLinearTextureAlignment(for: .bgra8Unorm))
    }

    func updateDrawableSize(bounds: CGRect, backingScale: CGFloat) {
        let scale = max(1.0, backingScale)
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        metalLayer.contentsScale = scale
        let target = CGSize(width: width, height: height)
        if metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
            if let lastFrame {
                render(lastFrame)
            }
        }
    }

    func clear() {
        lastFrame = nil
        let size = metalLayer.drawableSize
        guard size.width >= 1, size.height >= 1,
              let drawable = metalLayer.nextDrawable(),
              let cmd = commandQueue.makeCommandBuffer()
        else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
    }

    func render(_ frame: VideoFrame) {
        lastFrame = frame
        let drawableSize = metalLayer.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1,
              frame.width > 0, frame.height > 0
        else { return }

        guard let texture = makeTexture(for: frame),
              let drawable = metalLayer.nextDrawable(),
              let cmd = commandQueue.makeCommandBuffer()
        else { return }

        let viewAspect = Float(drawableSize.width / drawableSize.height)
        let frameAspect = Float(frame.width) / Float(frame.height)
        var uniforms: AspectUniforms
        if frameAspect > viewAspect {
            uniforms = AspectUniforms(scaleX: 1.0, scaleY: viewAspect / frameAspect)
        } else {
            uniforms = AspectUniforms(scaleX: frameAspect / viewAspect, scaleY: 1.0)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<AspectUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        // Keep the SHM ring alive until the GPU finishes reading the linear texture.
        let retainedRing = frame.shm?.ring
        cmd.addCompletedHandler { _ in
            _ = retainedRing
        }
        cmd.present(drawable)
        cmd.commit()
    }

    private func makeTexture(for frame: VideoFrame) -> MTLTexture? {
        let byteCount = frame.stride * frame.height

        // Fast path: zero-copy linear texture directly backed by the SHM MTLBuffer!
        if let shm = frame.shm,
           let offset = shm.ring.slotOffset(for: shm.slot),
           byteCount <= shm.ring.slotSize,
           frame.stride % linearAlignment == 0,
           offset % linearAlignment == 0,
           let buffer = shm.ring.metalBuffer(for: device)
        {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: frame.width,
                height: frame.height,
                mipmapped: false
            )
            desc.storageMode = .shared
            desc.usage = .shaderRead
            if let zeroCopyTex = buffer.makeTexture(
                descriptor: desc,
                offset: offset,
                bytesPerRow: frame.stride
            ) {
                return zeroCopyTex
            }
        }

        // Fallback path: reuse a single GPU staging texture and replace its contents.
        let tex: MTLTexture
        if let existing = stagingTexture, stagingWidth == frame.width, stagingHeight == frame.height {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: frame.width,
                height: frame.height,
                mipmapped: false
            )
            desc.storageMode = .shared
            desc.usage = .shaderRead
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            stagingTexture = created
            stagingWidth = frame.width
            stagingHeight = frame.height
            tex = created
        }

        let region = MTLRegionMake2D(0, 0, frame.width, frame.height)
        if let shm = frame.shm,
           let ptr = shm.ring.slotPointer(for: shm.slot, byteCount: byteCount)
        {
            tex.replace(region: region, mipmapLevel: 0, withBytes: ptr, bytesPerRow: frame.stride)
            return tex
        }

        guard frame.data.count >= byteCount else { return nil }
        frame.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: frame.stride)
        }
        return tex
    }
}
