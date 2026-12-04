// Media.metal — slide layer: NV12 (video, BT.709/601/2020 video range) or RGBA (images) from 2D-array
// textures, fit / fill into the render rect.

struct SlideUniforms {
    float4 map;       // clip UV = uv * map.xy + map.zw   (fit: outside 0..1 → letterbox)
    float4 info;      // x mode (0 = NV12, 1 = RGBA), y slice, z matrix (0 = 709, 1 = 601, 2 = 2020), w unused
    float4 texScale;  // xy clip size / texture size (luma), zw luma texture size in px
};

fragment float4 vis_slide_fragment(VisVertexOut in [[stage_in]],
                                   texture2d_array<float> a [[texture(1)]],
                                   texture2d_array<float> b [[texture(2)]],
                                   constant SlideUniforms& u [[buffer(2)]]) {
    float2 cuv = in.uv * u.map.xy + u.map.zw;
    if (any(cuv < 0.0) || any(cuv > 1.0)) return float4(0.0, 0.0, 0.0, 1.0);   // letterbox bars
    uint slice = uint(u.info.y);
    float2 luv = vis_rect_uv(cuv, u.texScale);
    if (u.info.x > 0.5) {
        float4 c = a.sample(vis_linear_clamp, luv, slice);
        return float4(c.rgb, 1.0);                       // premultiplied over black
    }
    float2 cuvC = vis_rect_uv(cuv, float4(u.texScale.xy, u.texScale.zw * 0.5));
    float y = (a.sample(vis_linear_clamp, luv, slice).r - 16.0 / 255.0) * (255.0 / 219.0);
    float2 c = (b.sample(vis_linear_clamp, cuvC, slice).rg - 128.0 / 255.0) * (255.0 / 224.0);
    float3 rgb;
    if (u.info.z < 0.5)      rgb = float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x);
    else if (u.info.z < 1.5) rgb = float3(y + 1.402 * c.y, y - 0.344136 * c.x - 0.714136 * c.y, y + 1.772 * c.x);
    else                     rgb = float3(y + 1.4746 * c.y, y - 0.16455 * c.x - 0.57135 * c.y, y + 1.8814 * c.x);
    return float4(saturate(rgb), 1.0);
}
