// Device faces: the fronts of the rack units, speakers, decks and panels (device_fx).
// Part of the booth theme's materials (booth.slang).
import common;
import noise;
import fragment;
import booth_lighting;
import booth_materials;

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
