import MetalKit

/// Draws the entire grid in a single instanced draw call.
///
/// There are no vertex buffers: the vertex shader derives each square's
/// position from its `instance_id` and the few numbers in `GridUniforms`.
/// The view is paused and draws only when `scrollOffset` changes or it is
/// resized — 0 Hz when idle, full display rate while scrolling.
/// An in-flight pinch-to-zoom transition from the current layout to a target
/// one. Rendered the way the Photos app does it: both layouts zoom together
/// about the pinch anchor while the target layer crossfades in on top —
/// items never fly to their new grid positions.
struct GridTransition {
    var target: GridLayout
    var targetOffset: CGFloat // what contentOffset.y becomes once committed
    var progress: CGFloat     // 0 = current layout, 1 = target layout
    var fade: CGFloat         // incoming layer's opacity — animated on its own
                              // clock, not by the fingers (see ZoomInteraction)
    var anchor: CGPoint       // screen point the pinch is centred on
}

final class MetalGridView: MTKView {
    var layout = GridLayout()

    var scrollOffset: CGFloat = 0 {
        didSet {
            // Users pan while they pinch. To keep the lattices locked the
            // target layer must pan along: it is drawn at 1/ratio of the
            // current layer's scale, so it needs `ratio` times the content
            // distance to travel the same distance on screen.
            if var transition {
                let ratio = transition.target.pitch(forWidth: bounds.width)
                          / layout.pitch(forWidth: bounds.width)
                transition.targetOffset += (scrollOffset - oldValue) * ratio
                self.transition = transition
            } else {
                setNeedsDisplay()
            }
        }
    }

    var transition: GridTransition? {
        didSet { setNeedsDisplay() }
    }

    /// Where the cells' thumbnails come from. Each cell falls back to white
    /// until its thumbnail lands in the atlas — the atlas
    /// reports each landing and the grid repaints. All photo loading lives
    /// in PhotoAtlas.swift.
    var atlas: PhotoAtlas? {
        didSet {
            atlas?.onLoad = { [weak self] in self?.setNeedsDisplay() }
            setNeedsDisplay()
        }
    }

    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    init() {
        let device = MTLCreateSystemDefaultDevice()!
        commandQueue = device.makeCommandQueue()!
        pipeline = Self.makePipeline(device: device)
        super.init(frame: .zero, device: device)

        isPaused = true
        enableSetNeedsDisplay = true
        clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)

        // Present inside the Core Animation transaction (see draw()). Left
        // asynchronous, CA holds presented drawables across transaction
        // boundaries: during a fast fling the 3-drawable pool drains and
        // every other commit then blocks a full frame slot inside
        // `nextDrawable` — bursts of one-slot hitches in the trace.
        (layer as! CAMetalLayer).presentsWithTransaction = true
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard
            let atlas,
            let drawable = currentDrawable,
            let descriptor = currentRenderPassDescriptor,
            let commandBuffer = commandQueue.makeCommandBuffer(),
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(atlas.texture, index: 0)
        var atlasUniforms = atlas.uniforms
        encoder.setFragmentBytes(&atlasUniforms, length: MemoryLayout<PhotoAtlas.AtlasUniforms>.stride, index: 0)

        if let transition {
            // Both layers zoom about the anchor: the current layout scales
            // from 1 up to `ratio` while the target scales from 1/ratio up
            // to exactly 1. The ratio of *pitches* (cell + gap) keeps the
            // two grids' lines locked together.
            //
            // Only the layer whose scale is ≥ 1 can cover the whole screen
            // — current when zooming in, target when zooming out — so that
            // layer goes underneath at full alpha and the other crossfades
            // on top. Drawn the other way round, the shrinking layer's
            // edges slide into view mid-gesture.
            let ratio = transition.target.pitch(forWidth: bounds.width)
                      / layout.pitch(forWidth: bounds.width)
            let scale = 1 + (ratio - 1) * transition.progress
            if ratio > 1 { // zooming in: the current layer is the growing one
                encode(layout, with: encoder, offset: scrollOffset,
                       anchor: transition.anchor, scale: scale, alpha: 1)
                encode(transition.target, with: encoder, offset: transition.targetOffset,
                       anchor: transition.anchor, scale: scale / ratio, alpha: transition.fade)
            } else {       // zooming out: the target layer is the growing one
                encode(transition.target, with: encoder, offset: transition.targetOffset,
                       anchor: transition.anchor, scale: scale / ratio, alpha: 1)
                encode(layout, with: encoder, offset: scrollOffset,
                       anchor: transition.anchor, scale: scale, alpha: 1 - transition.fade)
            }
        } else {
            encode(layout, with: encoder, offset: scrollOffset, anchor: .zero, scale: 1, alpha: 1)
        }

        encoder.endEncoding()
        // The transaction-synchronized present (Apple's pattern for Metal
        // content that must move in lockstep with UIKit): commit, wait for
        // the GPU to *schedule* the work — sub-millisecond, not completion —
        // then present within the transaction UIKit is already committing.
        commandBuffer.commit()
        commandBuffer.waitUntilScheduled()
        drawable.present()
    }

    private func encode(_ layout: GridLayout, with encoder: MTLRenderCommandEncoder,
                        offset: CGFloat, anchor: CGPoint, scale: CGFloat, alpha: CGFloat) {
        let width = bounds.width
        var uniforms = GridUniforms(
            viewSize: SIMD2(Float(width), Float(bounds.height)),
            anchor: SIMD2(Float(anchor.x), Float(anchor.y)),
            cell: Float(layout.cellSide(forWidth: width)),
            spacing: Float(layout.spacing),
            offset: Float(offset),
            scale: Float(scale),
            alpha: Float(alpha),
            columns: UInt32(layout.columns)
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<GridUniforms>.stride, index: 0)
        encoder.drawPrimitives(
            type: .triangleStrip,
            vertexStart: 0,
            vertexCount: 4,
            instanceCount: layout.itemCount
        )
    }

    private static func makePipeline(device: MTLDevice) -> MTLRenderPipelineState {
        let library = device.makeDefaultLibrary()!
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "grid_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "grid_fragment")
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = .bgra8Unorm
        attachment.isBlendingEnabled = true // for the zoom crossfade
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        return try! device.makeRenderPipelineState(descriptor: descriptor)
    }
}

/// Must match `GridUniforms` in Shaders.metal.
private struct GridUniforms {
    var viewSize: SIMD2<Float>  // view bounds, in points
    var anchor: SIMD2<Float>    // screen point the zoom is centred on
    var cell: Float             // cell side, in points (cells are square)
    var spacing: Float
    var offset: Float           // contentOffset.y, in points
    var scale: Float            // layer scale about the anchor
    var alpha: Float
    var columns: UInt32
}
