// Bloom chain (Jimenez, "Next Generation Post Processing in Call of Duty: AW").
//   mode 0: 13-tap downsample   mode 1: first downsample with Karis average (no fireflies)
//   mode 2: 3x3 tent upsample, additively blended onto the next larger level
import common;

[[vk::binding(0, 1)]] Texture2D source;

float3 s(float2 uv) { return source.Sample(samplers[0], uv).rgb; }

[shader("fragment")]
float4 fs_main(float4 pos : SV_Position, [[vk::location(0)]] float2 uv : TEXCOORD0) : SV_Target {
    int mode = int(pc.params.x);
    float2 t = pc.params.yz; // source texel size
    if (mode == 2) {
        float3 sum = s(uv) * 4.0;
        sum += (s(uv + float2(-t.x, 0)) + s(uv + float2(t.x, 0)) + s(uv + float2(0, -t.y)) + s(uv + float2(0, t.y))) * 2.0;
        sum += s(uv + float2(-t.x, -t.y)) + s(uv + float2(t.x, -t.y)) + s(uv + float2(-t.x, t.y)) + s(uv + float2(t.x, t.y));
        return float4(sum / 16.0, 1.0);
    }
    float3 a = s(uv + t * float2(-2, -2)), b = s(uv + t * float2(0, -2)), c = s(uv + t * float2(2, -2));
    float3 d = s(uv + t * float2(-2, 0)),  e = s(uv),                     f = s(uv + t * float2(2, 0));
    float3 g = s(uv + t * float2(-2, 2)),  h = s(uv + t * float2(0, 2)),  i = s(uv + t * float2(2, 2));
    float3 j = s(uv + t * float2(-1, -1)), k = s(uv + t * float2(1, -1));
    float3 l = s(uv + t * float2(-1, 1)),  m = s(uv + t * float2(1, 1));
    float3 result;
    if (mode == 1) {
        float3 g0 = (j + k + l + m) * 0.25, g1 = (a + b + d + e) * 0.25, g2 = (b + c + e + f) * 0.25;
        float3 g3 = (d + e + g + h) * 0.25, g4 = (e + f + h + i) * 0.25;
        float w0 = 0.5 / (1.0 + luma(g0)), w1 = 0.125 / (1.0 + luma(g1)), w2 = 0.125 / (1.0 + luma(g2));
        float w3 = 0.125 / (1.0 + luma(g3)), w4 = 0.125 / (1.0 + luma(g4));
        result = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / (w0 + w1 + w2 + w3 + w4);
    } else {
        result = e * 0.125 + (a + c + g + i) * 0.03125 + (b + d + f + h) * 0.0625 + (j + k + l + m) * 0.125;
    }
    return float4(max(result, 0.0), 1.0);
}
