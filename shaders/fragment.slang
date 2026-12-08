// State shared by the scene/overlay fragment code: the bound texture and the current
// fragment's inputs (set by the entry point in mesh.slang, read by the materials).
import common;

[[vk::binding(0, 1)]] Texture2D tex;

static float3 v_world = float3(0);
static float3 v_normal = float3(0, 0, 1);
static float2 v_uv = float2(0);
static float3 v_local = float3(0);
static float  v_occl = 0.0;
static float4 frag_coord = float4(0); // window position, like GLSL's gl_FragCoord

int2 tex_size(Texture2D t) {
    uint w, h;
    t.GetDimensions(w, h);
    return int2(int(w), int(h));
}
