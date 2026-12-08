// Shared by every shader. Must match Frame_Uniforms / Push_Constants in render_draw.odin.
// Matrices are column-major in memory (Odin's layout); build_wc.odin compiles with
// -matrix-layout-column-major so mul(M, v) is the usual "M times v".

struct Frame {
    float4x4 view_proj;
    float4 camera_pos;
    float4 params;       // x = time, y = output width, z = output height
    float4 post;         // x = exposure, y = bloom strength, w = grain
    float4 lights_a[24]; // xyz = segment start, w = range
    float4 lights_b[24]; // xyz = segment end
    float4 lights_c[24]; // rgb = colour * intensity
    float4 world;        // x = light count, y = fog density, w = lightning flash
    float4 booth;        // x = rain amount, y = music level
};

struct Push {
    float4x4 model;
    float4 color;
    float4 uv_rect;
    float4 params;       // x effect, y sampler, z intensity, w opacity
    float4 extra;        // x highlight, yzw effect specific
};

[[vk::binding(0, 0)]] ConstantBuffer<Frame> frame;
[[vk::binding(1, 0)]] SamplerState samplers[3]; // 0 linear, 1 nearest, 2 linear repeating (noise)
[[vk::binding(2, 0)]] Texture3D<float> noise_tex; // the value-noise lattice, 128³ (render_draw.odin noise_texture_create)
[[vk::push_constant]] ConstantBuffer<Push> pc;

// 3D scene materials (rendered into the HDR target)
static const int EFFECT_LIT          = 0;
static const int EFFECT_SCREEN       = 1;  // client surface (overlay pass)
static const int EFFECT_CRT          = 2;
static const int EFFECT_UNLIT        = 4;
static const int EFFECT_BOOTH_SKY    = 5;
static const int EFFECT_GLOW         = 10;
static const int EFFECT_METAL        = 11;
static const int EFFECT_DEVICE       = 12;
static const int EFFECT_NEON         = 13;
static const int EFFECT_WINDOW_FRAME = 15; // border, glow and shadow around a window
static const int EFFECT_MONITOR      = 16;
static const int EFFECT_SCREEN_TEXT  = 17;
static const int EFFECT_FLOOR        = 18;
static const int EFFECT_FACADE       = 19;
// 2D UI (overlay pass, the model maps the quad straight to clip space)
static const int EFFECT_TUBE         = 20; // a workspace's screen mesh, showing its screen texture
static const int EFFECT_UI_RECT      = 21;
static const int EFFECT_UI_GLASS     = 22;
static const int EFFECT_UI_TEXT      = 23;
static const int EFFECT_UI_IMAGE     = 24;
static const int EFFECT_WALLPAPER    = 25; // a CRT's idle picture, painted into its screen texture
static const int EFFECT_CLIP_FLAG    = 64; // added to a window effect: the model maps to clip space
static const int EFFECT_2D_FIRST     = 21;

static const float PI = 3.14159265;

// GLSL-style modulo (result has the sign of y; HLSL's fmod truncates instead).
float  gmod(float x, float y)   { return x - y * floor(x / y); }
float2 gmod(float2 x, float y)  { return x - y * floor(x / y); }
float3 gmod(float3 x, float y)  { return x - y * floor(x / y); }

// Column i of a matrix (GLSL's m[i]).
float4 column(float4x4 m, int i) { return float4(m[0][i], m[1][i], m[2][i], m[3][i]); }

float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// Filmic tonemap (Narkowicz ACES fit) and the house grade. Used by the post pass and by
// the glass UI, which samples the blurred HDR scene behind it.
float3 tonemap(float3 hdr) {
    float3 x = hdr * frame.post.x;
    x = saturate((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14));
    float l = luma(x);
    x = lerp(x, x * float3(0.90, 1.00, 1.10), (1.0 - l) * 0.35); // teal shadows
    x = lerp(x, x * float3(1.06, 1.00, 0.92), l * 0.30);         // warm highlights
    return x;
}

// Signed distance to a rounded box centred at the origin.
float sd_round_box(float2 p, float2 half_size, float r) {
    float2 q = abs(p) - half_size + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}
