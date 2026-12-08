// Final scene composite: bloom, tonemap + grade, vignette, grain.
// Windows and the 2D UI are drawn AFTER this, so none of it touches client pixels.
import common;

[[vk::binding(0, 1)]] Texture2D hdr_tex;
[[vk::binding(1, 1)]] Texture2D bloom_tex;

float hash12(float2 p) {
    float3 p3 = frac(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

// The workspaces' screens are marked in the scene's alpha (Blend.Screen: alpha = 1 minus
// how much of the pixel is screen). Their pixels are already display colours, the
// desktop as the windows drew it: they pass through untouched, without bloom smear,
// tonemapping, grading, vignette or grain. Alpha out = the screen fraction, so FXAA can
// leave those pixels alone too.
[shader("fragment")]
float4 fs_main(float4 pos : SV_Position, [[vk::location(0)]] float2 v_uv : TEXCOORD0) : SV_Target {
    float2 uv = v_uv;
    float4 hdr4 = hdr_tex.Load(int3(int2(pos.xy), 0));
    float3 hdr = hdr4.rgb;
    float screen = saturate(1.0 - hdr4.a);
    float3 bloom = bloom_tex.Sample(samplers[0], uv).rgb / 6.0;
    float3 col = lerp(hdr, bloom, frame.post.y);

    col = tonemap(col);

    float2 c = (uv - 0.5) * float2(frame.params.y / frame.params.z, 1.0);
    col *= lerp(1.0, smoothstep(1.15, 0.25, length(c)), 0.5);                       // vignette
    col += (hash12(uv * frame.params.yz + frac(frame.params.x) * 91.0) - 0.5) * frame.post.w; // grain
    col = lerp(max(col, 0.0), hdr, screen);
    return float4(max(col, 0.0), screen);
}
