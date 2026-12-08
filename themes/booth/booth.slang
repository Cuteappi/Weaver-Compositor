import common;
import noise;
import fragment;

// The neon terminal booth (theme 1): rusted metal, CRT monitors, neon tubes, a wet street.
//
// Reflections in the wet street are the scene drawn a second time, mirrored in y = 0. The
// mirrored copies are shaded exactly like their originals: every material works in
// "shading space", where a mirrored fragment's position, normal and eye are flipped back.
// Included by mesh.frag (needs v_world, v_normal, v_uv, v_local, tex, sd_round_box).


bool mirrored() { return determinant(((float3x3)pc.model)) < 0.0; }
float3 flip_y(float3 p) { return float3(p.x, -p.y, p.z); }
float3 s_pos() { return mirrored() ? flip_y(v_world) : v_world; }
float3 s_eye() { return mirrored() ? flip_y(frame.camera_pos.xyz) : frame.camera_pos.xyz; }
float3 s_nrm() { float3 n = normalize(v_normal); return mirrored() ? flip_y(n) : n; }
float3 obj_size() { return float3(length(column(pc.model, 0).xyz), length(column(pc.model, 1).xyz), length(column(pc.model, 2).xyz)); }
float t_now() { return frame.params.x; }

float h21(float2 p) { return hash13(float3(p, 17.0)); }

// Anti-aliased line at the integers of x (1 on the line).
float gridline(float x, float width) {
    float d = abs(frac(x - 0.5) - 0.5);
    float w = max(fwidth(x), 1e-4);
    return 1.0 - smoothstep(width * w, (width + 1.5) * w, d);
}

// Normal perturbation from a height field (metres), via screen-space derivatives.
float3 bump(float3 N, float3 P, float h, float k) {
    float3 dpdx = ddx(P), dpdy = ddy(P);
    float dhx = ddx(h), dhy = ddy(h);
    float3 r1 = cross(dpdy, N), r2 = cross(N, dpdx);
    float det = dot(dpdx, r1);
    float3 g = sign(det) * (dhx * r1 + dhy * r2);
    float3 n = abs(det) * N - k * g;
    return dot(n, n) > 1e-12 ? normalize(n) : N;
}

// ------------------------------------------------------------------ lighting

float d_ggx(float nh, float a) {
    float a2 = a * a;
    float d = nh * nh * (a2 - 1.0) + 1.0;
    return a2 / (PI * d * d);
}

float3 booth_ambient(float3 N) {
    float3 down = float3(0.016, 0.008, 0.020);  // bounce off the wet, neon-lit street
    float3 up = float3(0.014, 0.016, 0.032);    // overcast city glow
    float3 a = lerp(down, up, N.y * 0.5 + 0.5);
    return a + float3(0.55, 0.62, 0.95) * frame.world.w * (0.25 + 0.75 * max(N.y, 0.0));
}

// Diffuse and specular from every local light. Lights are line segments (a point light has
// a == b); specular uses the point on the segment closest to the reflection ray (Karis).
void booth_lights(float3 P, float3 N, float3 V, float rough, out float3 diff, out float3 spec) {
    diff = float3(0);
    spec = float3(0);
    float3 R = reflect(-V, N);
    float a = max(rough * rough, 0.003);
    int n = int(frame.world.x);
    for (int i = 0; i < n; i++) {
        float range = frame.lights_a[i].w;
        float3 L0 = frame.lights_a[i].xyz - P;
        float3 Ld = frame.lights_b[i].xyz - frame.lights_a[i].xyz;
        float ll = max(dot(Ld, Ld), 1e-6);
        float3 Lc = L0 + Ld * clamp(-dot(L0, Ld) / ll, 0.0, 1.0);
        float d = length(Lc);
        if (d > range) continue;
        float3 col = frame.lights_c[i].rgb;
        float win = pow(clamp(1.0 - pow(d / range, 4.0), 0.0, 1.0), 2.0);
        float3 L = Lc / max(d, 1e-4);
        diff += col * win / (1.0 + d * d * 2.0) * max(dot(N, L), 0.0);
        if (mirrored()) continue; // reflections: diffuse is enough

        float rld = dot(R, Ld);
        float ts = (dot(R, L0) * rld - dot(L0, Ld)) / max(ll - rld * rld, 1e-6);
        float3 Ls = L0 + Ld * clamp(ts, 0.0, 1.0);
        float ds = length(Ls);
        float3 Lsn = Ls / max(ds, 1e-4);
        float nl = max(dot(N, Lsn), 0.0);
        float nh = max(dot(N, normalize(Lsn + V)), 0.0);
        float aa = min(a + 0.015 / max(ds, 0.05), 1.0); // big, near lights widen the lobe
        spec += col * win / (1.0 + ds * ds * 2.0) * min(d_ggx(nh, aa), 80.0) * nl * 0.25;
    }
}

float3 booth_fog(float3 col) {
    float d = length(v_world - frame.camera_pos.xyz);
    float f = 1.0 - exp(-d * frame.world.y);
    float3 fog = float3(0.030, 0.016, 0.042) + float3(0.5, 0.55, 0.85) * frame.world.w * 0.12;
    return lerp(col, fog, f);
}

struct Surf {
    float3 albedo;
    float rough;
    float metal;
    float3 emit;
    float h; // height (m) for bump mapping
};

float3 shade(Surf s, float3 P, float3 N, float3 V) {
    float3 diff, spec;
    booth_lights(P, N, V, s.rough, diff, spec);
    float nv = max(dot(N, V), 0.0);
    float3 F0 = lerp(float3(0.04), s.albedo, s.metal);
    float3 F = F0 + (1.0 - F0) * pow(1.0 - nv, 5.0) * (1.0 - s.rough);
    float ao = 1.0 - v_occl * 0.85;
    float3 col = s.albedo * (1.0 - s.metal * 0.85) * (diff * lerp(1.0, ao, 0.6) + booth_ambient(N) * ao) + spec * F * lerp(1.0, ao, 0.5) + s.emit;
    return booth_fog(col);
}

// ------------------------------------------------------------------ materials

// Painted steel that has been out in the rain for years: rust blooms, grime runs below
// edges, fine scratches, and rain beads that catch the neon.
Surf rusty(float3 P, float3 paint, float seed) {
    // The booth's most-drawn material, so it is careful with noise: the patch pattern is
    // three octaves, and the layers that only show inside a rust patch (its colour, pits,
    // flakes) or up close (grain, streaks, scratches, droplets) are skipped elsewhere.
    Surf s;
    float3 q = P + seed * 7.31;
    bool lite = mirrored(); // reflections are blurred by the wet street: skip fine detail
    float big = fbm(q * 1.7, lite ? 2 : 3);
    float mid = fbm(q * 7.0, lite ? 1 : 2);
    float run = lite ? 0.5 : fbm(float3(q.x * 26.0, q.y * 1.3, q.z * 26.0), 2);
    float pattern = big * 0.72 + mid * 0.45 + run * 0.22 - 0.05;
    float rust = smoothstep(0.56, 0.80, pattern);
    s.emit = float3(0);
    s.metal = 0.0;
    float3 rc = float3(0.12, 0.05, 0.02);
    if (lite) {
        s.albedo = lerp(paint * (0.72 + 0.55 * mid), rc, rust);
        s.rough = lerp(0.38, 0.86, rust);
        s.h = 0.0;
        return s;
    }
    float fp = length(fwidth(q));
    float near1 = clamp(1.5 - fp * 60.0, 0.0, 1.0);  // detail at ~1/60 m
    float near2 = clamp(1.5 - fp * 220.0, 0.0, 1.0); // and at ~1/220 m
    float pits = 0.0, flakes = 0.5;
    if (rust > 0.001) {
        rc = lerp(float3(0.055, 0.025, 0.014), float3(0.20, 0.075, 0.025), smoothstep(0.35, 0.8, vnoise(q * 13.0)));
        pits = smoothstep(0.55, 0.85, vnoise(q * 31.0)) * rust;
        if (near1 > 0.0) flakes = smoothstep(0.5, 0.75, fbm(q * 95.0, 2));
        rc *= lerp(1.0, 0.55 + 0.9 * flakes, near1);
    }
    float3 p = paint * (0.72 + 0.55 * mid) * lerp(1.0, 0.55, smoothstep(0.45, 0.85, run));
    // fine detail, faded out where it would be smaller than a pixel (so it never shimmers):
    // grain in the paint, a darker bleed round each patch, thin drip streaks below it
    float grain = near2 > 0.0 ? vnoise(q * 260.0) - 0.5 : 0.0;
    p *= 1.0 + grain * 0.22 * near2;
    float bleed = smoothstep(0.42, 0.56, pattern) * (1.0 - rust);
    p *= 1.0 - bleed * 0.35;
    float streak = 0.0;
    if (near1 > 0.0 && rust < 0.999 && big > 0.3) {
        streak = smoothstep(0.6, 0.85, vnoise(float3(q.x * 140.0, q.y * 5.0, q.z * 140.0))) * near1 * smoothstep(0.3, 0.6, big) * (1.0 - rust);
    }
    p = lerp(p, float3(0.12, 0.05, 0.02), streak * 0.45);
    s.albedo = lerp(p, rc, rust);
    s.rough = lerp(0.38, 0.86, rust) + grain * 0.1 * near2;
    float drop = 0.0;
    if (near1 > 0.0) {
        float3 sq = float3(q.x * 420.0, q.y * 9.0, q.z * 420.0);
        float scratch = smoothstep(0.82, 0.95, vnoise(sq)) * clamp(1.3 - length(fwidth(sq)) * 0.8, 0.0, 1.0);
        s.albedo = lerp(s.albedo, float3(0.22, 0.2, 0.2), scratch * 0.35 * (1.0 - rust));
        s.rough = lerp(s.rough, 0.25, scratch * 0.5);
        float3 dq = q * 150.0;
        drop = smoothstep(0.86, 0.95, vnoise(dq)) * (1.0 - rust * 0.6);
        drop *= clamp(1.4 - length(fwidth(dq)) * 0.7, 0.0, 1.0); // fade before it aliases
        s.rough = lerp(s.rough, 0.05, drop);
    }
    s.h = -pits * 0.0012 + drop * 0.0006 + mid * 0.0004 + (flakes - 0.5) * rust * 0.0005 * near1 + grain * 0.00012 * near2;
    return s;
}

// Worn paint on edges: where the surface curves sharply (bevels), the bare steel shows.
void edge_wear(inout Surf s, float3 P, float3 N) {
    if (mirrored()) return;
    float curv = length(fwidth(N)) / max(length(fwidth(P)), 1e-5);
    float wear = smoothstep(90.0, 260.0, curv) * smoothstep(0.3, 0.7, vnoise(P * 60.0));
    s.albedo = lerp(s.albedo, float3(0.30, 0.28, 0.27), wear);
    s.rough = lerp(s.rough, 0.3, wear);
    s.metal = lerp(s.metal, 1.0, wear);
}

// Off-white paper, grimy, with designs: 0 text (texture), 1 hazard triangle, 2 barcode,
// 3 warning stripes.
Surf paper(float2 uv, int design) {
    Surf s;
    float grime = fbm(float3(uv * 6.0, 3.0), 4);
    s.albedo = float3(0.62, 0.58, 0.50) * (0.6 + 0.5 * grime);
    s.rough = 0.8;
    s.metal = 0.0;
    s.emit = float3(0);
    s.h = 0.0;
    float ink = 0.0;
    if (design == 0) {
        ink = tex.Sample(samplers[0], uv).a;
    } else if (design == 1) {
        s.albedo = float3(0.75, 0.55, 0.04) * (0.7 + 0.4 * grime);
        float2 p = uv * 2.0 - 1.0;
        p.y = -p.y;
        float tri = max(abs(p.x) * 0.866 + p.y * 0.5, -p.y) - 0.42;
        ink = smoothstep(0.03, 0.0, abs(tri + 0.05) - 0.04);
        ink = max(ink, smoothstep(0.03, 0.0, max(abs(p.x) - 0.05, abs(p.y + 0.02) - 0.2)) * step(-0.12, p.y));
        ink = max(ink, smoothstep(0.03, 0.0, length(p - float2(0.0, -0.28)) - 0.06));
    } else if (design == 2) {
        float bars = step(0.5, hash13(float3(floor(uv.x * 46.0), 4.0, 2.0)));
        ink = bars * step(0.25, uv.y) * step(uv.y, 0.8) * step(0.08, uv.x) * step(uv.x, 0.92);
    } else {
        float st = step(0.5, frac((uv.x + uv.y) * 4.0));
        s.albedo = lerp(float3(0.62, 0.58, 0.52), float3(0.45, 0.04, 0.03), st) * (0.6 + 0.5 * grime);
    }
    s.albedo = lerp(s.albedo, float3(0.03), ink * 0.9);
    s.albedo *= lerp(0.55, 1.0, smoothstep(0.35, 0.6, fbm(float3(uv * 9.0, 7.0), 3) + 0.2));
    return s;
}

Surf plain(float3 col, float rough) {
    Surf s;
    s.albedo = col;
    s.rough = rough;
    s.metal = 0.0;
    s.emit = float3(0);
    s.h = 0.0;
    return s;
}

// Hover feedback: a cool rim and a faint lift, so you can tell what is clickable.
float3 hover_glow(float3 N, float3 V) {
    float k = pc.extra.x;
    if (k <= 0.001) return float3(0);
    float rim = pow(1.0 - max(dot(N, V), 0.0), 2.5);
    return float3(0.35, 0.95, 1.0) * k * (0.008 + rim * 0.35);
}

// Metal effect. extra.y = material: 0 rusty paint, 1 wet dark steel, 2 rubber / matte
// plastic, 3 paper, 4 chrome / worn metal (colour = base), 5 gloss plastic, 6 glass,
// 7 wet concrete, 8 printed plastic (texture over colour; uv_rect.x = glow, .y = dim).
// extra.x = hover.
float4 metal_fx() {
    float3 P = s_pos();
    float3 N = s_nrm();
    float3 V = normalize(s_eye() - P);
    int mat = int(pc.extra.y + 0.5);
    Surf s;
    if (mat == 2) {
        s = plain(pc.color.rgb, 0.42);
        s.albedo *= 0.8 + 0.4 * fbm(P * 40.0, 2);
    } else if (mat == 3 && int(pc.uv_rect.x + 0.5) == 4) {
        // an engraved plate: brushed aluminium with the letters cut dark into it
        s = plain(float3(0.55, 0.54, 0.52), 0.25);
        s.metal = 1.0;
        s.rough = lerp(0.18, 0.32, vnoise(float3(P.x * 300.0, P.y * 6.0, P.z * 300.0)));
        float ink = tex.Sample(samplers[0], v_uv).a;
        s.albedo = lerp(s.albedo, float3(0.02), ink * 0.95);
        s.rough = lerp(s.rough, 0.7, ink);
        s.metal = 1.0 - ink;
    } else if (mat == 3) {
        s = paper(v_uv, int(pc.uv_rect.x + 0.5));
    } else if (mat == 4) {
        s = plain(pc.color.rgb, 0.22);
        s.metal = 1.0;
        float brushed = vnoise(float3(P.x * 300.0, P.y * 6.0, P.z * 300.0));
        s.rough = lerp(0.16, 0.34, brushed * 0.6 + 0.4 * smoothstep(0.5, 0.8, fbm(P * 9.0, 3)));
        s.albedo *= lerp(1.0, 0.45, smoothstep(0.55, 0.8, fbm(P * 11.0, 3))); // tarnish
    } else if (mat == 5) {
        s = plain(pc.color.rgb, 0.12);
        s.rough = lerp(0.1, 0.3, fbm(P * 25.0, 2));
    } else if (mat == 6) {
        // glass: only reflections and a thin tint; it lets the scene behind it through
        float3 diff, spec;
        booth_lights(P, N, V, 0.04, diff, spec);
        float F = 0.04 + 0.96 * pow(1.0 - abs(dot(N, V)), 5.0);
        float3 col = spec * lerp(0.06, 1.0, F) + float3(0.02, 0.025, 0.04) * (1.0 + F * 4.0);
        float streak = smoothstep(0.75, 0.95, vnoise(float3(P.x * 30.0, P.y * 3.0 - t_now() * 0.4, P.z * 30.0)));
        col += float3(0.04) * streak;
        float a = clamp(0.06 + F * 0.5, 0.0, 0.8);
        return float4(booth_fog(col), a);
    } else if (mat == 14) {
        // A tiny CRT in a TV's control bar showing the focused app's icon: the icon a bit
        // inset on dark phosphor, the screen's corners rounded, scanlines and an RGB mask,
        // a soft glow, and the glass's sheen. extra.z = 1 when there is an icon.
        float2 q = v_uv;
        float2 c = q - 0.5;
        float2 bq = abs(c) - (0.5 - 0.16);
        float rounded = length(max(bq, 0.0)) + min(max(bq.x, bq.y), 0.0) - 0.16;
        float inside = smoothstep(0.0, -fwidth(rounded) * 1.5, rounded);
        float2 iuv = (q - 0.5) / 0.72 + 0.5; // the icon, inset
        float4 ic = float4(0);
        if (pc.extra.z > 0.5 && all(iuv >= 0.0) && all(iuv <= 1.0)) ic = tex.Sample(samplers[0], iuv);
        float3 col = float3(0.008, 0.014, 0.012) + ic.rgb; // premultiplied icon over the phosphor
        float rows = 40.0;
        float scan = 0.55 + 0.45 * pow(sin(q.y * rows * PI), 2.0);
        float px = frac(q.x * rows * 1.5);
        float3 mask = px < 0.333 ? float3(1.25, 0.8, 0.8) : px < 0.666 ? float3(0.8, 1.25, 0.8) : float3(0.8, 0.8, 1.25);
        col *= scan * mask * (1.0 - 0.35 * dot(c, c) * 4.0);
        float3 emit = col * 1.6 * inside;
        // glass: a faint highlight across the top
        float3 diff, spec;
        booth_lights(P, N, V, 0.1, diff, spec);
        emit += (spec * 0.25 + float3(0.02) * smoothstep(0.2, 0.0, abs(c.y + 0.28))) * inside;
        return float4(booth_fog(emit + float3(0.01) * (1.0 - inside)), 1.0);
    } else if (mat == 13) {
        // A bullet hole in a TV's faceplate (booth.odin gun), as a real one looks: a small
        // hole with a ragged edge; round it a cone of glass crushed white (the spall), its
        // rim chipped; hair-fine radial cracks running out, some branching, catching the
        // light as bright and dark lines; and a few faint arcs of concentric cracks between
        // them. extra.z = seed, extra.w = how much of it is left (it fades away).
        if (pc.uv_rect.x > 0.5) {
            // the photographed hole (themes/booth/textures/bullet_hole_N.png): premultiplied, with
            // real transparency, so the picture shows through the clear glass and half
            // through the cracks. Lit by the booth: the cracks and frosted glass catch the
            // lights (brighter where the glass faces one), the hole stays dark.
            float4 t = tex.Sample(samplers[0], v_uv);
            float3 diff, spec;
            booth_lights(P, N, V, 0.12, diff, spec);
            float lum = dot(t.rgb, float3(0.299, 0.587, 0.114)) / max(t.a, 1e-3); // how white this bit of damage is
            float3 lit = t.rgb * (0.7 + diff * 0.35) + spec * lum * t.a * 0.9;
            lit = lit / (1.0 + lit * 0.8);
            float fade = pc.extra.w;
            return float4(lit * fade, t.a * fade);
        }
        float2 c = v_uv * 2.0 - 1.0;
        float r = length(c);
        float ang = atan2(c.y, c.x);
        float seed = pc.extra.z;
        float fade = pc.extra.w;
        float aa = max(fwidth(r), 1e-4);
        float ragged = (vnoise(float3(ang * 9.0, seed, 1.0)) - 0.5) * 0.025;
        float core = smoothstep(0.045 + ragged + aa, 0.045 + ragged, r);
        float sp_r = 0.13 + (vnoise(float3(ang * 5.0, seed, 2.0)) - 0.5) * 0.05;
        float spall = smoothstep(sp_r + aa, sp_r - 0.01, r) * (1.0 - core);
        float frost = spall * (0.45 + 0.55 * vnoise(float3(c * 140.0, seed))) * (0.6 + 0.4 * smoothstep(sp_r, 0.05, r));
        float chip = smoothstep(0.004 + aa, 0.0, abs(r - sp_r)) * step(0.4, vnoise(float3(ang * 14.0, seed, 3.0)));
        float cracks = 0.0, shade_ = 0.0;
        for (int k = 0; k < 9; k++) {
            float h1 = hash13(float3(seed, float(k), 1.0));
            float a0 = (float(k) + h1 * 0.8) / 9.0 * 2.0 * PI;
            float len = 0.45 + 0.5 * hash13(float3(seed, float(k), 2.0));
            float wob = (vnoise(float3(r * 7.0, float(k), seed)) - 0.5) * 0.18 + (vnoise(float3(r * 40.0, float(k), seed)) - 0.5) * 0.03;
            float da = ang - a0 - wob;
            da = atan2(sin(da), cos(da));
            float d = abs(da) * r;
            float w = 0.0022 * (1.0 - r / len) + 0.0006;
            float line_ = smoothstep(w + aa, w * 0.3, d) * step(0.1, r) * step(r, len);
            // a branch splitting off part way along
            float bp = 0.25 + 0.3 * hash13(float3(seed, float(k), 4.0));
            float ba = a0 + (hash13(float3(seed, float(k), 5.0)) - 0.5) * 0.9;
            float db = abs(atan2(sin(ang - ba - wob), cos(ang - ba - wob))) * r;
            line_ = max(line_, smoothstep(0.0012 + aa, 0.0003, db) * step(bp, r) * step(r, bp + 0.25));
            cracks = max(cracks, line_);
            shade_ = max(shade_, line_ * step(0.5, frac(r * 9.0 + h1))); // the crack's dark side
        }
        float rings = 0.0;
        for (int k = 0; k < 3; k++) {
            float rr = 0.24 + 0.17 * float(k) + (vnoise(float3(ang * 2.5, seed, float(k))) - 0.5) * 0.06;
            float seg = step(0.55, vnoise(float3(ang * 3.0, seed + 9.0, float(k))));
            rings = max(rings, smoothstep(0.0016 + aa, 0.0004, abs(r - rr)) * seg * step(rr, 0.95));
        }
        float3 diff, spec;
        booth_lights(P, N, V, 0.15, diff, spec);
        float3 lightc = float3(0.75, 0.8, 0.85) + diff * 0.5 + spec * 1.5;
        float3 lit = lightc * (frost * 0.55 + chip * 0.7 + cracks * 0.65 + rings * 0.35) * (1.0 - shade_ * 0.6);
        float a = max(core * 0.97, max(frost * 0.7, max(cracks * 0.6, max(rings * 0.4, chip * 0.7)))) * smoothstep(1.0, 0.9, r);
        lit = lit / (1.0 + lit * 1.4);
        return float4(lit * (1.0 - core) * fade, a * fade);
    } else if (mat == 9) {
        // A CRT's faceplate: thick, slightly tinted glass a centimetre in front of the
        // picture. Sharp reflections of the booth's lights, a Fresnel sheen that grows
        // towards the curved edges, a dim reflection of the room, and smudges and dust
        // that catch the light. extra.z = how docked the camera is (reflections ease off a
        // little so the desktop stays readable).
        float3 diff, spec;
        booth_lights(P, N, V, 0.025, diff, spec);
        float F = 0.04 + 0.96 * pow(1.0 - abs(dot(N, V)), 5.0);
        float smudge = smoothstep(0.45, 0.85, fbm(P * 18.0, 4)) * 0.6 + smoothstep(0.7, 0.95, vnoise(P * 140.0)) * 0.3;
        float dust = step(0.985, hash13(floor(P * 900.0)));
        float3 R = reflect(-V, N);
        float3 room = diff * 0.05 * (0.6 + 0.4 * smoothstep(-0.3, 0.6, R.y));
        float3 col = spec * lerp(0.05, 1.0, F) * (1.0 + smudge * 1.5) + room * (0.5 + F * 3.0);
        col += diff * (smudge * 0.012 + dust * 0.05);
        col *= lerp(1.0, 0.35, pc.extra.z);
        // the TV's GLARE button (extra.w): full, low or no reflections and smudges
        float glare = pc.extra.w;
        col *= glare;
        col += hover_glow(N, V) * pc.extra.x;
        // Over the picture these pixels skip tonemapping (Blend.Screen), so the bright neon
        // in them is rolled off here instead: a highlight on the glass, not a white hole.
        col = col / (1.0 + col * 1.6);
        float a = clamp(0.03 + F * 0.45 + smudge * 0.02, 0.0, 0.7) * lerp(0.15, 1.0, glare);
        return float4(booth_fog(col), a);
    } else if (mat == 7) {
        s = plain(pc.color.rgb * (0.6 + 0.8 * fbm(P * 20.0, 3)), 0.5);
        float agg = step(0.8, vnoise(P * 300.0));
        s.albedo *= 1.0 + agg * 0.6;
        float wet = smoothstep(0.45, 0.6, fbm(P * 2.0, 3));
        s.rough = lerp(0.45, 0.06, wet);
        s.albedo *= lerp(1.0, 0.55, wet);
        s.h = fbm(P * 60.0, 2) * 0.0008;
    } else if (mat == 8) {
        // printed gloss plastic (app tiles): the texture, premultiplied (an icon, a printed
        // name), over the base colour; uv_rect.x makes the print glow a little, so icons
        // read in the dark booth
        float4 t = tex.Sample(samplers[0], v_uv);
        // uv_rect.y dims it (tiles that do not match the launcher's search)
        s = plain((t.rgb + pc.color.rgb * (1.0 - t.a)) * (1.0 - pc.uv_rect.y), lerp(0.14, 0.3, t.a));
        s.emit = t.rgb * pc.uv_rect.x * (1.0 - pc.uv_rect.y);
    } else {
        s = rusty(P, pc.color.rgb, 0.0);
        if (mat == 1) {
            s.albedo *= 0.6;
            s.rough *= 0.75;
            if (N.y > 0.7) s.rough = lerp(s.rough, 0.05, 0.75); // water pooled on top
        }
        edge_wear(s, P, N);
    }
    N = bump(N, P, s.h, 1.0);
    return float4(shade(s, P, N, V) + hover_glow(N, V), 1.0);
}

// ------------------------------------------------------------------ device faces
// Quads in front of a device body; f = position on the face in metres from its lower-left.

float led(float2 f, float2 c, float r, float3 col, float on, inout Surf s) {
    float l = length(f - c);
    if (l > r) return 0.0;
    s.albedo = col * 0.1;
    s.rough = 0.1;
    s.emit += col * on * 6.0 * (1.0 - l / r * 0.5);
    return 1.0;
}

// One of the eight analyzer bands the audio thread measures (audio_eq_data packs two
// 10-bit values per float).
float eq_band(float4 v, int i) {
    float x = v[i / 2];
    return (i % 2 == 0 ? floor(x / 1024.0) : fmod(x, 1024.0)) / 1023.0;
}

Surf device_face(float2 f, float2 sz, int kind, float seed) {
    float t = t_now();
    Surf s = rusty(s_pos(), pc.color.rgb, seed);
    float2 c = sz * 0.5;
    float4 prm = pc.uv_rect;

    if (kind == 1) { // LCD: dark amber glass; faint ghost segments; lit when on
        s = plain(float3(0.03, 0.012, 0.0), 0.05);
        // unlit segments of a 16-character dot-matrix: faint ghosts behind the text
        float2 g = frac(f / float2(0.018, 0.034));
        float2 dots = abs(frac(g * float2(5.0, 7.0)) - 0.5);
        float ghost = step(0.12, g.x) * step(g.x, 0.88) * step(0.1, g.y) * step(g.y, 0.9) * step(max(dots.x, dots.y), 0.3);
        s.emit = float3(1.0, 0.35, 0.04) * (0.012 + 0.025 * ghost) * (0.2 + 0.8 * prm.x);
    } else if (kind == 2) { // BACKLIGHT: a coloured glow fading to the edges
        float r = length((f - c) / c);
        s = plain(float3(0.0), 0.8);
        s.emit = pc.color.rgb * pc.extra.w * smoothstep(1.3, 0.0, r) * 1.6;
    } else if (kind == 3) { // RACK unit: drive bays and LEDs; prm.x = boot progress
        s = plain(float3(0.035, 0.035, 0.04), 0.4);
        for (int i = 0; i < 4; i++) {
            float2 bay = float2(0.07 + float(i) * 0.105, c.y);
            float2 q = abs(f - bay) - float2(0.045, 0.019);
            if (max(q.x, q.y) < 0.0) {
                s = plain(float3(0.015), 0.5);
                if (abs(f.y - bay.y) < 0.003) s.albedo = float3(0.12);
                if (abs(f.x - bay.x - 0.03) < 0.006 && abs(f.y - bay.y) < 0.012) s.albedo = float3(0.25);
            }
        }
        float lx = sz.x - 0.13;
        for (int i = 0; i < 5; i++) {
            float id = seed * 7.0 + float(i);
            float rate = 2.0 + 9.0 * hash13(float3(id, 1.0, seed));
            float on = step(0.45, hash13(float3(id, floor(t * rate), 3.0)));
            on *= step(float(i) / 5.0, prm.x); // booting: LEDs come on left to right
            if (prm.x < 0.999 && prm.x > 0.0) on = max(on * 0.3, step(abs(prm.x * 5.0 - float(i)), 0.5));
            float3 col = i == 0 ? float3(1.0, 0.15, 0.6) : i == 1 ? float3(0.1, 0.9, 1.0) : i == 2 ? float3(0.2, 1.0, 0.35) : float3(1.0, 0.5, 0.1);
            led(f, float2(lx + float(i) * 0.024, c.y), 0.0045, col, on, s);
        }
    } else if (kind == 4) {
        // An analog panel meter (VOLTS, AMPS): aged paper lit from behind, a printed
        // scale (texture alpha: the numbers, the unit and the maker's small print), fine
        // and major ticks, a red zone, a mirror strip against parallax, and a black needle
        // with its shadow, counterweight and pivot cap. prm.x = the needle's level.
        float2 q = f / sz; // 0..1, y up
        float fib = fbm(float3(q * float2(220.0, 46.0), seed), 3);
        float fox = smoothstep(0.7, 0.9, fbm(float3(q * 8.0, seed + 3.0), 3));
        float rimv = smoothstep(0.3, 0.75, length(q - 0.5));
        float3 paper = float3(0.74, 0.63, 0.43) * (0.86 + 0.2 * fib) * (1.0 - 0.3 * rimv) * (1.0 - 0.25 * fox);
        s = plain(paper, 0.55);
        float3 glowc = float3(1.0, 0.6, 0.26) * 0.26 * (1.0 - rimv * 0.6) * (0.85 + 0.3 * fib) * (1.0 - 0.3 * fox);
        float2 pv = (q - float2(0.5, 0.12)) * float2(sz.x / sz.y, 1.0); // from the pivot, in dial heights
        float ang = atan2(pv.x, pv.y);
        float rad = length(pv);
        float R = 0.62;
        float A = 0.72;
        float aa = max(fwidth(rad), 1e-4);
        float inA = smoothstep(A + 0.01, A, abs(ang));
        float tpos = (ang + A) / (2.0 * A);
        // ticks as lines across the arc: distance from the nearest tick, along the arc
        float dmin = abs(frac(tpos * 40.0 + 0.5) - 0.5) / 40.0 * 2.0 * A * rad;
        float dmaj = abs(frac(tpos * 8.0 + 0.5) - 0.5) / 8.0 * 2.0 * A * rad;
        float minor = smoothstep(0.0011 + aa, 0.0011, dmin) * step(R, rad) * step(rad, R + 0.032);
        float major = smoothstep(0.0022 + aa, 0.0022, dmaj) * step(R - 0.012, rad) * step(rad, R + 0.06);
        float arc = smoothstep(0.0022 + aa, 0.0022, abs(rad - R));
        float ink = max(max(minor, major), arc) * inA;
        float red = step(0.78, tpos) * smoothstep(0.012 + aa, 0.012, abs(rad - R - 0.018)) * inA;
        // the mirror strip just inside the scale
        float mirror = smoothstep(0.007 + aa, 0.007, abs(rad - R + 0.03)) * inA;
        float print = tex.Sample(samplers[0], v_uv).a;
        s.albedo = lerp(s.albedo, float3(0.62, 0.64, 0.68), mirror * 0.8);
        s.rough = lerp(s.rough, 0.08, mirror);
        s.albedo = lerp(s.albedo, float3(0.04), max(ink, print));
        s.albedo = lerp(s.albedo, float3(0.62, 0.05, 0.03), red);
        glowc *= 1.0 - max(max(ink, print), red) * 0.85;
        // two screws holding the dial
        for (int k = 0; k < 2; k++) {
            float2 sp = float2(k == 0 ? 0.1 : 0.9, 0.08);
            float2 dp = (q - sp) * float2(sz.x / sz.y, 1.0);
            float sr = length(dp);
            if (sr < 0.028) {
                s.albedo = float3(0.35, 0.34, 0.32) * (0.8 + 0.4 * dp.y / 0.028);
                s.rough = 0.35;
                s.metal = 1.0;
                if (abs(dp.x * 0.7 + dp.y * 0.7) < 0.004) s.albedo = float3(0.05);
                glowc = float3(0);
            }
        }
        // the needle, its shadow on the paper, the counterweight and the pivot cap
        float na = -A + 2.0 * A * clamp(prm.x, 0.0, 1.05);
        float2 nd = float2(sin(na), cos(na));
        float2 nn = float2(nd.y, -nd.x);
        float along = dot(pv, nd);
        float2 sh = pv - float2(0.012, -0.012);
        float shadow = smoothstep(0.006, 0.0, abs(dot(sh, nn))) * step(0.0, dot(sh, nd)) * step(dot(sh, nd), R + 0.05);
        s.albedo *= 1.0 - shadow * 0.35;
        float needle = smoothstep(0.0018 + aa, 0.0018, abs(dot(pv, nn))) * step(-0.08, along) * step(along, R + 0.06);
        float weight = smoothstep(0.022 + aa, 0.022, length(pv + nd * 0.07));
        float cap = smoothstep(0.034 + aa, 0.034, rad);
        float dark = max(max(needle, weight), cap);
        s.albedo = lerp(s.albedo, float3(0.02), dark);
        s.rough = lerp(s.rough, 0.3, dark);
        glowc *= 1.0 - dark;
        s.albedo += float3(0.12) * cap * smoothstep(0.03, 0.0, length(pv - float2(-0.01, 0.012))); // a glint on the cap
        s.emit = glowc;
    } else if (kind == 5) { // BAND scale; prm.x = needle 0..1, prm.y = on
        s = plain(float3(0.05, 0.04, 0.03), 0.2);
        float tk = step(0.8, frac(f.x * 140.0)) * step(abs(f.y - c.y), sz.y * 0.25);
        float big = step(0.9, frac(f.x * 28.0)) * step(abs(f.y - c.y), sz.y * 0.4);
        s.emit = float3(1.0, 0.55, 0.2) * (tk * 0.3 + big * 0.5) * (0.15 + 0.85 * prm.y);
        float nx = 0.02 + prm.x * (sz.x - 0.04);
        if (abs(f.x - nx) < 0.0015) s.emit = float3(1.0, 0.15, 0.05) * 4.0 * (0.2 + 0.8 * prm.y);
    } else if (kind == 6) { // 7-segment readout
        s = plain(float3(0.03, 0.0, 0.0), 0.05);
        float2 g = f / sz;
        float digit = floor(g.x * 5.0);
        float2 dg = frac(float2(g.x * 5.0, g.y));
        float val = hash13(float3(digit, floor(t * 2.0), seed));
        float seg = step(0.2, dg.x) * step(dg.x, 0.8) * step(0.15, dg.y) * step(dg.y, 0.85);
        float hole = step(0.33, dg.x) * step(dg.x, 0.67) * (step(0.27, dg.y) * step(dg.y, 0.45) + step(0.55, dg.y) * step(dg.y, 0.73));
        s.emit = float3(1.0, 0.08, 0.05) * max(seg - hole, 0.0) * (0.35 + 0.65 * step(0.3, val)) * 2.5;
    } else if (kind == 11) { // DISPLAY window (LED, VFD): smoked glass over a grid of faint unlit cells; prm = cell colour, brightness
        s = plain(pc.color.rgb, 0.05);
        float2 g = frac(f / (sz.y * 0.14));
        float cell = step(abs(g.x - 0.5), 0.3) * step(abs(g.y - 0.5), 0.3);
        s.emit = prm.rgb * (0.004 + 0.01 * cell) * prm.w;
    } else if (kind == 7) { // GRILLE: perforated dark metal
        s = plain(float3(0.05, 0.045, 0.045), 0.45);
        float2 hp = frac(f / 0.008) - 0.5;
        float hole = smoothstep(0.32, 0.26, length(hp)) * clamp(1.5 - length(fwidth(f / 0.008)), 0.0, 1.0);
        s.albedo *= 1.0 - hole * 0.9;
        s.h = -hole * 0.0008;
    } else if (kind == 8) { // CASSETTE in its window; prm.x = reel angle
        s = plain(float3(0.06, 0.06, 0.07), 0.25);
        float2 q = f - c;
        // a paper label (the track name is written on it) with a coloured band on top
        float3 band = prm.y > 0.5 ? float3(0.7, 0.15, 0.4) : float3(0.9, 0.45, 0.1);
        if (abs(q.y - sz.y * 0.28) < sz.y * 0.16 && abs(q.x) < sz.x * 0.44) s.albedo = q.y > sz.y * 0.39 ? band : float3(0.45, 0.42, 0.36);
        float2 win = abs(q - float2(0.0, -sz.y * 0.08)) - float2(sz.x * 0.2, sz.y * 0.13);
        if (max(win.x, win.y) < 0.0) { s.albedo = float3(0.02); s.rough = 0.05; s.emit = pc.color.rgb * 0.0; }
        for (int i = 0; i < 2; i++) {
            float2 rc = q - float2((float(i) - 0.5) * sz.x * 0.46, -sz.y * 0.08);
            float rr = length(rc);
            float tape = sz.y * (0.2 + 0.08 * (i == 0 ? sin(prm.x * 0.02) : -sin(prm.x * 0.02)));
            if (rr < tape && max(win.x, win.y) < 0.0) s.albedo = float3(0.09, 0.05, 0.03);
            if (rr < sz.y * 0.11) {
                float spokes = step(0.5, frac(atan2(rc.y, rc.x) * 3.0 / (2.0 * PI) + prm.x));
                s.albedo = lerp(float3(0.9), float3(0.05), spokes * step(sz.y * 0.05, rr));
                s.rough = 0.3;
            }
        }
    } else if (kind == 10) { // VFD: smoked glass over a grid of faint blue-green dots; prm.x = on
        s = plain(float3(0.004, 0.012, 0.012), 0.04);
        float2 g = frac(f / 0.0024);
        float dots = smoothstep(0.34, 0.22, length(g - 0.5));
        s.emit = float3(0.3, 1.0, 0.82) * (0.01 + 0.035 * dots) * prm.x;
    } else if (kind == 12) { // LEVEL display on a tape deck: an 8-band VFD spectrum; prm = bands (audio_eq_data), extra.w = brightness
        s = plain(float3(0.004, 0.010, 0.012), 0.04);
        float lit = pc.extra.w;
        float2 m = float2(0.008, 0.012);                   // margins: left/right, top/bottom
        float2 g = (f - m) / max(sz - 2.0 * m, 1e-4);      // 0..1 inside the margins
        float bands = 8.0, rows = 12.0;
        float bi = floor(g.x * bands);
        float bx = frac(g.x * bands), by = frac(g.y * rows);
        float row = floor(g.y * rows);
        bool inside = g.x >= 0.0 && g.x < 1.0 && g.y >= 0.0 && g.y < 1.0;
        float cell = step(0.18, bx) * step(bx, 0.82) * step(0.22, by) * step(by, 0.86);
        if (inside && cell > 0.0) {
            // the level of this band, with a little flicker the way a real meter jitters
            float level = clamp(eq_band(prm, int(bi)), 0.0, 1.0);
            level *= 0.94 + 0.12 * hash13(float3(bi, floor(t * 30.0), seed));
            bool on = (row + 0.5) / rows < level;
            // segment colour: VFD cyan, amber near the top, red in the last two
            float3 col = row >= rows - 2.0 ? float3(1.0, 0.18, 0.12) : row >= rows - 4.0 ? float3(1.0, 0.62, 0.15) : float3(0.25, 1.0, 0.85);
            s.emit = col * (on ? 1.6 * lit : 0.018 * (0.3 + lit));  // unlit segments still faintly show
        }
        // a hairline scale under the bars
        if (abs(f.y - m.y * 0.5) < 0.0006 && f.x > m.x && f.x < sz.x - m.x) s.emit = float3(0.25, 1.0, 0.85) * 0.12 * (0.3 + lit);
    } else if (kind == 15) {
        // A seven-segment LED clock, HH:MM: prm = (hours, minutes, colon on, power).
        // Each digit's segments are bevelled bars; the ones that are off still show, dimly,
        // behind the smoked red glass, as on a real LED display.
        s = plain(float3(0.035, 0.003, 0.003), 0.06);
        float2 g = f / sz;                       // 0..1, y up
        float on = prm.w;
        int digits[4] = { int(prm.x) / 10, int(prm.x) % 10, int(prm.y) / 10, int(prm.y) % 10 };
        // segment bits a..g: top, top-right, bottom-right, bottom, bottom-left, top-left, middle
        static const int SEGS[10] = { 0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F };
        float cell_w = 0.19, gap = 0.035, colon_w = 0.07;
        float x0 = 0.5 - (cell_w * 4.0 + gap * 2.0 + colon_w) * 0.5;
        float lit = 0.0, ghost = 0.0;
        for (int k = 0; k < 4; k++) {
            float cx = x0 + float(k) * (cell_w + gap) + (k >= 2 ? colon_w - gap : 0.0);
            // the digit's box, slanted a little like real LED digits
            float2 q = float2((g.x - cx) / cell_w, (g.y - 0.15) / 0.7);
            q.x -= (q.y - 0.5) * 0.12;
            if (q.x < -0.05 || q.x > 1.05 || q.y < -0.05 || q.y > 1.05) continue;
            float2 u = q * float2(1.0, 1.75); // segment space: the digit is 1 wide, 1.75 tall
            float t = 0.13; // segment thickness
            float segd[7];
            segd[0] = max(abs(u.x - 0.5) - 0.32, abs(u.y - 1.62));
            segd[1] = max(abs(u.x - 0.88), abs(u.y - 1.25) - 0.3);
            segd[2] = max(abs(u.x - 0.88), abs(u.y - 0.5) - 0.3);
            segd[3] = max(abs(u.x - 0.5) - 0.32, abs(u.y - 0.13));
            segd[4] = max(abs(u.x - 0.12), abs(u.y - 0.5) - 0.3);
            segd[5] = max(abs(u.x - 0.12), abs(u.y - 1.25) - 0.3);
            segd[6] = max(abs(u.x - 0.5) - 0.32, abs(u.y - 0.875));
            int bits = SEGS[clamp(digits[k], 0, 9)];
            for (int sgi = 0; sgi < 7; sgi++) {
                float d = segd[sgi] - t * 0.5;
                float aa = fwidth(d) + 1e-4;
                float m = smoothstep(aa, -aa, d);
                if (((bits >> sgi) & 1) != 0) lit = max(lit, m);
                else ghost = max(ghost, m);
            }
        }
        // the colon
        float ccx = x0 + 2.0 * cell_w + gap + colon_w * 0.5 - 0.01;
        for (int k = 0; k < 2; k++) {
            float2 d = (g - float2(ccx, k == 0 ? 0.36 : 0.64)) * float2(sz.x / sz.y, 1.0);
            float m = smoothstep(0.065, 0.045, length(d));
            if (prm.z > 0.5) lit = max(lit, m); else ghost = max(ghost, m);
        }
        float3 red = float3(1.0, 0.07, 0.03);
        s.emit = red * (lit * 3.2 * on + ghost * 0.06 * (0.3 + on));
        s.albedo = lerp(s.albedo, float3(0.08, 0.01, 0.01), ghost * 0.5);
    } else if (kind == 9) { // VENT slots
        s = plain(pc.color.rgb * 0.8, 0.5);
        float slot_ = frac(f.y / 0.016);
        float inside = step(0.02, f.x) * step(f.x, sz.x - 0.02);
        if (slot_ > 0.55 && inside > 0.5) { s.albedo = float3(0.005); s.h = -0.003; }
        else s.h = (slot_ - 0.27) * 0.002;
    }
    return s;
}

float4 device_fx() {
    float3 P = s_pos();
    float3 N = s_nrm();
    float3 V = normalize(s_eye() - P);
    float2 sz = obj_size().xy;
    float2 f = float2(v_uv.x, 1.0 - v_uv.y) * sz;
    Surf s = device_face(f, sz, int(pc.extra.y + 0.5), pc.extra.z);
    N = bump(N, P, s.h, 1.0);
    return float4(shade(s, P, N, V), 1.0);
}

// ------------------------------------------------------------------ emissive

float4 neon_fx() {
    float3 P = s_pos();
    float3 N = s_nrm();
    float3 V = normalize(s_eye() - P);
    float3 c = pc.color.rgb * pc.params.z;
    float peak = max(c.r, max(c.g, c.b));
    float core = pow(abs(dot(N, V)), 2.0);
    float3 col = lerp(c, float3(peak) * 0.85, core * 0.5);
    col += hover_glow(N, V) * 2.0;
    return float4(booth_fog(col), 1.0);
}

// Emissive text: 0 CRT phosphor (scanlines), 1 neon sign, 2 LCD segments. Additive.
float4 screen_text_fx() {
    float cov = tex.Sample(samplers[0], v_uv).a;
    float3 c = pc.color.rgb * pc.params.z;
    int mode = int(pc.extra.y + 0.5);
    if (mode == 0) {
        c *= 0.7 + 0.3 * sin(v_uv.y * pc.extra.z * 2.0 * PI);
    } else if (mode == 1) {
        float peak = max(c.r, max(c.g, c.b));
        c = lerp(c, float3(peak) * 0.9, smoothstep(0.7, 1.0, cov) * 0.35);
    } else {
        c *= 0.85 + 0.15 * step(0.5, frac(v_uv.y * pc.extra.z));
    }
    float d = length(v_world - frame.camera_pos.xyz);
    return float4(c * cov * exp(-d * frame.world.y), 0.0);
}

// ------------------------------------------------------------------ CRT screens

float3 crt_sunset(float2 q, float asp, float t) {
    float hz = 0.36;
    float3 col;
    if (q.y > hz) {
        float k = (q.y - hz) / (1.0 - hz);
        col = lerp(float3(1.0, 0.22, 0.5), float3(0.06, 0.01, 0.16), pow(k, 0.55));
        col += float3(1.0) * step(0.997, hash13(float3(floor(q * float2(asp, 1.0) * 120.0), 5.0))) * k;
        float2 d = float2((q.x - 0.5) * asp, q.y - (hz + 0.2));
        float r = length(d);
        float sr = 0.21;
        float sk = clamp((q.y - (hz + 0.2 - sr)) / (2.0 * sr), 0.0, 1.0);
        float gap = sk < 0.55 ? step(frac(q.y * 26.0 - t * 0.4), (0.55 - sk) * 1.1) : 0.0;
        if (r < sr && gap < 0.5) col = lerp(float3(1.0, 0.12, 0.55), float3(1.0, 0.85, 0.25), sk) * 1.4;
        col += float3(1.0, 0.25, 0.6) * exp(-max(r - sr, 0.0) * 9.0) * 0.35;
        // wireframe mountains
        float x = q.x * asp;
        float ridge = hz + 0.02 + 0.13 * max(0.0, 1.0 - abs(q.x - 0.15) * 4.5) + 0.09 * max(0.0, 1.0 - abs(q.x - 0.32) * 5.0)
                    + 0.12 * max(0.0, 1.0 - abs(q.x - 0.82) * 4.0) + 0.07 * max(0.0, 1.0 - abs(q.x - 0.68) * 6.0)
                    + 0.015 * sin(x * 40.0);
        if (q.y < ridge) {
            col = float3(0.04, 0.0, 0.1);
            float edge = smoothstep(0.006, 0.0, ridge - q.y);
            float facets = gridline(q.x * 30.0 + (ridge - q.y) * 20.0, 0.5) * 0.5 + gridline(q.x * 30.0 - (ridge - q.y) * 20.0, 0.5) * 0.5;
            col += float3(0.2, 0.9, 1.0) * max(edge, facets * smoothstep(hz, ridge, q.y) * 0.6);
        }
    } else {
        float k = (hz - q.y) / hz;
        float z = 1.0 / (k + 0.03);
        float gx = (q.x - 0.5) * asp * z * 0.9;
        float gz = z * 0.5 + t * 1.2;
        float g = max(gridline(gx, 0.6), gridline(gz, 0.6));
        col = float3(0.05, 0.0, 0.09) + float3(1.0, 0.15, 0.75) * g * (0.35 + 0.65 * k);
        col += float3(1.0, 0.2, 0.6) * exp(-k * 14.0) * 0.6;
    }
    return col;
}

float3 crt_code(float2 q, float asp, float t) {
    float rows = 26.0;
    float y = q.y * rows + t * 1.6;
    float row = floor(y);
    float len = 0.15 + 0.7 * hash13(float3(row, 1.0, 9.0));
    float indent = floor(hash13(float3(row, 2.0, 9.0)) * 4.0) * 0.035;
    float cols = 64.0 * asp;
    float2 cell = float2(q.x * cols, frac(y));
    float cx = floor(cell.x);
    float2 gp = float2(frac(cell.x), cell.y);
    float2 pix = floor(gp * float2(4.0, 6.0));
    float bit = step(0.45, hash13(float3(cx * 7.0 + pix.x, row * 13.0 + pix.y, 3.0)));
    bit *= step(0.5, pix.x) * step(pix.x, 2.5) * step(0.5, pix.y) * step(pix.y, 4.5);
    float inside = step(indent, q.x) * step(q.x, indent + len) * step(0.06, hash13(float3(cx, row, 8.0)));
    float kw = step(0.85, hash13(float3(floor(cx / 6.0), row, 4.0)));
    float3 ink = lerp(float3(0.3, 1.0, 0.85), float3(1.0, 0.3, 0.75), kw);
    float3 col = float3(0.01, 0.03, 0.035) + ink * bit * inside;
    // the newest line has a blinking cursor
    float last = floor(t * 1.6) + 1.0;
    if (row == last) col += float3(0.3, 1.0, 0.85) * step(0.5, frac(t * 2.0)) * step(abs(q.x - indent - 0.03), 0.012) * step(0.15, frac(y)) * step(frac(y), 0.85);
    return col;
}

float3 crt_city(float2 q, float asp, float t) {
    float3 col = lerp(float3(0.9, 0.2, 0.55), float3(0.1, 0.02, 0.2), pow(q.y, 0.7));
    float2 m = float2((q.x - 0.72) * asp, q.y - 0.74);
    col = lerp(col, float3(1.0, 0.85, 0.9), smoothstep(0.1, 0.095, length(m)));
    float x = q.x * asp;
    float far = 0.35 + 0.25 * hash13(float3(floor(x * 14.0), 1.0, 2.0));
    if (q.y < far) col = float3(0.18, 0.04, 0.25);
    float near = 0.2 + 0.4 * hash13(float3(floor(x * 7.0), 3.0, 2.0));
    if (q.y < near) {
        col = float3(0.02, 0.0, 0.04);
        float2 w = float2(x * 7.0 * 5.0, q.y * 60.0);
        float lit = step(0.6, hash13(float3(floor(w), 7.0))) * step(0.25, frac(w.x)) * step(0.3, frac(w.y));
        col += lerp(float3(1.0, 0.7, 0.3), float3(0.3, 0.9, 1.0), step(0.5, hash13(float3(floor(w), 2.0)))) * lit * 0.8;
        if (abs(q.y - near + 0.03) < 0.012 && hash13(float3(floor(x * 7.0), 5.0, 1.0)) > 0.6) col = float3(1.0, 0.2, 0.7) * 1.5;
    }
    float rain = step(0.985, hash13(float3(floor(float2(q.x * 90.0 + q.y * 12.0, q.y * 6.0 + t * 9.0 + floor(q.x * 90.0) * 0.37)), 6.0)));
    return col + float3(0.5, 0.6, 0.9) * rain * 0.4;
}

// An input with nothing plugged in: colour bars, a castellated strip and a drifting
// "NO SIGNAL" band of noise rolling down the picture.
float3 crt_bars(float2 q, float asp, float t) {
    static const float3 BARS[7] = {
        float3(0.75, 0.75, 0.75), float3(0.75, 0.75, 0.0), float3(0.0, 0.75, 0.75), float3(0.0, 0.75, 0.0),
        float3(0.75, 0.0, 0.75), float3(0.75, 0.0, 0.0), float3(0.0, 0.0, 0.75),
    };
    int i = min(int(q.x * 7.0), 6);
    float3 col = BARS[i];
    if (q.y < 0.3) {
        // the strip under the bars: reversed blues, then a black/white pluge
        float3 rev[7] = { BARS[6], float3(0.08), BARS[4], float3(0.08), BARS[2], float3(0.08), BARS[0] };
        col = q.y > 0.22 ? rev[i] : (q.x < 0.18 ? float3(0.0, 0.13, 0.3) : q.x < 0.36 ? float3(0.9) : q.x < 0.54 ? float3(0.2, 0.0, 0.4) : float3(0.03));
    }
    float band = frac(t * 0.07);
    float d = abs(q.y - (1.0 - band));
    float noise = hash13(float3(floor(q * float2(160.0 * asp, 90.0)), floor(t * 24.0)));
    col = lerp(col, float3(noise * 0.8), smoothstep(0.05, 0.0, d) * 0.85);
    return col * 0.8;
}

float3 crt_cctv(float2 q, float asp, float t) {
    float2 p = float2((q.x - 0.5) * asp, q.y - 0.45);
    float persp = abs(p.x) / max(abs(p.y) + 0.05, 0.05);
    float shade_ = p.y < 0.0 ? 0.25 + 0.2 * gridline(1.0 / (-p.y + 0.05) * 0.8 + t * 0.0, 0.5) : 0.15;
    shade_ += 0.25 * smoothstep(0.6, 1.4, persp) * 0.6;
    float2 walker = float2(sin(t * 0.2) * 0.25, -0.05);
    shade_ -= 0.25 * smoothstep(0.05, 0.03, length((p - walker) * float2(2.4, 0.9)));
    shade_ += (hash13(float3(floor(q * float2(220.0, 160.0)), floor(t * 24.0))) - 0.5) * 0.18;
    shade_ *= 0.85 + 0.15 * sin(q.y * 9.0 - t * 2.0);
    float3 col = float3(0.55, 1.0, 0.7) * max(shade_, 0.0);
    if (length((q - float2(0.07, 0.9)) * float2(asp, 1.0)) < 0.025 && frac(t) < 0.5) col = float3(1.0, 0.05, 0.05) * 1.5;
    return col;
}

float3 crt_radar(float2 q, float asp, float t) {
    float2 p = float2((q.x - 0.5) * asp, q.y - 0.5) / 0.46;
    float r = length(p);
    float3 green = float3(0.2, 1.0, 0.55);
    float3 col = float3(0.0, 0.035, 0.02);
    if (r > 1.0) return col * 0.5;
    col += green * 0.35 * (gridline(r * 4.0, 0.4) + gridline(p.x * 4.0, 0.3) * step(abs(p.y), 1.0) * 0.4 + gridline(p.y * 4.0, 0.3) * 0.4);
    float a = atan2(p.y, p.x);
    float sweep = gmod(t * 1.3, 2.0 * PI) - PI;
    float diff = gmod(sweep - a + 2.0 * PI, 2.0 * PI);
    col += green * exp(-diff * 2.2) * 0.8 * step(0.0, 1.0 - r);
    for (int i = 0; i < 6; i++) {
        float2 b = (float2(hash13(float3(float(i), 1.0, 4.0)), hash13(float3(float(i), 2.0, 4.0))) * 2.0 - 1.0) * 0.8;
        float ba = atan2(b.y, b.x);
        float since = gmod(sweep - ba + 2.0 * PI, 2.0 * PI);
        col += float3(1.0, 0.9, 0.4) * smoothstep(0.035, 0.0, length(p - b)) * exp(-since * 0.8) * 2.0;
    }
    return col;
}

float3 crt_static(float2 q, float asp, float t) {
    float n = hash13(float3(floor(q * float2(300.0 * asp, 220.0)), floor(t * 30.0)));
    float3 col = float3(n) * 0.55;
    float band = step(0.9, hash13(float3(floor(q.y * 40.0), floor(t * 8.0), 2.0)));
    col = lerp(col, float3(1.0, 0.2, 0.8) * n, band * 0.8);
    col = lerp(col, float3(0.2, 0.9, 1.0) * n, step(0.95, hash13(float3(floor(q.y * 70.0), floor(t * 5.0), 9.0))) * 0.8);
    col *= 0.75 + 0.25 * smoothstep(0.0, 0.1, abs(frac(q.y * 0.5 - t * 0.3) - 0.5));
    return col;
}

float3 crt_stats(float2 q, float asp, float t) {
    float3 col = float3(0.01, 0.03, 0.05);
    for (int i = 0; i < 4; i++) {
        float y = 0.78 - float(i) * 0.2;
        float lv = clamp(pc.color[i], 0.02, 1.0); // live: cpu, ram, temperature, network
        float2 b = q - float2(0.38, y);
        if (abs(b.y) < 0.045 && b.x > 0.0 && b.x < 0.55) {
            float seg = step(0.2, frac(b.x * 30.0));
            col += lerp(float3(0.1, 0.8, 1.0), float3(1.0, 0.25, 0.7), smoothstep(0.5, 0.95, b.x / 0.55)) * (step(b.x / 0.55, lv) * seg * 0.9 + 0.08);
        }
    }
    return col;
}

float3 crt_scope(float2 q, float asp, float t) {
    float3 col = float3(0.0, 0.03, 0.02) + float3(0.1, 0.4, 0.2) * 0.35 * (gridline(q.x * 10.0, 0.3) + gridline(q.y * 8.0, 0.3));
    float x = q.x * 6.0;
    float y = 0.5 + 0.22 * sin(x * 3.0 + t * 3.0) * sin(x * 0.7 - t * 0.8) + 0.03 * sin(x * 31.0 + t * 9.0);
    float d = abs(q.y - y) / max(length(float2(ddx(q.y - y), ddy(q.y - y))), 1e-4);
    col += float3(0.3, 1.0, 0.5) * (smoothstep(2.5, 0.0, d) + exp(-abs(q.y - y) * 60.0) * 0.3);
    return col;
}

// uv_rect = (screen width, height in m, focus, content dim); extra.x = power (1 on; while
// switching off the picture squeezes to a line, then a dot); extra.y = style (+16 when a
// window covers the screen); extra.z = glitch; extra.w = brightness; color = live data.
float4 monitor_fx() {
    float t = t_now();
    float2 size = pc.uv_rect.xy;
    float asp = size.x / size.y;
    float2 p = v_uv;
    float2 c = p * 2.0 - 1.0;
    float corner = sd_round_box((p - 0.5) * size, size * 0.5, size.y * 0.02); // the opening's corner (tiling.odin screen_corner)
    float mask = clamp(0.5 - corner / max(fwidth(corner), 1e-5), 0.0, 1.0);
    // Seen from afar the glass has its own scanlines. Docked (focus 1) the CRT pass draws
    // those for the whole picture, so they fade out here. (The curve is the glass mesh's.)
    float docked = pc.uv_rect.z;
    float2 pp = p;
    float glitch = pc.extra.z;
    if (glitch > 0.0) pp.x += (hash13(float3(floor(pp.y * 24.0), floor(t * 30.0), 1.0)) - 0.5) * 0.12 * glitch;

    float power = pc.extra.x;
    float sx = clamp(power / 0.45, 0.004, 1.0);
    float sy = clamp((power - 0.45) / 0.55, 0.004, 1.0);
    float2 sq = (pp - 0.5) / float2(sx, sy) + 0.5;
    float inside = step(0.0, sq.x) * step(sq.x, 1.0) * step(0.0, sq.y) * step(sq.y, 1.0);
    float2 q = float2(sq.x, 1.0 - sq.y);

    int code = int(pc.extra.y + 0.5);
    bool has_window = code >= 16;
    int style = code % 16;
    float3 col;
    {
        if (style == 0)      col = crt_sunset(q, asp, t);
        else if (style == 1) col = crt_code(q, asp, t);
        else if (style == 2) col = crt_city(q, asp, t);
        else if (style == 3) col = crt_bars(q, asp, t);
        else if (style == 4) col = crt_cctv(q, asp, t);
        else if (style == 5) col = crt_radar(q, asp, t);
        else if (style == 6) col = crt_static(q, asp, t);
        else if (style == 7) col = crt_stats(q, asp, t);
        else                 col = crt_scope(q, asp, t);
        col *= lerp(1.0, 0.2, pc.uv_rect.w);
        if (has_window) col *= 0.05; // behind tiled windows: the tube, barely lit
        col *= lerp(0.72 + 0.28 * sin(pp.y * 240.0 * 2.0 * PI), 1.0, docked);
        col *= 0.96 + 0.04 * sin(t * 110.0);
    }
    // the collapsing picture burns brighter as it shrinks; then only a fading dot remains
    if (power < 0.999) {
        float squeeze = (1.0 - sx * sy);
        col = lerp(col, float3(0.9, 0.95, 1.0) * 2.0, squeeze * 0.8) * inside;
        col += float3(0.8, 0.9, 1.0) * smoothstep(0.03, 0.0, length((pp - 0.5) * float2(asp, 1.0))) * smoothstep(0.0, 0.1, power) * (1.0 - sx) * 3.0;
    }
    col *= smoothstep(1.5, 0.55, length(c * float2(0.85, 1.0)));
    col *= 1.6 * pc.extra.w;
    // glass: a faint reflection of the street and a soft highlight across the curve
    // glass reflections; a screen with windows on it keeps its glass dark behind them
    float glare = has_window ? 0.1 : 1.0;
    col += (float3(0.03, 0.02, 0.05) * smoothstep(0.4, -0.6, c.y) + float3(0.018) * smoothstep(0.35, 0.0, abs(c.x * 0.4 + c.y * 0.9 - 0.75))) * glare;
    float3 N = s_nrm();
    float3 V = normalize(s_eye() - s_pos());
    float3 diff, spec;
    booth_lights(s_pos(), N, V, 0.06, diff, spec);
    col += spec * (0.04 + 0.5 * pow(1.0 - max(dot(N, V), 0.0), 5.0)) * glare;
    col = lerp(float3(0.004), col, mask);
    float d = length(v_world - frame.camera_pos.xyz);
    return float4(col * exp(-d * frame.world.y * 0.6), 1.0);
}

// ------------------------------------------------------------------ street, buildings, sky

float4 floor_fx() {
    float t = t_now();
    float3 P = v_world;
    float3 V = normalize(frame.camera_pos.xyz - P);
    float2 xz = P.xz;
    float2 sl = xz / float2(0.9, 0.6);
    sl.x += 0.5 * gmod(floor(sl.y), 2.0);
    float2 fs = frac(sl);
    float2 id = floor(sl);
    float grout = min(min(fs.x, 1.0 - fs.x) * 0.9, min(fs.y, 1.0 - fs.y) * 0.6);
    float g = smoothstep(0.004, 0.012, grout);
    float n = fbm(float3(xz * 3.0, 0.0), 4);
    float big = fbm(float3(xz * 0.32, 3.0), 4);
    float puddle = smoothstep(0.40, 0.50, big + (1.0 - g) * 0.06 + (n - 0.5) * 0.08);

    Surf s;
    s.albedo = float3(0.045, 0.040, 0.048) * (0.65 + 0.7 * n) * lerp(0.75, 1.15, hash13(float3(id, 1.0)));
    s.albedo *= lerp(0.5, 1.0, g);
    s.rough = lerp(0.30, 0.02, puddle);
    s.metal = 0.0;
    s.emit = float3(0);
    float h = (1.0 - g) * -0.004 + n * 0.0015 * (1.0 - puddle);

    // ---- wear and street furniture (where it is, in metres: xz) ----
    float fpx = length(fwidth(xz));
    float near = clamp(1.6 - fpx * 90.0, 0.0, 1.0); // fine detail fades out with distance
    // dirt and a little moss in the joints
    s.albedo = lerp(s.albedo, float3(0.03, 0.04, 0.025), (1.0 - g) * 0.6);
    // a crack across some slabs, wandering
    if (hash13(float3(id, 11.0)) > 0.55) {
        float ca = hash13(float3(id, 12.0)) * PI;
        float2 cdir = float2(cos(ca), sin(ca));
        float2 lp = (fs - 0.5) * float2(0.9, 0.6);
        float cd = abs(dot(lp, float2(-cdir.y, cdir.x)) + (vnoise(float3(xz * 22.0, id.x)) - 0.5) * 0.05);
        float crack = smoothstep(0.006, 0.0015, cd) * step(abs(dot(lp, cdir)), 0.25 + 0.2 * hash13(float3(id, 13.0)));
        s.albedo *= 1.0 - crack * 0.7;
        h -= crack * 0.002;
        puddle = max(puddle, crack * 0.5);
    }
    // chipped slab corners
    float2 cm = min(fs, 1.0 - fs) * float2(0.9, 0.6);
    float chip = smoothstep(0.06, 0.035, length(cm) + (vnoise(float3(xz * 30.0, 4.0)) - 0.5) * 0.03);
    s.albedo *= 1.0 - chip * 0.45;
    h -= chip * 0.003;
    // oil stains: dark, and a thin rainbow film when wet
    float oil = smoothstep(0.66, 0.74, fbm(float3(xz * 0.8, 21.0), 3) + (n - 0.5) * 0.1);
    s.albedo *= 1.0 - oil * 0.5;
    // the worn yellow line along the booth's front, and the gutter grate at its foot
    float din0 = 7.5 - length(P.xz - float2(0.0, 7.5));
    float alo0 = abs(atan2(P.x, 7.5 - P.z)) * 7.5;
    float lineband = smoothstep(0.05, 0.04, abs(din0 - 1.32)) * smoothstep(2.55, 2.35, alo0);
    float paintwear = smoothstep(0.3, 0.55, fbm(float3(xz * 6.0, 8.0), 3) + vnoise(float3(xz * 40.0, 2.0)) * 0.15 * near);
    float yellow = lineband * paintwear * g;
    s.albedo = lerp(s.albedo, float3(0.42, 0.30, 0.04), yellow * 0.85);
    puddle *= 1.0 - yellow * 0.6;
    float metal_mask = 0.0;
    {
        float2 gl = float2(P.x, din0 - 0.98); // the grate: 0.7 m along the front, 0.16 m deep
        if (abs(gl.x) < 0.37 && abs(gl.y) < 0.09) {
            bool frame_ = abs(gl.x) > 0.35 || abs(gl.y) > 0.07;
            float slot = step(0.45, frac(gl.x / 0.028));
            s.albedo = frame_ ? float3(0.07, 0.065, 0.06) : lerp(float3(0.004), float3(0.06, 0.055, 0.05), slot);
            s.rough = 0.35;
            h = frame_ ? 0.001 : (slot > 0.5 ? 0.0 : -0.01);
            metal_mask = frame_ || slot > 0.5 ? 1.0 : 0.6;
        }
    }
    {
        float2 mp = xz - float2(1.15, 2.45); // the manhole cover
        float md = length(mp);
        if (md < 0.34) {
            float2 rp = float2(mp.x * 0.8 - mp.y * 0.6, mp.x * 0.6 + mp.y * 0.8) / 0.045;
            float2 cell = abs(frac(rp) - 0.5);
            float stud = step(max(cell.x, cell.y), 0.22);
            float rim = smoothstep(0.3, 0.305, md) * smoothstep(0.335, 0.33, md);
            float gap = smoothstep(0.29, 0.295, md) * smoothstep(0.305, 0.30, md);
            float rust = smoothstep(0.5, 0.75, fbm(float3(mp * 9.0, 3.0), 3));
            s.albedo = lerp(float3(0.06, 0.056, 0.05), float3(0.16, 0.07, 0.03), rust);
            s.albedo *= lerp(0.75, 1.15, stud) * (1.0 - gap * 0.9);
            s.rough = lerp(0.3, 0.7, rust);
            h = stud * 0.0015 + rim * 0.003 - gap * 0.006;
            puddle *= (1.0 - stud) * 0.6;
            metal_mask = 1.0 - gap;
        }
    }
    // bits of litter: a cigarette end, a scrap of paper
    float2 lc = floor(xz * 9.0);
    if (hash13(float3(lc, 31.0)) > 0.982 && near > 0.0) {
        float2 lf = frac(xz * 9.0) - 0.5;
        float la = hash13(float3(lc, 32.0)) * PI;
        float2 lr = float2(dot(lf, float2(cos(la), sin(la))), dot(lf, float2(-sin(la), cos(la))));
        float paper = step(abs(lr.x), 0.12) * step(abs(lr.y), 0.08);
        s.albedo = lerp(s.albedo, float3(0.32, 0.30, 0.26), paper * near);
        s.rough = lerp(s.rough, 0.8, paper);
        puddle *= 1.0 - paper;
    }

    // Rain ripples: each 0.3 m cell holds a ring that expands and fades, on its own clock.
    float rip = 0.0;
    for (int k = 0; k < 2; k++) {
        float2 cs = xz / 0.3 + float(k) * 0.5;
        float2 cid = floor(cs);
        float2 cp = cid + 0.2 + 0.6 * float2(hash13(float3(cid, 3.0 + float(k))), hash13(float3(cid, 5.0 + float(k))));
        float ph = frac(t * (0.7 + 0.5 * hash13(float3(cid, 7.0))) + hash13(float3(cid, 9.0)));
        float r = length(cs - cp) * 0.3;
        float rad = ph * 0.09;
        rip += sin((r - rad) * 260.0) * exp(-abs(r - rad) * 120.0) * (1.0 - ph);
    }
    rip *= frame.booth.x;
    h += rip * 0.0004 * (0.3 + puddle);
    // contact shadow where the booth meets the street (the booth's footprint is a band
    // along a circle of radius 7.5 centred in front of it)
    float rr = length(P.xz - float2(0.0, 7.5));
    float depth_in = 7.5 - rr;                   // distance in front of the back wall
    float along = abs(atan2(P.x, 7.5 - P.z)) * 7.5;
    float out_front = max(depth_in - 0.82, 0.0);
    float contact = exp(-out_front / 0.22) * smoothstep(2.9, 2.4, along) * step(-0.3, depth_in);

    float3 N = bump(float3(0, 1, 0), P, h, 1.0);
    float3 diff, spec;
    booth_lights(P, N, V, s.rough, diff, spec);
    float nv = max(dot(N, V), 0.0);
    float F = 0.03 + 0.97 * pow(1.0 - nv, 5.0);
    float refl = lerp(0.35, 0.95, puddle) * lerp(0.55, 1.0, F) * (0.9 + 0.1 * rip);
    float3 col = s.albedo * (diff + booth_ambient(N)) * (1.0 - refl) * (1.0 - contact * 0.7) + spec * lerp(0.04, 0.02, puddle) * lerp(1.0, 0.4, puddle);
    float d = length(v_world - frame.camera_pos.xyz);
    float fog = 1.0 - exp(-d * frame.world.y);
    // The planar reflection (rendered mirrored, half resolution) seen through the wet
    // street: ripples distort it, rougher (drier) patches blur it.
    float2 suv = frag_coord.xy / frame.params.yz;
    float2 wob = (N.xz) * 0.35 + float2(0.0, (n - 0.5) * 0.004);
    float blur = lerp(0.012, 0.0025, puddle);
    float3 rc = float3(0);
    rc += tex.Sample(samplers[0], suv + wob).rgb * 0.36;
    rc += tex.Sample(samplers[0], suv + wob + float2(blur, blur * 2.0)).rgb * 0.16;
    rc += tex.Sample(samplers[0], suv + wob + float2(-blur, blur * 2.0)).rgb * 0.16;
    rc += tex.Sample(samplers[0], suv + wob + float2(blur * 0.5, -blur * 3.0)).rgb * 0.16;
    rc += tex.Sample(samplers[0], suv + wob + float2(-blur * 0.5, blur * 4.5)).rgb * 0.16;
    col += rc * refl * (1.0 - contact * 0.5) * (1.0 - metal_mask * 0.5);
    // the oil's thin film: a faint rainbow in the reflection, shifting with the view
    float film = oil * puddle * near;
    float3 rainbow = 0.5 + 0.5 * cos(2.0 * PI * (n * 2.5 + F * 3.0 + float3(0.0, 0.33, 0.67)));
    col += rainbow * film * (0.04 + length(rc) * 0.25);
    col = lerp(col, float3(0.030, 0.016, 0.042), fog);
    return float4(col, 1.0);
}

float4 facade_fx() {
    float3 P = s_pos();
    float3 N = s_nrm();
    float3 V = normalize(s_eye() - P);
    float3 side = normalize(float3(-N.z, 0.0, N.x) + 1e-5);
    float2 f = float2(dot(P, side), P.y);
    float seed = pc.extra.z;
    float2 cell_size = float2(1.3, 3.0);
    float2 cell = floor(f / cell_size);
    float2 cf = frac(f / cell_size) * cell_size;
    Surf s = rusty(P * 0.5, float3(0.06, 0.055, 0.065), seed);
    s.rough = lerp(s.rough, 0.3, 0.5);
    // bricks
    float2 b = f / float2(0.24, 0.075);
    b.x += 0.5 * gmod(floor(b.y), 2.0);
    float2 bf = abs(frac(b) - 0.5);
    float mortar = smoothstep(0.42, 0.48, max(bf.x * 1.0, bf.y));
    s.albedo *= lerp(1.0, 0.55, mortar) * (0.85 + 0.3 * hash13(float3(floor(b), seed)));
    s.h -= mortar * 0.003;
    bool upper = f.y > 3.4;
    float2 wq = abs(cf - float2(0.65, 1.6)) - float2(0.32, 0.55);
    float wd = max(wq.x, wq.y);
    if (upper && wd < 0.0) {
        float lit = hash13(float3(cell, seed + 4.0));
        float3 wcol = lit < 0.5 ? float3(1.0, 0.55, 0.25) : lit < 0.75 ? float3(0.25, 0.8, 1.0) : float3(1.0, 0.2, 0.7);
        float on = step(0.7, hash13(float3(cell, seed + 9.0)));
        float blinds = 0.65 + 0.35 * step(0.3, frac(cf.y * 14.0));
        s.albedo = float3(0.01);
        s.rough = 0.08;
        s.emit = wcol * on * blinds * (0.12 + 0.4 * hash13(float3(cell, seed + 2.0)));
        if (abs(cf.x - 0.65) < 0.015 || abs(cf.y - 1.8) < 0.015) { s.emit *= 0.1; s.albedo = float3(0.03); }
    } else if (upper && wd < 0.05) {
        s.albedo *= 0.4;
        s.h -= 0.01;
    } else if (!upper && f.y < 2.8) {
        // ground floor: corrugated roller shutters
        float sh = sin(f.y * 110.0);
        s.albedo = float3(0.07, 0.065, 0.07) * (0.7 + 0.3 * sh) * (0.6 + 0.6 * fbm(float3(f * 1.5, seed), 3));
        s.h += sh * 0.0015;
        s.rough = 0.45;
    }
    N = bump(N, P, s.h, 1.0);
    return float4(shade(s, P, N, V), 1.0);
}

float3 booth_sky(float3 d) {
    float t = t_now();
    float h = d.y;
    float3 col = lerp(float3(0.10, 0.03, 0.12), float3(0.006, 0.006, 0.016), smoothstep(-0.05, 0.55, h));
    float2 uv = d.xz / max(h + 0.15, 0.05);
    float c = fbm(float3(uv * 0.9 + float2(t * 0.012, 0.0), t * 0.015), 5);
    col += float3(0.12, 0.045, 0.16) * smoothstep(0.38, 0.8, c) * smoothstep(-0.05, 0.25, h);
    col += float3(0.6, 0.65, 1.0) * frame.world.w * (0.25 + c) * smoothstep(-0.1, 0.5, h);
    if (h < 0.0) col = lerp(col, float3(0.02, 0.008, 0.025), smoothstep(0.0, -0.1, h));
    return col;
}
