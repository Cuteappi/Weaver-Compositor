// Shading space (mirrored reflections), bump mapping, the booth's lights, fog, and shading a surface.
// Part of the booth theme's materials (booth.slang).
import common;
import noise;
import fragment;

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
