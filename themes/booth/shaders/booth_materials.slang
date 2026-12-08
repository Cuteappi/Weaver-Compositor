// The booth's materials: rusted paint, paper, plain plastics, metals, glass, the TV faceplate,
// bullet holes (metal_fx).
// Part of the booth theme's materials (booth.slang).
import common;
import noise;
import fragment;
import booth_lighting;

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
