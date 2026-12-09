// Rigid-body physics with Box3D (Erin Catto's 3D successor to Box2D, C, MIT; bindings in
// src/box3d, library built by build_wc.odin). The scene registers static colliders (the booth's
// structure) and loose objects; you can grab an object with the mouse and throw it, or
// click to knock it.
//
// The simulation runs at a fixed 60 Hz, decoupled from the frame rate: each frame adds its
// time to an accumulator and takes as many fixed steps as fit (at most a few, so a long
// stall does not turn into a burst of catch-up steps). Objects are drawn at the latest
// step's pose.
//
// Box3D is the only owner of the bodies. WC refers to them by index into `physics.objects`
// and keeps only what drawing needs (the kind, a scale, a hover highlight).
package booth

import "wc:core"

import "core:log"
import "core:math"
import "core:math/linalg"
import b3 "packages:bindings/box3d"

PHYS_STEP      :: f32(1) / 60
PHYS_SUBSTEPS  :: 4
PHYS_MAX_STEPS :: 4  // per frame: beyond that the simulation slows down instead
PHYS_MAX_OBJECTS :: 64 // spawning more removes the oldest spawned one
PHYS_FLOOR_Y   :: f32(-4) // below this an object has fallen out of the world: it is put back
PHYS_BOUNDS    :: f32(12)
PHYS_HIT_SPEED :: f32(0.3) // m/s: slower collisions are silent // ... and likewise this far from the origin (thrown out of the alley)

// A loose object's collision shape (in its own space, centred on its origin).
Phys_Shape :: union {
	Phys_Box,
	Phys_Sphere,
	Phys_Hull,
}

Phys_Box :: struct {
	half: Vec3,
}

Phys_Sphere :: struct {
	radius: f32,
}

Phys_Hull :: struct {
	points: []Vec3, // convex hull of these (copied by Box3D)
}

Phys_Material :: struct {
	density:     f32, // kg per cubic metre
	friction:    f32,
	restitution: f32, // bounciness, 0..1
}

Phys_Object :: struct {
	body:    b3.BodyId,
	kind:    int,   // the scene's own meaning (booth: which prop model to draw)
	scale:   Vec3,  // applied to the model when drawing
	home:    Vec3,  // where it is put back if it falls out of the world
	home_q:  Quat,
	hover:   f32,   // highlight, animated
	spawned: bool,  // added at run time (removed first when there are too many)
	sounded: f32,   // physics time it last made a sound (booth_physics.odin loose_impacts)
}

// Two things struck each other hard enough to hear: loose object `object` and `other`
// (another loose object, or -1: the scenery), at `speed` m/s towards each other.
Phys_Hit :: struct {
	object, other: int,
	speed:         f32,
	point:         Vec3,
}

Physics :: struct {
	world:   b3.WorldId,
	ok:      bool,
	accum:   f32,
	time:    f32, // seconds simulated
	objects: [dynamic]Phys_Object,
	hits:    [dynamic]Phys_Hit, // this frame's (Box3D hit events), for the sounds
	using shared: core.Physics_Shared, // hover: WC reads it
	grab:    struct {
		active:    bool,
		object:    int,
		local:     Vec3,  // grabbed point in the body's space
		distance:  f32,   // along the pointer ray, kept while dragging
		target:    Vec3,  // where the pointer wants that point
		moved:     bool,  // dragged, not just clicked
		start:     [2]f32,
		damping:   f32,   // the body's angular damping before the grab
	},
}

physics: Physics = {hover = -1}

physics_init :: proc() {
	def := b3.DefaultWorldDef()
	def.gravity = {0, -9.81, 0}
	def.hitEventThreshold = PHYS_HIT_SPEED
	physics.world = b3.CreateWorld(def)
	physics.ok = b3.World_IsValid(physics.world)
	physics.hover = -1
	if !physics.ok {
		log.warn("physics: could not create a Box3D world")
		return
	}
	v := b3.GetVersion()
	log.infof("physics: Box3D %d.%d.%d", v.major, v.minor, v.revision)
}

physics_shutdown :: proc() {
	if physics.ok do b3.DestroyWorld(physics.world)
	delete(physics.objects)
	delete(physics.hits)
	physics = {hover = -1}
}

// A static oriented box (part of the scenery): centre, unit axes, half sizes.
physics_add_static_box :: proc(center: Vec3, axes: [3]Vec3, half: Vec3, friction: f32 = 0.6) {
	if !physics.ok do return
	bd := b3.DefaultBodyDef()
	bd.position = center
	bd.rotation = linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
		axes[0].x, axes[1].x, axes[2].x,
		axes[0].y, axes[1].y, axes[2].y,
		axes[0].z, axes[1].z, axes[2].z,
	})
	body := b3.CreateBody(physics.world, bd)
	sd := b3.DefaultShapeDef()
	sd.baseMaterial.friction = friction
	hull := b3.MakeBoxHull(max(half.x, 0.005), max(half.y, 0.005), max(half.z, 0.005))
	_ = b3.CreateHullShape(body, sd, &hull.base)
}

// A loose object. Returns its index in physics.objects (-1 if there is no world).
physics_add_object :: proc(shape: Phys_Shape, mat: Phys_Material, pos: Vec3, rot: Quat, kind: int, scale: Vec3 = 1, spawned := false) -> int {
	if !physics.ok do return -1
	if spawned && len(physics.objects) >= PHYS_MAX_OBJECTS {
		for o, i in physics.objects {
			if o.spawned {
				physics_remove_object(i)
				break
			}
		}
	}
	bd := b3.DefaultBodyDef()
	bd.type = .dynamicBody
	bd.position = pos
	bd.rotation = rot
	bd.linearDamping = 0.05
	bd.angularDamping = 0.15
	body := b3.CreateBody(physics.world, bd)
	sd := b3.DefaultShapeDef()
	sd.density = mat.density
	sd.baseMaterial.friction = mat.friction
	sd.baseMaterial.restitution = mat.restitution
	sd.enableHitEvents = true // it makes a sound when it strikes something
	switch s in shape {
	case Phys_Box:
		hull := b3.MakeBoxHull(s.half.x, s.half.y, s.half.z)
		_ = b3.CreateHullShape(body, sd, &hull.base)
	case Phys_Sphere:
		sphere := b3.Sphere{radius = s.radius}
		_ = b3.CreateSphereShape(body, sd, &sphere)
	case Phys_Hull:
		hull := b3.CreateHull(raw_data(s.points), i32(len(s.points)), 64)
		if hull == nil {
			b3.DestroyBody(body)
			return -1
		}
		_ = b3.CreateHullShape(body, sd, hull)
		b3.DestroyHull(hull) // the shape keeps its own copy
	}
	append(&physics.objects, Phys_Object{body = body, kind = kind, scale = scale, home = pos, home_q = rot, spawned = spawned})
	return len(physics.objects) - 1
}

physics_remove_object :: proc(i: int) {
	if i < 0 || i >= len(physics.objects) do return
	if physics.grab.active {
		if physics.grab.object == i do physics_grab_end()
		else if physics.grab.object > i do physics.grab.object -= 1
	}
	b3.DestroyBody(physics.objects[i].body)
	ordered_remove(&physics.objects, i)
	physics.hover = -1
}

// The object's current pose as a model matrix (with its drawing scale).
physics_object_matrix :: proc(i: int) -> Mat4 {
	o := &physics.objects[i]
	xf := b3.Body_GetTransform(o.body)
	return trs(xf.p, xf.q, o.scale)
}

// Is anything moving? (The main loop does not throttle frames while it is.)
physics_active :: proc() -> bool {
	return physics.ok && (physics.grab.active || b3.World_GetAwakeBodyCount(physics.world) > 0)
}

// Advances the simulation by a frame's time, in fixed steps.
physics_update :: proc(dt: f32) {
	if !physics.ok do return
	physics.accum = min(physics.accum + dt, PHYS_STEP * PHYS_MAX_STEPS)
	for physics.accum >= PHYS_STEP {
		physics.accum -= PHYS_STEP
		grab_spring()
		b3.World_Step(physics.world, PHYS_STEP, PHYS_SUBSTEPS)
		physics.time += PHYS_STEP
		collect_hits()
	}
	loose_impacts(physics.hits[:]) // what they sound like (booth_physics.odin)
	clear(&physics.hits)
	for &o, i in physics.objects {
		o.hover = damp(o.hover, 1 if i == physics.hover || (physics.grab.active && physics.grab.object == i) else 0, 14, dt)
		// fell through a gap or was thrown over a roof: put it back where it started
		if p := b3.Body_GetPosition(o.body); p.y < PHYS_FLOOR_Y || abs(p.x) > PHYS_BOUNDS || abs(p.z) > PHYS_BOUNDS {
			b3.Body_SetTransform(o.body, o.home + {0, 0.3, 0}, o.home_q)
			b3.Body_SetLinearVelocity(o.body, {})
			b3.Body_SetAngularVelocity(o.body, {})
		}
	}
}

// The step's collisions that were fast enough to hear (Box3D only reports those faster
// than PHYS_HIT_SPEED). Not in the first second: the objects settling where they were put.
@(private = "file")
collect_hits :: proc() {
	ev := b3.World_GetContactEvents(physics.world)
	if physics.time < 1 do return
	object_of :: proc(shape: b3.ShapeId) -> int {
		body := b3.Shape_GetBody(shape)
		for o, i in physics.objects do if o.body == body do return i
		return -1
	}
	for h in ev.hitEvents[:ev.hitCount] {
		a, b := object_of(h.shapeIdA), object_of(h.shapeIdB)
		if a < 0 && b < 0 do continue
		if a < 0 do a, b = b, a
		append(&physics.hits, Phys_Hit{a, b, h.approachSpeed, h.point})
	}
}

// The closest loose object a ray hits within max_t, and the distance (-1 if none).
physics_pick :: proc(ray: Ray, max_t: f32 = 100) -> (index: int, t: f32) {
	if !physics.ok do return -1, 0
	r := b3.World_CastRayClosest(physics.world, ray.origin, ray.dir * max_t, b3.DefaultQueryFilter())
	if !r.hit do return -1, 0
	body := b3.Shape_GetBody(r.shapeId)
	for o, i in physics.objects {
		if o.body == body do return i, r.fraction * max_t
	}
	return -1, 0 // scenery
}

// Starts dragging object i, held at the point the pointer ray hit (at distance t).
physics_grab_begin :: proc(i: int, ray: Ray, t: f32, mouse: [2]f32) {
	if i < 0 || i >= len(physics.objects) do return
	o := &physics.objects[i]
	hit := ray.origin + ray.dir * t
	g := &physics.grab
	g.active, g.object, g.distance, g.target, g.moved, g.start = true, i, t, hit, false, mouse
	g.local = b3.Body_GetLocalPoint(o.body, hit)
	g.damping = b3.Body_GetAngularDamping(o.body)
	b3.Body_SetAngularDamping(o.body, 4) // held objects swing, they do not spin wildly
	b3.Body_SetAwake(o.body, true)
}

// The pointer moved while dragging: the grabbed point follows the ray at its distance.
physics_grab_update :: proc(ray: Ray, mouse: [2]f32) {
	g := &physics.grab
	if !g.active do return
	g.target = ray.origin + ray.dir * g.distance
	if linalg.length(mouse - g.start) > 4 do g.moved = true
}

// Lets go. The object keeps the velocity the drag gave it (a throw). A click that did not
// drag knocks the object instead. Returns true if there was a grab.
physics_grab_end :: proc(ray: Maybe(Ray) = nil) -> bool {
	g := &physics.grab
	if !g.active do return false
	g.active = false
	if g.object < 0 || g.object >= len(physics.objects) do return true
	o := &physics.objects[g.object]
	b3.Body_SetAngularDamping(o.body, g.damping)
	if r, ok := ray.?; ok && !g.moved {
		// a click: knock it away from the viewer, a little upwards
		m := b3.Body_GetMass(o.body)
		dir := linalg.normalize(r.dir + {0, 0.35, 0})
		b3.Body_ApplyLinearImpulse(o.body, dir * m * 2.5, b3.Body_GetWorldPoint(o.body, g.local), true)
	}
	return true
}

// A spring-damper pulling the grabbed point towards the pointer, applied before each step
// (Box3D clears forces after every step). Critically-damped-ish at 6 Hz, capped so a held
// crate cannot punch through the scenery.
@(private = "file")
grab_spring :: proc() {
	g := &physics.grab
	if !g.active || g.object >= len(physics.objects) do return
	body := physics.objects[g.object].body
	m := b3.Body_GetMass(body)
	p := b3.Body_GetWorldPoint(body, g.local)
	v := b3.Body_GetWorldPointVelocity(body, p)
	omega := 2 * math.PI * f32(6)
	zeta := f32(0.9)
	f := m * (omega * omega * (g.target - p) - 2 * zeta * omega * v)
	// hold its weight too, so it does not sag below the pointer
	f += m * Vec3{0, 9.81, 0}
	limit := m * 400
	if l := linalg.length(f); l > limit do f *= limit / l
	b3.Body_ApplyForce(body, f, p, true)
}

physics_set_velocity :: proc(i: int, linear, angular: Vec3) {
	if i < 0 || i >= len(physics.objects) do return
	b3.Body_SetLinearVelocity(physics.objects[i].body, linear)
	b3.Body_SetAngularVelocity(physics.objects[i].body, angular)
}

// A bullet: the closest loose object the ray hits takes a push along the shot, applied at
// the point it hit (off-centre, it spins). Not a real round's momentum (that would barely move
// a crate and fire an empty can off at hundreds of m/s): a fixed punch, capped at a speed
// change, so cans and bottles jump and tumble and crates shift. Scenery in the way stops it.
// Returns the distance to what it hit (-1: nothing loose).
physics_shoot :: proc(ray: Ray, max_t: f32 = 100) -> f32 {
	if !physics.ok do return -1
	r := b3.World_CastRayClosest(physics.world, ray.origin, ray.dir * max_t, b3.DefaultQueryFilter())
	if !r.hit do return -1
	body := b3.Shape_GetBody(r.shapeId)
	for o in physics.objects {
		if o.body != body do continue
		PUNCH     :: 2.0  // N·s
		MAX_SPEED :: 12.0 // m/s: the most a shot can add to anything
		m := b3.Body_GetMass(body)
		j := min(f32(PUNCH), m * MAX_SPEED)
		dir := linalg.normalize(ray.dir + {0, 0.15, 0}) // and a little up, so it hops
		b3.Body_ApplyLinearImpulse(body, dir * j, r.point, true)
		return r.fraction * max_t
	}
	return -1 // scenery
}

// Knocks every object within `radius` of `center` (MOD+SHIFT+B in handle_keybind).
physics_explode :: proc(center: Vec3, radius: f32, strength: f32) {
	if !physics.ok do return
	def := b3.DefaultExplosionDef()
	def.position = center
	def.radius = radius
	def.falloff = radius
	def.impulsePerArea = strength
	b3.World_Explode(physics.world, def)
}
