// The loose objects in the street (Box3D): spawning and dressing them.
package booth

import "core:math"
import "core:math/linalg"

// ---------------------------------------------------------------------------- physics

// The booth's physics world: every occluder box (the console, shelves, monitors, the
// buildings) is a static collider, plus the street, and the loose objects: the crates beside the booth, cans and
// bottles on the counters, a ball and a traffic cone in the street.
@(private)
booth_physics_init :: proc() {
	physics_init()
	if !physics.ok do return
	build_loose_models()
	for o in booth.occluders do physics_add_static_box(o.center, o.axes, o.half)
	X :: Vec3{1, 0, 0}
	Y :: Vec3{0, 1, 0}
	Z :: Vec3{0, 0, 1}
	physics_add_static_box({0, -0.5, 2}, {X, Y, Z}, {30, 0.5, 30}, friction = 0.8) // the street
	// (nothing in front of the camera: a wall there would also catch the pointer's rays;
	// objects thrown out of the alley are put back instead, see physics_update)

	crate :: proc(pos, size: Vec3, yaw: f32, kind: Loose_Kind) {
		physics_add_object(Phys_Box{size * 0.5}, {density = 180, friction = 0.7, restitution = 0.05}, pos, quat_axis_angle({0, 1, 0}, yaw), int(kind), size)
	}
	crate({2.78, 0.22, 2.0}, {0.5, 0.44, 0.45}, 0.2, .Crate_Green)
	crate({2.81, 0.66, 1.95}, {0.42, 0.36, 0.4}, -0.15, .Crate_Wood)
	crate({2.35, 0.18, 2.45}, {0.36, 0.36, 0.36}, 0.6, .Crate_Green)
	// on the counter (top at y 0.96), in the free strip between the devices (their fronts
	// are about 0.64 m out) and the counter's edge (0.86 m), in front of the server rack
	// (not the BT LINK unit, whose buttons they would hide)
	for k in 0 ..< 3 {
		x := 0.40 + f32(k) * 0.16
		p, _, _, _ := arc(x, 0.96 + 0.062, 0.76)
		booth_spawn_at(.Can_Red if k != 1 else .Can_Blue, p, 0)
	}
	{
		p, _, _, _ := arc(1.6, 0.96 + 0.13, 0.75)
		booth_spawn_at(.Bottle, p, 0)
		p, _, _, _ = arc(1.76, 0.96 + 0.13, 0.77)
		booth_spawn_at(.Bottle, p, 0)
	}
	booth_spawn_at(.Ball, {-1.2, 0.12, 2.3}, 0)
	booth_spawn_at(.Cone, {-2.4, 0.24, 1.9}, 0)
}

@(private)
LOOSE_SHAPES: [Loose_Kind]struct {
	shape: Phys_Shape,
	mat:   Phys_Material,
}

// Models and collision shapes. Lathe profiles are {radius, height}, revolved around +y;
// each object's origin is its middle.
@(private = "file")
build_loose_models :: proc() {
	revolve :: proc(profile: []Vec2, sides: int) -> []Vec3 {
		pts := make([dynamic]Vec3, context.allocator)
		for p in profile {
			if p.x <= 0 {
				append(&pts, Vec3{0, p.y, 0})
				continue
			}
			for k in 0 ..< sides {
				a := f32(k) / f32(sides) * 2 * math.PI
				append(&pts, Vec3{math.cos(a) * p.x, p.y, math.sin(a) * p.x})
			}
		}
		return pts[:]
	}
	crate_model :: proc(col: Vec3) -> Model {
		mb: Model_Builder
		mb_add(&mb, paint(col), prim_box({1, 1, 1}, 0.03))
		for k in 0 ..< 3 do mb_add(&mb, paint(col * 0.75), prim_box({1.02, 0.06, 1.02}, 0.01), T({0, (f32(k) - 1) * 0.35, 0}))
		return mb_finish(&mb)
	}
	loose_models[.Crate_Green] = crate_model({0.09, 0.12, 0.10})
	loose_models[.Crate_Wood] = crate_model({0.16, 0.09, 0.05})
	LOOSE_SHAPES[.Crate_Green] = {Phys_Box{0.5}, {}} // sized per object in crate()
	LOOSE_SHAPES[.Crate_Wood] = {Phys_Box{0.5}, {}}

	// a 330 ml can: 6.6 cm wide, 12.2 cm tall, chrome rims
	can_profile := []Vec2{{0, -0.061}, {0.026, -0.061}, {0.033, -0.052}, {0.033, 0.05}, {0.027, 0.061}, {0, 0.061}}
	can_model :: proc(profile: []Vec2, col: Vec3) -> Model {
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = col}, prim_lathe(profile[2:4], 24))
		mb_add(&mb, K_CHROME, prim_lathe(profile[:3], 24))
		mb_add(&mb, K_CHROME, prim_lathe(profile[3:], 24))
		return mb_finish(&mb)
	}
	loose_models[.Can_Red] = can_model(can_profile, {0.55, 0.04, 0.05})
	loose_models[.Can_Blue] = can_model(can_profile, {0.04, 0.12, 0.45})
	can_mat := Phys_Material{density = 400, friction = 0.4, restitution = 0.2}
	LOOSE_SHAPES[.Can_Red] = {Phys_Hull{revolve(can_profile, 12)}, can_mat}
	LOOSE_SHAPES[.Can_Blue] = {Phys_Hull{revolve(can_profile, 12)}, can_mat} // own points: freed separately

	// a green glass bottle, 26 cm
	bottle := []Vec2{{0, -0.13}, {0.034, -0.13}, {0.036, -0.12}, {0.036, 0.02}, {0.03, 0.05}, {0.013, 0.08}, {0.012, 0.12}, {0.014, 0.125}, {0.014, 0.13}, {0, 0.13}}
	{
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 6, color = {0.08, 0.32, 0.12}}, prim_lathe(bottle, 24))
		mb_add(&mb, paint({0.5, 0.45, 0.3}), prim_lathe({{0.0362, -0.06}, {0.0362, 0.0}}, 24)) // label
		loose_models[.Bottle] = mb_finish(&mb)
	}
	LOOSE_SHAPES[.Bottle] = {Phys_Hull{revolve(bottle, 10)}, {density = 600, friction = 0.35, restitution = 0.15}}

	// a rubber ball, 24 cm
	{
		prof := make([dynamic]Vec2, context.temp_allocator)
		for k in 0 ..= 16 {
			a := -math.PI / 2 + f32(k) / 16 * math.PI
			append(&prof, Vec2{math.cos(a) * 0.12, math.sin(a) * 0.12})
		}
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.45, 0.12, 0.03}}, prim_lathe(prof[:], 32))
		loose_models[.Ball] = mb_finish(&mb)
	}
	LOOSE_SHAPES[.Ball] = {Phys_Sphere{0.12}, {density = 80, friction = 0.6, restitution = 0.7}}

	// a traffic cone with a square foot and a reflective band, 48 cm
	cone := []Vec2{{0, -0.2}, {0.15, -0.2}, {0.15, -0.21}, {0.13, -0.2}, {0.03, 0.26}, {0.022, 0.27}, {0, 0.27}}
	{
		mb: Model_Builder
		orange := Mat_Key{effect = .Metal, kind = 5, color = {0.6, 0.12, 0.01}}
		mb_add(&mb, orange, prim_lathe(cone[3:], 24))
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 4, color = {0.7, 0.7, 0.7}}, prim_lathe({{0.093, 0.0}, {0.077, 0.08}}, 24))
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.04, 0.04, 0.04}}, prim_box({0.36, 0.03, 0.36}, 0.01), T({0, -0.225, 0}))
		loose_models[.Cone] = mb_finish(&mb)
	}
	foot := []Vec3{{-0.18, -0.24, -0.18}, {0.18, -0.24, -0.18}, {0.18, -0.24, 0.18}, {-0.18, -0.24, 0.18}, {-0.18, -0.21, -0.18}, {0.18, -0.21, -0.18}, {0.18, -0.21, 0.18}, {-0.18, -0.21, 0.18}}
	cone_pts := make([dynamic]Vec3)
	append(&cone_pts, ..foot)
	tip := revolve({{0.022, 0.27}}, 8)
	append(&cone_pts, ..tip)
	delete(tip) // copied into cone_pts
	LOOSE_SHAPES[.Cone] = {Phys_Hull{cone_pts[:]}, {density = 250, friction = 0.8, restitution = 0.1}}
}

// Adds a loose object of a kind at a position (crates get a default size).
booth_spawn_at :: proc(kind: Loose_Kind, pos: Vec3, yaw: f32, spawned := false) -> int {
	if !physics.ok do return -1
	rot := quat_axis_angle({0, 1, 0}, yaw)
	#partial switch kind {
	case .Crate_Green, .Crate_Wood:
		size := Vec3{0.4, 0.36, 0.38}
		return physics_add_object(Phys_Box{size * 0.5}, {density = 180, friction = 0.7, restitution = 0.05}, pos, rot, int(kind), size, spawned)
	}
	ls := LOOSE_SHAPES[kind]
	return physics_add_object(ls.shape, ls.mat, pos, rot, int(kind), 1, spawned)
}

// Drops a random (or named) object from above the street in front of the booth.
booth_spawn :: proc(kind: Maybe(Loose_Kind) = nil) -> bool {
	if !physics.ok do return false
	k := kind.? or_else Loose_Kind(rng_next(&booth.rng) % len(Loose_Kind))
	x := rng_range(&booth.rng, -2.0, 2.0)
	z := rng_range(&booth.rng, 1.2, 2.6)
	i := booth_spawn_at(k, {x, 3.2, z}, rng_range(&booth.rng, 0, 6.28), spawned = true)
	if i >= 0 {
		b3_spin(i)
	}
	return i >= 0
}

@(private = "file")
b3_spin :: proc(i: int) {
	physics_set_velocity(i, {0, -1, 0}, {rng_range(&booth.rng, -3, 3), rng_range(&booth.rng, -3, 3), rng_range(&booth.rng, -3, 3)})
}

booth_loose_kind :: proc(name: string) -> (Loose_Kind, bool) {
	switch name {
	case "crate": return .Crate_Wood, true
	case "can": return .Can_Red, true
	case "bottle": return .Bottle, true
	case "ball": return .Ball, true
	case "cone": return .Cone, true
	}
	return {}, false
}

// ---------------------------------------------------------------------------- sounds

@(private = "file")
LOOSE_SOUND := [Loose_Kind]Impact_Material {
	.Crate_Green = .Wood,
	.Crate_Wood  = .Wood,
	.Can_Red     = .Can,
	.Can_Blue    = .Can,
	.Bottle      = .Glass,
	.Ball        = .Rubber,
	.Cone        = .Plastic,
}

// This frame's collisions, as sounds: each object that struck something, as loud as it hit
// (from PHYS_HIT_SPEED, silent, to about 5 m/s, full), quieter further from the camera and
// panned to its side of the view. An object bouncing or rattling sounds at most every 60
// ms, and a frame at most six hits (a crate landing on a pile of cans is one crash, not a
// machine gun).
@(private)
loose_impacts :: proc(hits: []Phys_Hit) {
	cam := scene.camera
	right := linalg.normalize(linalg.cross(cam.target - cam.eye, Vec3{0, 1, 0}))
	played := 0
	sound_one :: proc(i: int, speed: f32, point, eye, right: Vec3) -> bool {
		if i < 0 || i >= len(physics.objects) do return false
		o := &physics.objects[i]
		if physics.time - o.sounded < 0.06 do return false
		o.sounded = physics.time
		strength := math.sqrt(clamp((speed - PHYS_HIT_SPEED) / 5, 0, 1))
		d := point - eye
		dist := linalg.length(d)
		pan := linalg.dot(d, right) / max(dist, 0.5)
		// the launcher's app tiles are physics objects too (drawers.odin TILE_KIND + t)
		kind := o.kind
		material: Impact_Material
		switch {
		case kind >= TILE_KIND:                    material = .Plastic
		case kind >= 0 && kind < len(Loose_Kind): material = LOOSE_SOUND[Loose_Kind(kind)]
		case:                                      return false
		}
		sound_impact(material, strength / (1 + 0.25 * max(dist - 1.5, 0)), pan * 0.8)
		return true
	}
	for h in hits {
		if played >= 6 do break
		if sound_one(h.object, h.speed, h.point, cam.eye, right) do played += 1
		if h.other >= 0 && sound_one(h.other, h.speed, h.point, cam.eye, right) do played += 1
	}
}
