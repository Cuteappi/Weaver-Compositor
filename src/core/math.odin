// Camera maths, rays, easing and a small RNG.
package core

import "core:math"
import "core:math/linalg"

Vec2 :: [2]f32
Vec3 :: [3]f32
Vec4 :: [4]f32
Mat4 :: matrix[4, 4]f32
Quat :: quaternion128

// Right-handed view space, Vulkan clip space (y down), reversed-Z with an infinite far
// plane: depth is near/(-z), so 1 at the near plane and 0 at infinity. Floating-point
// depth has most precision near 0, which reversed-Z spends on distant geometry. That
// matters with a planet a kilometre away and a window 4 m from the camera.
perspective_reversed_z :: proc(fov_y, aspect, near: f32) -> Mat4 {
	f := 1 / math.tan(fov_y * 0.5)
	return Mat4 {
		f / aspect, 0,  0,  0,
		0,         -f,  0,  0,
		0,          0,  0,  near,
		0,          0, -1,  0,
	}
}

look_at :: proc(eye, target, up: Vec3) -> Mat4 {
	return linalg.matrix4_look_at_f32(eye, target, up)
}

trs :: proc(pos: Vec3, rot: Quat, scale: Vec3) -> Mat4 {
	return linalg.matrix4_translate_f32(pos) * linalg.matrix4_from_quaternion_f32(rot) * linalg.matrix4_scale_f32(scale)
}

quat_axis_angle :: proc(axis: Vec3, angle: f32) -> Quat {
	return linalg.quaternion_angle_axis_f32(angle, linalg.normalize(axis))
}

// Rotation whose -Z axis points along `forward` (so a +Z-facing quad faces back along it).
quat_look :: proc(forward, up: Vec3) -> Quat {
	f := linalg.normalize(forward)
	rgt := linalg.normalize(linalg.cross(up, -f))
	u := linalg.cross(-f, rgt)
	m := matrix[3, 3]f32 {
		rgt.x, u.x, -f.x,
		rgt.y, u.y, -f.y,
		rgt.z, u.z, -f.z,
	}
	return linalg.quaternion_from_matrix3_f32(m)
}

Ray :: struct {
	origin: Vec3,
	dir:    Vec3,
}

// Intersects a ray with the plane through `p` with normal `n`. Returns the distance.
ray_plane :: proc(ray: Ray, p, n: Vec3) -> (t: f32, ok: bool) {
	denom := linalg.dot(ray.dir, n)
	if abs(denom) < 1e-6 do return 0, false
	t = linalg.dot(p - ray.origin, n) / denom
	return t, t > 0
}

ray_sphere :: proc(ray: Ray, center: Vec3, radius: f32) -> (t: f32, ok: bool) {
	oc := ray.origin - center
	b := linalg.dot(oc, ray.dir)
	c := linalg.dot(oc, oc) - radius * radius
	h := b * b - c
	if h < 0 do return 0, false
	t = -b - math.sqrt(h)
	if t < 0 do t = -b + math.sqrt(h)
	return t, t > 0
}

ease_in_out_cubic :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t < 0.5 ? 4 * t * t * t : 1 - math.pow(-2 * t + 2, 3) / 2
}

ease_out_back :: proc(x: f32) -> f32 {
	c1 :: 1.70158
	c3 :: c1 + 1
	t := clamp(x, 0, 1)
	return 1 + c3 * math.pow(t - 1, 3) + c1 * math.pow(t - 1, 2)
}

damp :: proc(current, target: f32, rate, dt: f32) -> f32 {
	return math.lerp(current, target, 1 - math.exp(-rate * dt))
}

damp3 :: proc(current, target: Vec3, rate, dt: f32) -> Vec3 {
	return linalg.lerp(current, target, 1 - math.exp(-rate * dt))
}

bezier3 :: proc(a, p1, p2, b: Vec3, t: f32) -> Vec3 {
	u := 1 - t
	return u * u * u * a + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * b
}

bezier2 :: proc(a, ctrl, b: Vec3, t: f32) -> Vec3 {
	u := 1 - t
	return u * u * a + 2 * u * t * ctrl + t * t * b
}

// ---------------------------------------------------------------------------- RNG

Rng :: struct {
	state: u64,
}

rng_next :: proc(r: ^Rng) -> u32 {
	// PCG-XSH-RR
	old := r.state
	r.state = old * 6364136223846793005 + 1442695040888963407
	xorshifted := u32(((old >> 18) ~ old) >> 27)
	rot := u32(old >> 59)
	return (xorshifted >> rot) | (xorshifted << ((-rot) & 31))
}

rng_float :: proc(r: ^Rng) -> f32 {
	return f32(rng_next(r) >> 8) / f32(1 << 24)
}

rng_range :: proc(r: ^Rng, lo, hi: f32) -> f32 {
	return lo + (hi - lo) * rng_float(r)
}

// The six planes (inward normals, xyz.w form) of a view-projection's frustum. Reversed-Z
// with an infinite far plane: the far plane is degenerate and always passes.
frustum_planes :: proc(vp: Mat4) -> (planes: [6]Vec4) {
	row :: proc(m: Mat4, i: int) -> Vec4 { return {m[i, 0], m[i, 1], m[i, 2], m[i, 3]} } // m[i] is a column
	r0, r1, r2, r3 := row(vp, 0), row(vp, 1), row(vp, 2), row(vp, 3)
	planes = {r3 + r0, r3 - r0, r3 + r1, r3 - r1, r3 - r2, r2}
	for &p in planes {
		l := linalg.length(p.xyz)
		if l > 1e-6 do p /= l
	}
	return
}

// Conservative sphere test of a draw against the frustum (meshes carry their bounds).
draw_visible :: proc(d: ^Draw, planes: ^[6]Vec4) -> bool {
	if d.mesh == nil do return false
	lo, hi := Vec3(d.mesh.bounds_min), Vec3(d.mesh.bounds_max)
	c := (lo + hi) * 0.5
	r := linalg.length(hi - lo) * 0.5
	wc := d.model * Vec4{c.x, c.y, c.z, 1}
	sx := linalg.length(d.model[0].xyz) // columns: the model's scaled axes
	sy := linalg.length(d.model[1].xyz)
	sz := linalg.length(d.model[2].xyz)
	wr := r * max(sx, max(sy, sz))
	for i in 0 ..< 5 {
		p := planes[i]
		if linalg.dot(p.xyz, wc.xyz) + p.w < -wr do return false
	}
	return true
}
