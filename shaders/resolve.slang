// MSAA resolve that respects tonemapping. The hardware resolve averages HDR samples, so
// along an edge between a bright neon tube (value 20) and a dark wall (0.02) the average
// is still ~10, which tonemaps to full white: the edge looks as jagged as without MSAA.
// Weighting each sample by 1 / (1 + its brightness) averages roughly in tonemapped space
// instead (Karis 2014), so edges get real intermediate shades.
import common;

[[vk::binding(0, 1)]] Texture2DMS<float4> msaa_tex;

[shader("fragment")]
float4 fs_main(float4 pos : SV_Position, [[vk::location(0)]] float2 v_uv : TEXCOORD0) : SV_Target {
    uint w, h, n;
    msaa_tex.GetDimensions(w, h, n);
    int2 p = int2(pos.xy);
    float4 sum = float4(0);
    float wsum = 0.0;
    for (uint i = 0; i < n; i++) {
        float4 c = msaa_tex.Load(p, int(i));
        float k = 1.0 / (1.0 + luma(c.rgb) * frame.post.x); // frame.post.x: exposure
        sum += c * k;
        wsum += k;
    }
    return sum / max(wsum, 1e-6);
}
