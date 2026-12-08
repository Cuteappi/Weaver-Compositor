// Hashes and value noise, shared by the scene materials.
import common;
// Integer hashes. Lattice corners are integers, so hashing their exact integer value
// guarantees neighbouring cells agree on every shared corner. (A float hash such as
// frac(p * 0.1031) can disagree by an ulp after the compiler reassociates the maths,
// which shows up as hard straight seams along lattice planes.)
uint hash_u(uint3 q) {
    q = q * uint3(1597334673u, 3812015801u, 2798796415u);
    uint n = (q.x ^ q.y ^ q.z) * 1597334673u;
    n ^= n >> 16;
    n *= 0x7feb352du;
    n ^= n >> 15;
    return n;
}

float hash13(float3 p) {
    return float(hash_u(uint3(int3(floor(p + 0.5))))) * (1.0 / 4294967295.0);
}

float3 hash33(float3 p) {
    uint3 q = uint3(int3(floor(p + 0.5)));
    return float3(hash_u(q), hash_u(q + uint3(101u, 0u, 0u)), hash_u(q + uint3(0u, 211u, 0u))) * (1.0 / 4294967295.0);
}

// Value noise: hash values at the integer lattice points, blended with a smoothstep curve.
// The lattice is baked into noise_tex (render_draw.odin noise_texture_create, the same hash),
// so this is one hardware-filtered read instead of 8 hashes and 7 blends. The trick: move the
// sample point within its cell along the smoothstep curve (i + u instead of i + f), and the
// texture's plain linear filtering then blends the 8 corners with exactly the smooth weights.
// (+0.5: texel centres; / 128: texture coordinates. It repeats every 128 units.)
float vnoise(float3 p) {
    float3 i = floor(p);
    float3 f = p - i;
    float3 u = f * f * (3.0 - 2.0 * f);
    return noise_tex.SampleLevel(samplers[2], (i + u + 0.5) * (1.0 / 128.0), 0.0);
}

float fbm(float3 p, int octaves) {
    float sum = 0.0, amp = 0.5;
    for (int i = 0; i < octaves; i++) {
        sum += amp * vnoise(p);
        p = p * 2.03 + float3(17.1, 9.2, 3.7);
        amp *= 0.5;
    }
    return sum;
}

float ridged(float3 p, int octaves) {
    float sum = 0.0, amp = 0.5;
    for (int i = 0; i < octaves; i++) {
        float n = 1.0 - abs(vnoise(p) * 2.0 - 1.0);
        sum += amp * n * n;
        p = p * 2.1 + float3(5.3, 1.7, 8.9);
        amp *= 0.5;
    }
    return sum;
}
