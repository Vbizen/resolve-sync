import AppKit
import Metal
import MetalKit
import simd

/// Matches `ViewportUniforms` in `WaveformShaders.metal`.
struct MetalViewportUniforms {
    var viewportSize: SIMD2<Float>
}

/// Matches `WaveformBarInstance` in `WaveformShaders.metal` (explicit 48-byte stride).
public struct MetalWaveformBarInstance {
    public var x: Float
    public var width: Float
    public var midY: Float
    public var halfHeight: Float
    public var minVal: Float
    public var maxVal: Float
    public var _pad0: Float
    public var _pad1: Float
    public var color: SIMD4<Float>

    public init(
        x: Float,
        width: Float,
        midY: Float,
        halfHeight: Float,
        minVal: Float,
        maxVal: Float,
        color: SIMD4<Float>
    ) {
        self.x = x
        self.width = width
        self.midY = midY
        self.halfHeight = halfHeight
        self.minVal = minVal
        self.maxVal = maxVal
        self._pad0 = 0
        self._pad1 = 0
        self.color = color
    }
}

/// Hardware-accelerated triple-buffered Metal renderer drawing subtle mipmapped waveforms inside
/// every color-coded Sync Group clip bar in a single instanced GPU draw call.
@MainActor
public final class MetalWaveformRenderer {
    private static let inFlightBufferCount = 3

    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let inFlightSemaphore = DispatchSemaphore(value: MetalWaveformRenderer.inFlightBufferCount)
    private var instanceBuffers: [MTLBuffer?]
    private var bufferCapacities: [Int]
    private var currentBufferIndex: Int = 0

    public init?(pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        assert(MemoryLayout<MetalWaveformBarInstance>.stride == 48)
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "waveform_bar_vertex"),
              let fragmentFn = library.makeFunction(name: "waveform_bar_fragment")
        else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = pixelFormat
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.instanceBuffers = Array(repeating: nil, count: Self.inFlightBufferCount)
        self.bufferCapacities = Array(repeating: 0, count: Self.inFlightBufferCount)
    }

    /// Collects visible mipmapped waveform bars across all clips inside `[visibleMinX, visibleMaxX]`
    /// into a caller-reused scratch array using precomputed `rowByTrack` (zero per-frame heap churn).
    public nonisolated static func buildVisibleBars(
        into bars: inout [MetalWaveformBarInstance],
        snapshot: FfiProjectSnapshot,
        rowByTrack: [UInt32: TimelineTrackRow],
        mipmaps: [UInt32: FfiWaveformMipmaps],
        pixelsPerSecond: Double,
        leftPadding: Double,
        visibleMinX: Double,
        visibleMaxX: Double,
        visibleMinY: Double = 0.0,
        visibleMaxY: Double = .greatestFiniteMagnitude
    ) {
        bars.removeAll(keepingCapacity: true)
        if bars.capacity < 4096 {
            bars.reserveCapacity(4096)
        }

        for clip in snapshot.clips {
            guard let row = rowByTrack[clip.trackId],
                  let mm = mipmaps[clip.id],
                  let level = TimelineLayout.selectMipmapLevel(in: mm, pixelsPerSecond: pixelsPerSecond)
            else { continue }

            let rowTop = Double(row.y)
            let rowBottom = rowTop + Double(row.height)
            if rowBottom < visibleMinY || rowTop > visibleMaxY {
                continue
            }

            let clipMinX = leftPadding + clip.timelineOffsetSeconds * pixelsPerSecond
            let clipMaxX = clipMinX + clip.activeDurationSeconds * pixelsPerSecond
            if clipMaxX < visibleMinX || clipMinX > visibleMaxX {
                continue
            }

            let bucketCount = min(level.mins.count, level.maxs.count)
            guard bucketCount > 0, mm.sampleRate > 0, level.samplesPerBucket > 0,
                  pixelsPerSecond.isFinite, pixelsPerSecond > 0.0001
            else { continue }

            let topStripeInset: Double = 3.0
            let bottomTitleInset: Double = row.height >= 48 ? 19.0 : 14.0
            let waveHeight = max(6.0, Double(row.height) - topStripeInset - bottomTitleInset - 2.0)
            let laneTop = rowTop + topStripeInset + 1.0 - visibleMinY
            let midY = Float(laneTop + waveHeight * 0.5)
            let halfH = Float(waveHeight * 0.45)

            let color = DesignTokens.Colors.clipWaveformSIMD(for: clip, kind: row.track.kind)
            let bucketSec = Double(level.samplesPerBucket) / Double(mm.sampleRate)
            guard bucketSec.isFinite, bucketSec > 0 else { continue }
            let startX = ceil(max(clipMinX + 1.0, visibleMinX))
            let endX = floor(min(clipMaxX - 1.0, visibleMaxX))
            guard startX.isFinite, endX.isFinite, endX >= startX else { continue }

            var x = startX
            while x <= endX {
                let localSec = clip.sourceInSeconds + (x - clipMinX) / pixelsPerSecond
                let rawIdx = localSec / bucketSec
                if rawIdx.isFinite, rawIdx >= 0, rawIdx < Double(bucketCount) {
                    let bIdx = Int(rawIdx)
                    let rawMin = level.mins[bIdx]
                    let rawMax = level.maxs[bIdx]
                    let lo = rawMin.isFinite ? max(-1.0, min(1.0, rawMin)) : 0.0
                    let hi = rawMax.isFinite ? max(-1.0, min(1.0, rawMax)) : 0.0
                    bars.append(
                        MetalWaveformBarInstance(
                            x: Float(x - visibleMinX + 0.5),
                            width: 1.0,
                            midY: midY,
                            halfHeight: halfH,
                            minVal: lo,
                            maxVal: hi,
                            color: color
                        )
                    )
                }
                x += 1.0
            }
        }
    }

    @MainActor
    public func render(
        into view: MTKView,
        bars: [MetalWaveformBarInstance],
        viewportSize: CGSize
    ) {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }

        inFlightSemaphore.wait()

        guard let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc)
        else {
            inFlightSemaphore.signal()
            return
        }

        let slot = currentBufferIndex
        currentBufferIndex = (currentBufferIndex + 1) % Self.inFlightBufferCount

        if !bars.isEmpty {
            ensureBufferCapacity(bars.count, slot: slot)
            if let buf = instanceBuffers[slot] {
                bars.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(buf.contents(), base, raw.count)
                    }
                }
                var uniforms = MetalViewportUniforms(
                    viewportSize: SIMD2<Float>(Float(viewportSize.width), Float(viewportSize.height))
                )
                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalViewportUniforms>.stride, index: 0)
                encoder.setVertexBuffer(buf, offset: 0, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: bars.count)
            }
        }

        encoder.endEncoding()
        Self.attachCompletionSignal(to: cmdBuf, semaphore: inFlightSemaphore)
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    /// Attaches the GPU completion semaphore signal from a `nonisolated` context so Swift 6
    /// does not infer `@MainActor` isolation on the Objective-C `MTLCommandBufferHandler` block
    /// (which Metal invokes on a background completion thread).
    private nonisolated static func attachCompletionSignal(
        to commandBuffer: MTLCommandBuffer,
        semaphore: DispatchSemaphore
    ) {
        commandBuffer.addCompletedHandler { _ in
            semaphore.signal()
        }
    }

    private func ensureBufferCapacity(_ needed: Int, slot: Int) {
        guard needed > bufferCapacities[slot] else { return }
        let nextCap = max(needed, max(2048, bufferCapacities[slot] * 2))
        let byteLen = nextCap * MemoryLayout<MetalWaveformBarInstance>.stride
        instanceBuffers[slot] = device.makeBuffer(length: byteLen, options: .storageModeShared)
        bufferCapacities[slot] = nextCap
    }
}
