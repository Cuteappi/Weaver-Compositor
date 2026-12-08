// FXAA (fast approximate anti-aliasing, after Timothy Lottes' FXAA 3.11 "quality"),
// run on the tonemapped scene before windows and the UI are drawn, so client pixels are
// never touched. MSAA smooths geometry edges; this catches what MSAA cannot: aliasing
// made inside shaders (thin rain streaks, specular sparkle, procedural lines).
//
// Per pixel: find the local contrast; if it is high, decide whether the edge runs
// horizontally or vertically, walk along it in both directions until it ends, and blend
// with the neighbour across the edge by how far this pixel is from the edge's middle.
import common;

[[vk::binding(0, 1)]] Texture2D scene_tex;

static const float EDGE_THRESHOLD     = 0.125;  // contrast needed to count as an edge
static const float EDGE_THRESHOLD_MIN = 0.0312; // ignore contrast in near black
static const float SUBPIXEL           = 0.75;   // how much single-pixel detail is softened
static const int   STEPS              = 12;
static const float STEP_SIZE[12] = { 1.0, 1.0, 1.0, 1.0, 1.0, 1.5, 2.0, 2.0, 2.0, 2.0, 4.0, 8.0 };

// Perceptual brightness: the scene image is sRGB, so samples come back linear.
float L(float2 uv) {
    return sqrt(dot(scene_tex.SampleLevel(samplers[0], uv, 0).rgb, float3(0.299, 0.587, 0.114)));
}

[shader("fragment")]
float4 fs_main(float4 pos : SV_Position, [[vk::location(0)]] float2 v_uv : TEXCOORD0) : SV_Target {
    float2 rcp = 1.0 / frame.params.yz; // one pixel in uv
    float2 uv = (floor(pos.xy) + 0.5) * rcp;
    float4 center = scene_tex.SampleLevel(samplers[0], uv, 0);
    if (center.a > 0.5) return float4(center.rgb, 1.0); // a screen: its pixels stay as they are
    float m = sqrt(dot(center.rgb, float3(0.299, 0.587, 0.114)));
    float n = L(uv + float2(0, -rcp.y)), s = L(uv + float2(0, rcp.y));
    float e = L(uv + float2(rcp.x, 0)), w = L(uv + float2(-rcp.x, 0));
    float lo = min(m, min(min(n, s), min(e, w)));
    float hi = max(m, max(max(n, s), max(e, w)));
    float range = hi - lo;
    if (range < max(EDGE_THRESHOLD_MIN, hi * EDGE_THRESHOLD)) return float4(center.rgb, 1.0);

    float nw = L(uv + float2(-rcp.x, -rcp.y)), ne = L(uv + float2(rcp.x, -rcp.y));
    float sw = L(uv + float2(-rcp.x, rcp.y)), se = L(uv + float2(rcp.x, rcp.y));

    // Which way does the edge run? (second derivatives across rows vs columns)
    float horizontal = abs(nw + sw - 2.0 * w) + 2.0 * abs(n + s - 2.0 * m) + abs(ne + se - 2.0 * e);
    float vertical   = abs(nw + ne - 2.0 * n) + 2.0 * abs(w + e - 2.0 * m) + abs(sw + se - 2.0 * s);
    bool horz = horizontal >= vertical;

    // The neighbour across the edge with the stronger change.
    float l1 = horz ? n : w;
    float l2 = horz ? s : e;
    float g1 = l1 - m, g2 = l2 - m;
    bool steep1 = abs(g1) >= abs(g2);
    float grad = 0.25 * max(abs(g1), abs(g2));
    float step_len = horz ? rcp.y : rcp.x;
    float local_avg;
    if (steep1) { step_len = -step_len; local_avg = 0.5 * (l1 + m); }
    else        { local_avg = 0.5 * (l2 + m); }

    // Walk along the edge (half a pixel towards the neighbour) until its contrast fades.
    float2 cur = uv;
    if (horz) cur.y += step_len * 0.5; else cur.x += step_len * 0.5;
    float2 dir = horz ? float2(rcp.x, 0) : float2(0, rcp.y);
    float2 p1 = cur - dir, p2 = cur + dir;
    float end1 = L(p1) - local_avg, end2 = L(p2) - local_avg;
    bool done1 = abs(end1) >= grad, done2 = abs(end2) >= grad;
    for (int i = 1; i < STEPS && !(done1 && done2); i++) {
        if (!done1) { p1 -= dir * STEP_SIZE[i]; end1 = L(p1) - local_avg; done1 = abs(end1) >= grad; }
        if (!done2) { p2 += dir * STEP_SIZE[i]; end2 = L(p2) - local_avg; done2 = abs(end2) >= grad; }
    }
    float d1 = horz ? uv.x - p1.x : uv.y - p1.y;
    float d2 = horz ? p2.x - uv.x : p2.y - uv.y;
    bool towards1 = d1 < d2;
    float dmin = min(d1, d2);
    float offset = -dmin / (d1 + d2) + 0.5;
    // Only blend if the edge end we are nearer to agrees with this pixel's side of the edge.
    bool center_smaller = m < local_avg;
    bool good = ((towards1 ? end1 : end2) < 0.0) != center_smaller;
    float final_offset = good ? offset : 0.0;

    // Sub-pixel aliasing: a lone bright or dark pixel is softened towards its neighbours.
    float avg = (2.0 * (n + s + e + w) + nw + ne + sw + se) / 12.0;
    float sub1 = saturate(abs(avg - m) / range);
    float sub2 = (-2.0 * sub1 + 3.0) * sub1 * sub1;
    final_offset = max(final_offset, sub2 * sub2 * SUBPIXEL);

    float2 fuv = uv;
    if (horz) fuv.y += final_offset * step_len; else fuv.x += final_offset * step_len;
    return float4(scene_tex.SampleLevel(samplers[0], fuv, 0).rgb, 1.0);
}
