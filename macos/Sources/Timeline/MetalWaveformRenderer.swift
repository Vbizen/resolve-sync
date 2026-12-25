import AppKit
import Metal
import MetalKit
import simd

/// Matches `ViewportUniforms` in `WaveformShaders.metal`.
struct MetalViewportUniforms {
    var viewportSize: SIMD2<Float>
}

/// Matches `WaveformBarInstance` in `WaveformShaders.metal`.
public struct MetalWaveformBarInstance {
    public var x: Float
    public var width: Float
    public var midY: Float
    public var halfHeight: Float
    public var minVal: Float
    public var maxVal: Float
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
        self.color = color
    }
}

/// Hardware-accelerated Metal renderer drawing thousands of mipmapped waveform bars
/// in a single instanced draw call for 120 fps scrubbing on 500+ clip wedding timelines.
public final class MetalWaveformRenderer {
    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var instanceBuffer: MTLBuffer?
    private var instanceCapacity: Int = 0

    public init?(pixelFormat: MTLPixelFormat = .bgra8Unorm) {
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
    }

    /// Collect visible mipmapped waveform bars across all clips inside `[visibleMinX, visibleMaxX]`.
    public static func buildVisibleBars(
        snapshot: FfiProjectSnapshot,
        mipmaps: [UInt32: FfiWaveformMipmaps],
        pixelsPerSecond: Double,
        leftPadding: Double,
        rulerHeight: Double,
        trackHeight: Double,
        trackSpacing: Double,
        visibleMinX: Double,
        visibleMaxX: Double,
        visibleMinY: Double = 0.0
    ) -> [MetalWaveformBarInstance] {
        let trackRow: [UInt32: Int] = Dictionary(
            uniqueKeysWithValues: snapshot.tracks.enumerated().map { ($1.id, $0) }
        )
        var bars: [MetalWaveformBarInstance] = []
        bars.reserveCapacity(4096)

        for clip in snapshot.clips {
            guard let row = trackRow[clip.trackId],
                  let mm = mipmaps[clip.id],
                  !mm.levels.isEmpty
            else { continue }

            let clipMinX = leftPadding + clip.timelineOffsetSeconds * pixelsPerSecond
            let clipMaxX = clipMinX + clip.media.durationSeconds * pixelsPerSecond
            if clipMaxX < visibleMinX || clipMinX > visibleMaxX {
                continue
            }

            let samplesPerPixel = Double(mm.sampleRate) / max(pixelsPerSecond, 0.05)
            let level = mm.levels.last(where: { Double($0.samplesPerBucket) <= samplesPerPixel })
                ?? mm.levels[0]
            let bucketCount = min(level.mins.count, level.maxs.count)
            guard bucketCount > 0 else { continue }

            let laneTop = rulerHeight + 6.0 + Double(row) * (trackHeight + trackSpacing) + 20.0 - visibleMinY
            let waveHeight = max(8.0, trackHeight - 26.0)
            let midY = Float(laneTop + waveHeight * 0.5)
            let halfH = Float(waveHeight * 0.48)
            let color = barColor(for: clip)

            let bucketSec = Double(level.samplesPerBucket) / Double(mm.sampleRate)
            let startX = floor(max(clipMinX, visibleMinX))
            let endX = ceil(min(clipMaxX, visibleMaxX))

            var x = startX
            while x <= endX {
                let localSec = (x - clipMinX) / pixelsPerSecond
                let bIdx = Int(localSec / bucketSec)
                if bIdx >= 0 && bIdx < bucketCount {
                    bars.append(
                        MetalWaveformBarInstance(
                            x: Float(x - visibleMinX + 0.5),
                            width: 1.0,
                            midY: midY,
                            halfHeight: halfH,
                            minVal: level.mins[bIdx],
                            maxVal: level.maxs[bIdx],
                            color: color
                        )
                    )
                }
                x += 1.0
            }
        }
        return bars
    }

    @MainActor
    public func render(
        into view: MTKView,
        bars: [MetalWaveformBarInstance],
        viewportSize: CGSize
    ) {
        guard let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc)
        else {
            return
        }

        if !bars.isEmpty {
            ensureBufferCapacity(bars.count)
            if let buf = instanceBuffer {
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
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func ensureBufferCapacity(_ needed: Int) {
        guard needed > instanceCapacity else { return }
        let nextCap = max(needed, max(2048, instanceCapacity * 2))
        let byteLen = nextCap * MemoryLayout<MetalWaveformBarInstance>.stride
        instanceBuffer = device.makeBuffer(length: byteLen, options: .storageModeShared)
        instanceCapacity = nextCap
    }

    private static func barColor(for clip: FfiClip) -> SIMD4<Float> {
        if clip.locked { return SIMD4<Float>(0.68, 0.38, 0.96, 0.85) }
        if clip.driftWarning != nil { return SIMD4<Float>(0.98, 0.62, 0.16, 0.88) }
        switch clip.status {
        case .synced(let confidence, _):
            switch confidence {
            case .high: return SIMD4<Float>(0.22, 0.82, 0.45, 0.82)
            case .medium: return SIMD4<Float>(0.25, 0.60, 0.96, 0.82)
            case .low: return SIMD4<Float>(0.96, 0.84, 0.24, 0.82)
            }
        case .locked: return SIMD4<Float>(0.68, 0.38, 0.96, 0.85)
        case .unmatched: return SIMD4<Float>(0.94, 0.28, 0.28, 0.85)
        case .pending: return SIMD4<Float>(0.55, 0.55, 0.58, 0.70)
        }
    }
}
