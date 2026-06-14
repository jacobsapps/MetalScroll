#include <metal_stdlib>
using namespace metal;

// Must match `GridUniforms` in MetalGridView.swift.
// One grid layer. During a pinch-to-zoom transition the grid is drawn twice
// (current and target layouts), each zoomed about the anchor, with the
// target layer's alpha crossfading in — the way the Photos app does it.
struct GridUniforms {
    float2 viewSize;  // view bounds, in points
    float2 anchor;    // screen point the zoom is centred on, in points
    float cell;       // cell side, in points (cells are square)
    float spacing;    // in points
    float offset;     // contentOffset.y, in points
    float scale;      // layer scale about the anchor
    float alpha;
    uint columns;
};

struct CellVertex {
    float4 position [[position]];
    half4 color;        // white placeholder, shown until the photo loads
    float2 uv;          // 0..1 within the cell
    uint slot [[flat]]; // which item this is
};

// Must match `AtlasUniforms` in PhotoAtlas.swift.
struct AtlasUniforms {
    uint loadedCount;
    uint slotCount;
    uint slotsPerRow;
    float slotUV; // thumbnail side ÷ atlas width, in texture coordinates
};

vertex CellVertex grid_vertex(uint vid [[vertex_id]],
                              uint iid [[instance_id]],
                              constant GridUniforms &grid [[buffer(0)]]) {
    // One quad as a 4-vertex triangle strip: (0,0) (1,0) (0,1) (1,1).
    float2 corner = float2(vid & 1, vid >> 1);

    // Cell rect in screen points, then zoomed about the anchor.
    float2 index = float2(iid % grid.columns, iid / grid.columns);
    float2 p = grid.spacing + index * (grid.cell + grid.spacing) + corner * grid.cell;
    p.y -= grid.offset;
    p = grid.anchor + (p - grid.anchor) * grid.scale;

    // Points -> clip space (UIKit is y-down, Metal NDC is y-up).
    CellVertex out;
    out.position = float4(2 * p.x / grid.viewSize.x - 1,
                          1 - 2 * p.y / grid.viewSize.y,
                          0, 1);
    out.uv = corner;
    out.slot = iid;
    out.color = half4(1, 1, 1, half(grid.alpha));
    return out;
}

fragment half4 grid_fragment(CellVertex in [[stage_in]],
                             texture2d<half> atlas [[texture(0)]],
                             constant AtlasUniforms &a [[buffer(0)]]) {
    uint slot = in.slot % a.slotCount;          // repeat a small library
    if (slot >= a.loadedCount) return in.color; // placeholder until it loads

    constexpr sampler linear(filter::linear);
    float2 origin = float2(slot % a.slotsPerRow, slot / a.slotsPerRow) * a.slotUV;
    half4 photo = atlas.sample(linear, origin + in.uv * a.slotUV);
    return half4(photo.rgb, in.color.a); // the alpha carries the zoom crossfade
}
