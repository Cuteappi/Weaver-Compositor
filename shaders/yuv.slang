// YUV video buffers (NV12, P010, YUV420...) to RGB. The sampler carries a Y'CbCr
// conversion (render_dmabuf.odin), so a sample already returns non-linear R'G'B'; this
// pass linearizes it into an sRGB image the window shaders sample like any other.

[[vk::binding(0, 0)]] Sampler2D video;

[shader("fragment")]
float4 fs_main([[vk::location(0)]] float2 uv : TEXCOORD0) : SV_Target {
    float3 v = saturate(video.Sample(uv).rgb);
    float3 lin = select(v <= 0.04045, v / 12.92, pow((v + 0.055) / 1.055, 2.4));
    return float4(lin, 1.0);
}
