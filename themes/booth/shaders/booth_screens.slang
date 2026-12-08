// What glows: neon, emissive text, and the CRTs' idle pictures (sunset, code, city, radar...).
// Part of the booth theme's materials (booth.slang).
import common;
import noise;
import fragment;
import booth_lighting;
import booth_materials;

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
