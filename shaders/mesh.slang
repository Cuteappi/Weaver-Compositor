// The uber-shader for meshes: every scene material, client windows, window frames and the
// 2D UI. One vertex and one fragment entry point; the effect id in the push constants
// picks the material.
import common;
import noise;
import fragment;
import booth;

struct VSIn {
    [[vk::location(0)]] float3 pos    : POSITION;
    [[vk::location(1)]] float3 normal : NORMAL;
    [[vk::location(2)]] float2 uv     : TEXCOORD0;
    [[vk::location(3)]] float  occl   : TEXCOORD1;
};

struct V2F {
    float4 pos : SV_Position;
    [[vk::location(0)]] float3 world  : WORLD;
    [[vk::location(1)]] float3 normal : NORMAL;
    [[vk::location(2)]] float2 uv     : TEXCOORD0;
    [[vk::location(3)]] float3 local  : LOCAL;
    [[vk::location(4)]] float  occl   : OCCLUSION;
};

[shader("vertex")]
V2F vs_main(VSIn i) {
    V2F o;
    int effect = int(pc.params.x);
    o.uv = i.uv;
    o.occl = i.occl;
    o.local = i.pos;
    if (effect >= EFFECT_2D_FIRST) {
        // 2D UI and docked windows: the model matrix maps the unit quad straight to clip space.
        o.pos = mul(pc.model, float4(i.pos, 1.0));
        o.world = float3(0);
        o.normal = float3(0, 0, 1);
        return o;
    }
    float4 world = mul(pc.model, float4(i.pos, 1.0));
    o.world = world.xyz;
    o.normal = mul((float3x3)pc.model, i.normal);
    o.pos = mul(frame.view_proj, world);
    if (effect == EFFECT_BOOTH_SKY) {
        o.pos.z = 0.0; // reversed-Z: 0 is infinitely far away
    }
    return o;
}
float time_s() { return frame.params.x; }
float3 view_dir() { return normalize(frame.camera_pos.xyz - v_world); }



// ------------------------------------------------------------------ client surfaces

// params.y: bit 0 = nearest sampling, bit 1 = the texture stores sRGB-encoded values in a
// UNORM or float format (10-bit and half-float client buffers) and must be linearized here;
// 8-bit buffers use *_SRGB formats, which the sampler decodes.
//
// A window seen from afar (on a CRT in the overview) covers several texels per screen
// pixel, and client textures have no mipmaps: one bilinear tap would shimmer and drop
// detail. When the pixel's footprint is bigger than a texel, average a grid of taps
// spread over it instead (a box filter sized by the derivatives).
float4 surface(float2 uv) {
    float2 t = pc.uv_rect.xy + uv * pc.uv_rect.zw;
    int mode = int(pc.params.y);
    float2 dx = ddx(t), dy = ddy(t); // before any branch: derivatives need all lanes
    float2 texels = float2(tex_size(tex)) * max(abs(dx) + abs(dy), float2(1e-8));
    float4 c;
    if ((mode & 1) == 0 && max(texels.x, texels.y) > 1.25) {
        int k = int(clamp(ceil(max(texels.x, texels.y)), 2.0, 4.0)); // 2x2 .. 4x4 taps
        c = float4(0);
        for (int i = 0; i < k; i++) {
            for (int j = 0; j < k; j++) {
                float2 o = (float2(i, j) + 0.5) / float(k) - 0.5;
                c += tex.SampleLevel(samplers[0], t + dx * o.x + dy * o.y, 0);
            }
        }
        c /= float(k * k);
    } else {
        c = (mode & 1) != 0 ? tex.Sample(samplers[1], t) : tex.Sample(samplers[0], t);
    }
    if ((mode & 2) != 0) {
        float3 v = max(c.rgb, 0.0);
        c.rgb = select(v <= 0.04045, v / 12.92, pow((v + 0.055) / 1.055, 2.4));
    }
    return c;
}

// Rounded window corners. color = this surface's rect in window pixels, extra.zw = window
// size. Away from the corners the mask is exactly 1, so client pixels pass through untouched.
float window_mask() {
    if (pc.extra.z <= 0.0) return 1.0;
    float2 size = pc.extra.zw;
    float2 p = pc.color.xy + v_uv * pc.color.zw;
    float d = sd_round_box(p - size * 0.5, size * 0.5, 18.0); // WINDOW_RADIUS in tiling.odin
    float aa = max(fwidth(d), 1e-3);
    return clamp(0.5 - d / aa, 0.0, 1.0);
}

float4 screen(float2 uv) {
    float4 c = surface(uv);
    float appear = pc.extra.y;
    if (appear < 1.0) c *= smoothstep(0.0, 1.0, appear); // fade in on map
    // extra.x: how much the window looks like a CRT image (seen from afar in the booth);
    // 0 at the 1:1 focus pose, so client pixels pass through untouched there.
    float k = pc.extra.x;
    if (k > 0.001) {
        float2 item = pc.color.xy + uv * pc.color.zw;          // window pixels
        float scan = 0.5 + 0.5 * cos(item.y * 3.14159);       // one scanline per 2 px
        float2 cc = (item / max(pc.extra.zw, float2(1.0))) * 2.0 - 1.0;
        float vig = smoothstep(1.7, 0.5, length(cc));
        float3 tint = c.rgb * float3(0.9, 1.0, 1.1) + float3(0.0, 0.012, 0.025) * c.a;
        c.rgb = lerp(c.rgb, tint * (1.0 - 0.35 * scan) * vig, k);
    }
    return c;
}

// ------------------------------------------------------------------ screens
//
// Every workspace's desktop is drawn into its own texture, one texel per desktop pixel,
// and this is the material of the workspace's screen mesh in the scene. On a CRT the
// mesh follows the glass's curve and the picture is a cathode-ray tube's:
//
//   - Every desktop row is one sweep of the electron beam: a Gaussian spot, wider where
//     the picture is bright, with dark gaps between the lines.
//   - Along a line the beam is soft: neighbouring pixels blend a little.
//   - The light comes out through a slot mask of red, green and blue phosphor stripes, one
//     output pixel wide, so up close every pixel is made of coloured dots.
//   - Light scatters in the glass (halation), corners are round, the edges fall off, and
//     the glass catches a reflection. The picture's curve is the mesh's: it is painted on
//     the bulging phosphor (tiling.odin screen_bulge), in plain mode too.
//
// The tube's detail is drawn only where a texel is at least about a pixel; further away
// the picture is filtered like any texture. A plain screen is flat and, docked, shows
// every texel on exactly one pixel. The Screen blend (render_draw.odin) marks these
// pixels so the post pass leaves them untouched. This is the phosphor, inside the tube:
// the glass in front of it, with its reflections, is a separate surface (booth.slang
// metal material 9).
//
// color = (squeeze x, squeeze y, snow, roll); uv_rect = (CRT amount, degauss, corner
// radius / height, flash); extra = (hover, focus, power, opening half height); params.z =
// opening half width (m: the bezel's opening, booth.odin build_monitor).

float2 tube_size() { return float2(tex_size(tex)); }

float4 tube_px(int2 px) {
    int2 d = int2(tube_size());
    return tex.Load(int3(clamp(px, int2(0), d - 1), 0));
}

float tube_beam_h(float d) { return exp2(-2.6 * d * d); }

// One scanline (texel row) at horizontal position x (texels): the soft beam over four pixels.
float4 tube_line(int row, float x) {
    float fx = x - 0.5;
    int ix = int(floor(fx));
    float f = fx - float(ix);
    float4 c = float4(0);
    float wsum = 0;
    for (int k = -1; k <= 2; k++) {
        float w = tube_beam_h(float(k) - f);
        c += tube_px(int2(ix + k, row)) * w;
        wsum += w;
    }
    return c / wsum;
}

// The scanned picture at p (texels): the rows around it, each a Gaussian in y whose width
// grows with its brightness.
float4 tube_scanned(float2 p) {
    float fy = p.y - 0.5;
    int iy = int(floor(fy));
    float f = fy - float(iy);
    float4 c = float4(0);
    for (int k = -1; k <= 2; k++) {
        float4 l = tube_line(iy + k, p.x);
        float bright = max(max(l.r, l.g), l.b);
        float d = float(k) - f;
        float hard = lerp(-9.0, -3.6, sqrt(saturate(bright)));
        c += l * exp2(hard * d * d);
    }
    return c;
}

// The slot mask in output pixels: red, green and blue stripes, a darker slot every fourth
// row, staggered between neighbouring triads.
float3 tube_mask(float2 out_px) {
    int x = int(floor(out_px.x));
    int y = int(floor(out_px.y));
    int triad = x / 3;
    int ch = x - triad * 3;
    // each channel bright on its own stripe, dim on the other two: the phosphor dots
    float3 m = float3(0.42);
    if (ch == 0) m.r = 1.55; else if (ch == 1) m.g = 1.55; else m.b = 1.55;
    int row = (y + (triad & 1) * 2) & 3;
    if (row == 3) m *= 0.55;
    return m;
}

// The texture filtered for this pixel's footprint. A texel covering a pixel or more is
// drawn sharp: inside it the colour is flat, and only the last pixel's width blends into
// the next texel, so edges are anti-aliased and pixels stay even at any scale. A bit
// smaller than a pixel (the curved glass's edges, docked) is plain bilinear: still
// smooth, never stair-stepped. Seen small, a box of taps (client textures have no mipmaps).
float4 tube_filtered(float2 uv, float fp) {
    float2 D = tube_size();
    if (fp <= 1.0) {
        float2 p = uv * D - 0.5;
        float2 i = floor(p);
        float2 f = saturate((p - i - 0.5) / max(fp, 1e-3) + 0.5);
        return tex.SampleLevel(samplers[0], (i + f + 0.5) / D, 0);
    }
    if (fp < 1.75) return tex.SampleLevel(samplers[0], uv, 0);
    float2 dx = ddx(uv), dy = ddy(uv);
    int k = int(clamp(ceil(fp), 2.0, 4.0));
    float4 c = float4(0);
    for (int i = 0; i < k; i++) {
        for (int j = 0; j < k; j++) {
            float2 o = (float2(i, j) + 0.5) / float(k) - 0.5;
            c += tex.SampleLevel(samplers[0], uv + dx * o.x + dy * o.y, 0);
        }
    }
    return c / float(k * k);
}

float hash_tube(float2 p) {
    float3 p3 = frac(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

float4 tube_fx() {
    float2 D = tube_size();
    float amount = pc.uv_rect.x;
    float flash = pc.uv_rect.w;
    float power = pc.extra.z;
    float t = frame.params.x;
    float2 uv0 = v_uv;
    float2 dux = ddx(uv0 * D), duy = ddy(uv0 * D); // before any branch
    float fp = max(length(dux), length(duy)); // texels per pixel

    // squeezes (power, channel change) and the vertical roll
    float2 c = uv0 * 2.0 - 1.0;
    float2 uv = uv0;
    float2 sq = pc.color.xy * float2(clamp(power / 0.45, 0.004, 1.0), clamp((power - 0.45) / 0.55, 0.004, 1.0));
    uv = (uv - 0.5) / sq + 0.5;
    float roll = pc.color.w;
    float blank = 0.0;
    if (roll != 0.0) {
        float y = uv.y + roll;
        float wrapped = y - floor(y);
        blank = smoothstep(0.035, 0.0, min(wrapped, 1.0 - wrapped));
        uv.y = wrapped;
    }
    // degauss (after a MODE or DOT change): the picture wobbles as the coil's field dies away
    float dg = pc.uv_rect.y;
    float dk = dg * dg;
    if (dg > 0.0) {
        uv.x += (sin(uv.y * 23.0 + t * 47.0) * 0.006 + sin(uv.y * 5.0 - t * 13.0) * 0.005) * dk;
        uv.y += sin(uv.x * 17.0 - t * 39.0) * 0.004 * dk;
    }
    bool inside = all(uv >= 0.0) && all(uv <= 1.0);

    float4 col = float4(0);
    if (inside) {
        float4 plain = tube_filtered(uv, fp);
        col = plain;
        float detail = saturate(1.8 - fp);
        if (amount * detail > 0.001) {
            float2 p = uv * D;
            float4 crt = tube_scanned(p);
            // halation: a little light scattered in the glass round bright parts
            float4 halo = (tube_px(int2(floor(p + float2(2.5, 0)))) + tube_px(int2(floor(p - float2(2.5, 0))))
                         + tube_px(int2(floor(p + float2(0, 2)))) + tube_px(int2(floor(p - float2(0, 2))))) * 0.25;
            crt += halo * 0.16;
            crt.rgb *= tube_mask(frag_coord.xy);
            float band = 1.0 + 0.025 * smoothstep(0.08, 0.0, abs(frac(uv0.y - t * 0.11) - 0.5) - 0.42);
            crt.rgb *= band * (0.992 + 0.008 * sin(t * 377.0)) * 1.38;
            col = lerp(plain, crt, amount * detail);
        }
        if (amount > 0.0 && detail < 1.0) {
            // too far for the mask: a hint of scanlines and the phosphor's tint
            col.rgb *= lerp(1.0, 0.86 + 0.14 * sin(uv.y * D.y * PI), amount * (1.0 - detail) * step(fp, 3.0) * 0.5);
        }
        col *= 1.0 - blank;
        if (dg > 0.0) {
            // and the colour purity swirls: blotches of tint drifting over the picture
            float a = uv.x * 7.0 + uv.y * 5.0 + t * 6.0 + sin(uv.y * 9.0 + t * 3.0) * 1.5;
            float3 tint = 0.5 + 0.5 * float3(sin(a), sin(a + 2.09), sin(a + 4.19));
            col.rgb = lerp(col.rgb, col.rgb * (0.35 + 1.3 * tint), dg * 0.75);
            col.rgb *= 1.0 + dk * 0.3;
        }
    }
    // snow: the tuner between stations
    float snow = pc.color.z;
    if (snow > 0.0) {
        float n = hash_tube(floor(frag_coord.xy / 2.0) + frac(t * 61.0) * 917.0);
        float streak = hash_tube(float2(floor(frag_coord.y / 3.0), floor(t * 47.0)));
        col = lerp(col, float4(float3(n * (0.55 + 0.45 * streak)) * 0.85, 1.0), snow);
    }
    // a collapsing picture burns bright; the line (or dot) it shrinks to glows
    float burn = flash + (1.0 - sq.x * sq.y) * 1.5;
    col.rgb *= burn;
    if (sq.y < 0.2) {
        float2 e = abs(uv0 - 0.5);
        float line = smoothstep(0.004, 0.0, e.y) * smoothstep(sq.x * 0.5 + 0.01, sq.x * 0.5, e.x) * (1.0 - sq.y / 0.2);
        col += float4(0.85, 0.92, 1.0, 1.0) * line * 2.0 * step(0.01, power);
    }

    // the tube: rounded corners, the edges falling off, the dark glass, a reflection
    float r = pc.uv_rect.z * D.y;
    float corner = sd_round_box((uv0 - 0.5) * D, D * 0.5, r);
    float shape = saturate(0.5 - corner / max(fp, 0.5));
    float2 e = abs(c);
    // the curved faceplate dims the picture towards its edges, plain or CRT: the light
    // leaves the bowed glass at a slant there
    float vignette = saturate(1.0 - pow(max(e.x, e.y), 14.0) * 0.4) * (1.0 - 0.04 * dot(c, c));
    col.rgb *= vignette;
    col.a = 1.0;
    // the bezel's lip shades the picture's edge: black where the opening cuts it, full
    // brightness about 9 pixels in (docked), round the rounded corners too. The lip stands
    // 4 mm in front of the faceplate all round (it follows the dome), so follow the ray
    // from the camera back out to it and see how far inside the opening that is
    float2 half_open = float2(pc.params.z, pc.extra.w);
    float3 dl = mul(transpose((float3x3)pc.model), v_world - frame.camera_pos.xyz); // camera -> here, in the mesh's frame
    float2 at_lip = v_local.xy + dl.xy * (0.004 / min(dl.z, -1e-4));
    float sd = sd_round_box(at_lip, half_open, pc.uv_rect.z * 8.0 * half_open.y);
    float mpp = max(length(float2(ddx(sd), ddy(sd))), 1e-7); // metres per pixel
    float k = saturate(-sd / min(9.0 * mpp, 0.016 * half_open.y));
    col.rgb *= k * k * (3.0 - 2.0 * k);
    col *= shape;
    return col;
}

// A CRT's idle picture (booth.slang crt_* scenes), painted into its screen texture.
// extra = (style, dim, -); color = data (music level, system stats); uv_rect.xy = size.
float4 wallpaper_fx() {
    float2 q = float2(v_uv.x, 1.0 - v_uv.y);
    float asp = pc.uv_rect.x / max(pc.uv_rect.y, 1.0);
    float t = t_now();
    int style = int(pc.extra.y + 0.5);
    float3 col;
    if (style == 0)      col = crt_sunset(q, asp, t);
    else if (style == 1) col = crt_code(q, asp, t);
    else if (style == 2) col = crt_city(q, asp, t);
    else if (style == 3) col = crt_bars(q, asp, t);
    else if (style == 4) col = crt_cctv(q, asp, t);
    else if (style == 5) col = crt_radar(q, asp, t);
    else if (style == 6) col = crt_static(q, asp, t);
    else if (style == 7) col = crt_stats(q, asp, t);
    else                 col = crt_scope(q, asp, t);
    col *= lerp(1.0, 0.25, pc.extra.z); // dimmed behind its clock, or behind windows
    return float4(saturate(col * 0.95), 1.0);
}

// ------------------------------------------------------------------ window chrome

// Drawn behind a window, in its plane: a rounded border (a flowing cyan-to-magenta neon
// gradient on the focused window, a dim hairline otherwise), a glow and a soft shadow.
// uv_rect = (window w, h, margin, corner radius) in window pixels; color = accent (linear);
// extra.y = shadow opacity, extra.z = focus (0..1), extra.w = border width (px).
float4 window_frame() {
    float2 size = pc.uv_rect.xy;
    float m = pc.uv_rect.z;
    float rad = pc.uv_rect.w;
    float2 p = v_uv * (size + 2.0 * m) - m;
    float d = sd_round_box(p - size * 0.5, size * 0.5, rad);   // > 0 outside the window
    float px = max(fwidth(d), 1e-3);
    float focus = pc.extra.z;
    float bw = max(pc.extra.w, px);                            // never thinner than a pixel
    // the border sits just outside the window edge (half a pixel under it, so the rounded
    // corners have no seam) and never reaches into the window's own pixels
    float band = smoothstep(-0.5 - px, -0.5, d) * (1.0 - smoothstep(bw - px, bw, d));
    float2 c = (p - size * 0.5) / max(size, float2(1.0));
    float g = 0.5 + 0.5 * sin(atan2(c.y, c.x) + frame.params.x * 0.8);
    float3 neon = lerp(pc.color.rgb, float3(1.0, 0.16, 0.62), g);
    float3 border = lerp(float3(0.22, 0.22, 0.27), neon * 1.3, focus);
    float ba = band * lerp(0.55, 1.0, focus);
    float outside = smoothstep(-px, 0.0, d);
    float glow = focus * exp(-max(d - bw, 0.0) / 5.0) * 0.28 * outside;
    float shadow = pc.extra.y * pow(clamp(1.0 - d / m, 0.0, 1.0), 2.2) * outside;
    float3 col = border * ba + neon * glow;
    float a = max(ba, shadow * (1.0 - ba));
    return float4(col, a) * pc.params.w;
}

// ------------------------------------------------------------------ sprites

// An additive glow sprite (lamp halos, sparks, haze).
float4 glow() {
    float2 c = v_uv * 2.0 - 1.0;
    float r = length(c);
    float core = exp(-r * r * 40.0);
    float halo = exp(-r * 5.0) * 0.35;
    float i = (core + halo) * smoothstep(1.0, 0.7, r);
    return float4(pc.color.rgb * i * pc.params.z, 0.0);
}

// ------------------------------------------------------------------ 2D UI (screen pixels)

float2 ui_size() { return abs(float2(pc.model[0][0], pc.model[1][1])) * frame.params.yz * 0.5; }

// Rounded rect with border and outer shadow. The quad includes `shadow` px of margin.
// color = fill (linear rgb, alpha); uv_rect = (radius, border px, shadow px, shadow alpha);
// extra.yzw = border colour, params.z = border alpha.
float4 ui_shape(float3 fill_rgb, float fill_a) {
    float2 size = ui_size();
    float s = pc.uv_rect.z;
    float2 inner = size - 2.0 * s;
    float2 p = v_uv * size - s;
    float d = sd_round_box(p - inner * 0.5, inner * 0.5, pc.uv_rect.x);
    float inside = clamp(0.5 - d, 0.0, 1.0);
    float bw = pc.uv_rect.y;
    float border = bw > 0.0 ? clamp(0.5 - abs(d + bw * 0.5) + bw * 0.5, 0.0, 1.0) * pc.params.z : 0.0;
    float shadow = s > 0.0 ? pc.uv_rect.w * pow(clamp(1.0 - d / s, 0.0, 1.0), 2.5) * (1.0 - inside) : 0.0;
    float4 c = float4(fill_rgb * fill_a, fill_a) * inside;
    c = c * (1.0 - border) + float4(pc.extra.yzw * border, border);
    c += float4(0, 0, 0, shadow) * (1.0 - c.a);
    return c;
}

// Frosted glass: the blurred, tonemapped scene behind the panel, tinted.
float4 ui_glass() {
    float2 suv = frag_coord.xy / frame.params.yz;
    float3 back = tex.Sample(samplers[0], suv).rgb / 5.0;
    float3 frosted = tonemap(back) * 1.05 + 0.015;
    float3 rgb = lerp(frosted, pc.color.rgb, pc.color.a);
    return ui_shape(rgb, 1.0);
}

float4 ui_text() {
    float cov = tex.Sample(samplers[1], v_uv).a;
    return float4(pc.color.rgb * pc.color.a, pc.color.a) * cov;
}


// ------------------------------------------------------------------ main

[shader("fragment")]
float4 fs_main(V2F i) : SV_Target {
    v_world = i.world;
    v_normal = i.normal;
    v_uv = i.uv;
    v_local = i.local;
    v_occl = i.occl;
    frag_coord = i.pos;

    int raw = int(pc.params.x);
    int effect = raw % EFFECT_CLIP_FLAG;
    float4 c;
    if (effect == EFFECT_SCREEN)            c = screen(v_uv) * window_mask();
    else if (effect == EFFECT_CRT)          c = screen(v_uv) * window_mask(); // the screen mesh is the tube
    else if (effect == EFFECT_WINDOW_FRAME) c = window_frame();
    else if (effect == EFFECT_GLOW)         c = glow();
    else if (effect == EFFECT_METAL)        c = metal_fx();
    else if (effect == EFFECT_DEVICE)       c = device_fx();
    else if (effect == EFFECT_NEON)         c = neon_fx();
    else if (effect == EFFECT_MONITOR)      c = monitor_fx();
    else if (effect == EFFECT_SCREEN_TEXT)  c = screen_text_fx();
    else if (effect == EFFECT_FLOOR)        c = floor_fx();
    else if (effect == EFFECT_FACADE)       c = facade_fx();
    else if (effect == EFFECT_BOOTH_SKY)    c = float4(booth_sky(normalize(v_local)), 1.0);
    else if (effect == EFFECT_UI_RECT)      c = ui_shape(pc.color.rgb, pc.color.a);
    else if (effect == EFFECT_UI_GLASS)     c = ui_glass();
    else if (effect == EFFECT_UI_TEXT)      c = ui_text();
    else if (effect == EFFECT_UI_IMAGE)     c = tex.Sample(samplers[1], v_uv);
    else if (effect == EFFECT_TUBE)         c = tube_fx();
    else if (effect == EFFECT_WALLPAPER)    c = wallpaper_fx();
    else {
        float4 base = pc.color * tex.Sample(samplers[0], v_uv);
        c = float4(base.rgb * base.a, base.a);
    }
    return c * pc.params.w;
}
