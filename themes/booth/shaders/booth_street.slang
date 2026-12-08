// The wet street, the buildings across the alley, and the sky.
// Part of the booth theme's materials (booth.slang).
import common;
import noise;
import fragment;
import booth_lighting;
import booth_materials;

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
