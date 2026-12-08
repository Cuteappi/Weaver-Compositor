// One triangle covering the screen; uv is (0,0) at the top-left.
struct V2F {
    float4 pos : SV_Position;
    [[vk::location(0)]] float2 uv : TEXCOORD0;
};

[shader("vertex")]
// SV_VulkanVertexID is the raw VertexIndex (SV_VertexID would subtract BaseVertex, which
// needs the draw-parameters feature).
V2F vs_main(uint id : SV_VulkanVertexID) {
    V2F o;
    float2 p = float2(float((id << 1) & 2), float(id & 2));
    o.uv = p;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}
