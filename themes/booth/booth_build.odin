// Building the booth: startup, the shared meshes, the structure (walls, shelves, roof).
package booth

import "core:log"
import "core:math"
import "core:math/linalg"

booth_init :: proc() {
	b := &booth
	b.rng = Rng{state = 0xB007_0007}
	b.hover = -1
	b.batches = make(map[Mat_Key]Builder)
	b.refl_batches = make(map[Mat_Key]Builder)
	b.power = true
	b.volume = 0
	b.palette_t = -10
	b.rack_boot = 10
	b.lamp_on = true
	b.lamp_level = 1
	b.fan_speed = 1
	b.radio_on = true
	b.tuned_at = -10
	b.rain_amount = 1
	for &a in b.power_anim do a = 1

	// The far copy's cell: ~1.7 pixels of the overview (a pixel is ~3 mm there on a 1080p
	// output, half that on 4K), so its triangles are about pixel-sized and the shapes do
	// not visibly change.
	out_h := f32(scene.output.y) if scene.output.y > 0 else 1080
	b.far_cell = clamp(0.005 * 1080 / out_h, 0.002, 0.006)
	build_shared_meshes()
	build_structure()
	build_devices()
	build_neon()
	build_alley()

	// WC's workspaces are made here the first time; when the theme is reloaded they already
	// exist (with their windows), and the booth is rebuilt around them
	if len(scene.workspaces) == 0 do for _ in 0 ..< MAX_WORKSPACES do workspace_create()
	for i in 0 ..< MAX_WORKSPACES do append(&b.occluders, monitor_occluder(i))
	for i in 0 ..< MAX_WORKSPACES do build_monitor(i)
	build_drawers()
	build_floor_tv()

	// Bake AO into the static batches and the CRT / TV models in one parallel pass (cached
	// on disk: unchanged geometry loads instantly), then upload them.
	// (maps are walked in sorted key order: the cache key must not depend on map layout)
	tasks := make([dynamic]AO_Task, context.temp_allocator)
	total, total_tris := 0, 0
	batch_keys := sorted_keys(b.batches)
	for k in batch_keys {
		bb := &b.batches[k]
		append(&tasks, AO_Task{bb.vertices[:], 1})
		total += len(bb.vertices)
	}
	for &pm in b.pending {
		for k in sorted_keys(pm.parts) do append(&tasks, AO_Task{pm.parts[k].vertices[:], pm.world})
	}
	cached := bake_ao_all(tasks[:], b.occluders[:], ao_cache_path())
	far_tris := 0
	for k in batch_keys {
		bb := &b.batches[k]
		append(&b.statics, Part{builder_mesh(bb), k})
		append(&b.far_statics, Part{builder_mesh_far(bb, k), k})
		far_tris += int(b.far_statics[len(b.far_statics) - 1].mesh.index_count) / 3
		total_tris += len(bb.indices) / 3
	}
	delete(b.batches)
	for &pm in b.pending {
		for k in sorted_keys(pm.parts) do model_add_part(pm.dst, &pm.parts[k], k)
	}
	delete(b.pending)
	log.infof("booth: %d static vertices in %d batches, %d occluders, AO %s; %d triangles, %d from afar", total, len(b.statics), len(b.occluders), "from cache" if cached else "baked", total_tris, far_tris)
	for key, &bb in b.refl_batches do append(&b.refl_statics, Part{builder_mesh(&bb), key})
	delete(b.refl_batches)

	// The radio's LCD shows the clock: it is the scene's clock object for scripts.
	rp := xf_point(b.radio, {0, 0, -b.radio_size.z * 0.5})
	if scene.clock_hotspot < 0 {
		scene.clock_hotspot = add_hotspot({home = rp, pos = rp, radius = 0.4})
	} else { // reloaded: the same hotspot, where the new booth puts the radio
		scene.hotspots[scene.clock_hotspot].home, scene.hotspots[scene.clock_hotspot].pos = rp, rp
	}

	for &d in b.rain do d = rain_spawn(rng_range(&b.rng, 0, 6))
	scene.next_lightning = 6
	booth_physics_init()
	drawers_init()
	b.strike = 100
	stats_update()
	audio_init()
}

@(private = "file")
build_shared_meshes :: proc() {
	b := &booth
	b.box = box_mesh()
	b.tube = beam_mesh(1, 1, 20)
	bulb := prim_lathe({{0, -0.07}, {0.03, -0.065}, {0.05, -0.04}, {0.058, -0.0}, {0.052, 0.035}, {0.035, 0.06}, {0.022, 0.075}, {0, 0.078}}, 20)
	b.bulb = builder_mesh(&bulb)
	led := prim_lathe({{0.0045, 0}, {0.0045, 0.002}, {0.004, 0.0035}, {0.0025, 0.0048}, {0, 0.0052}}, 10)
	b.led = builder_mesh(&led)
	// A marquee bulb, along +z out of its socket: a round glass globe on a narrow neck, and
	// inside it a zigzag filament on two support wires, facing the viewer.
	globe_profile := make([dynamic]Vec2, context.temp_allocator)
	append(&globe_profile, Vec2{0.5, 0.55}, Vec2{0.52, 0.75})
	for k in 0 ..= 12 {
		a := -0.95 + f32(k) / 12 * (math.PI / 2 + 0.95)
		append(&globe_profile, Vec2{math.cos(a), 1.75 + math.sin(a)})
	}
	globe := prim_lathe(globe_profile[:], 20)
	globe_b := builder_make()
	builder_merge(&globe_b, globe, Y2Z())
	b.globe = builder_mesh(&globe_b)
	fil := builder_make()
	zig := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 8 do append(&zig, Vec3{-0.44 + f32(k) * 0.11, 0.1 if k % 2 == 0 else -0.1, 1.75})
	builder_merge(&fil, prim_tube(zig[:], 0.045, 6))
	for sx in ([]f32{-1, 1}) do builder_merge(&fil, prim_tube({{sx * 0.3, 0, 0.6}, {sx * 0.44, 0.1, 1.75}}, 0.025, 5))
	b.filament = builder_mesh(&fil)

	// the BT LINK sign: neon headphones, a headband arc and two ear cups
	hp := builder_make()
	band := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 16 {
		a := f32(k) / 16 * math.PI
		append(&band, Vec3{math.cos(a), 0.15 + math.sin(a) * 1.05, 0})
	}
	builder_merge(&hp, prim_tube(band[:], 0.09, 6))
	for sx in ([]f32{-1, 1}) {
		builder_merge(&hp, prim_tube(circle_points({sx * 1.0, -0.35, 0}, 0.42, {0.6, 0, 0}, {0, 1, 0}, 16), 0.09, 6, closed = true))
	}
	b.headphones = builder_mesh(&hp)

	// knobs: a gloss black body with a skirt, a chrome cap and a pointer
	knob :: proc(r, h: f32) -> Model {
		mb: Model_Builder
		profile := []Vec2{{r * 1.15, -0.001}, {r * 1.15, h * 0.12}, {r, h * 0.16}, {r, h * 0.85}, {r * 0.94, h * 0.98}, {r * 0.8, h}, {0, h}}
		mb_add(&mb, K_BLACK, prim_lathe(profile, 28), Y2Z())
		mb_add(&mb, K_CHROME, prim_lathe({{r * 0.62, h - 0.0005}, {r * 0.6, h + 0.0012}, {0, h + 0.0016}}, 20), Y2Z())
		mb_add(&mb, K_CHROME, prim_box({r * 0.16, r * 0.75, 0.002}, 0.0005), T({0, r * 0.45, h + 0.001}))
		return mb_finish(&mb, ao = false)
	}
	b.knob_s = knob(0.014, 0.016)
	b.knob_l = knob(0.032, 0.026)

	mb: Model_Builder
	mb_add(&mb, K_CHROME, prim_lathe({{0.011, 0}, {0.011, 0.006}, {0.0095, 0.0085}, {0, 0.009}}, 20), Y2Z())
	mb_add(&mb, K_BLACK, prim_lathe({{0.0075, 0.008}, {0.0072, 0.0105}, {0, 0.011}}, 16), Y2Z())
	b.button = mb_finish(&mb, ao = false)

	// The pistol: a compact striker-fired pistol, barrel along -z, units in metres, the
	// top of the grip at the origin. A steel slide (lofted, bevelled at the muzzle) with
	// serrations, an ejection port and sights; a polymer frame with its dust cover and
	// rail slots, a raked grip with textured panels and a magazine base plate, the trigger
	// guard and a curved trigger; the slide stop, takedown lever and magazine release.
	{
		g: Model_Builder
		steel := Mat_Key{effect = .Metal, kind = 1, color = {0.20, 0.21, 0.23}}
		polymer := Mat_Key{effect = .Metal, kind = 5, color = {0.075, 0.08, 0.09}}
		grip_tex := Mat_Key{effect = .Metal, kind = 2, color = {0.06, 0.062, 0.07}}
		X :: Vec3{1, 0, 0}
		SY :: f32(0.024) // the slide's centre height
		// slide
		sh := Vec2{0.0145, 0.0145}
		mb_add(&g, steel, prim_loft({
			{center = {0, SY}, half = sh - 0.003, radius = 0.003, z = 0.0145},
			{center = {0, SY}, half = sh, radius = 0.0045, z = 0.0135, hard = true},
			{center = {0, SY}, half = sh, radius = 0.0045, z = -0.165, hard = true},
			{center = {0, SY}, half = sh - 0.0012, radius = 0.004, z = -0.171},
			{center = {0, SY}, half = sh - 0.004, radius = 0.003, z = -0.1725},
		}, cap_last = true), 1)
		// rear and front serrations, both sides
		for sx in ([]f32{-1, 1}) {
			for k in 0 ..< 7 do mb_add(&g, K_BLACK, prim_box({0.0012, 0.02, 0.0016}, 0.0003), T({sx * 0.0146, SY, 0.006 - f32(k) * 0.0055}))
			for k in 0 ..< 4 do mb_add(&g, K_BLACK, prim_box({0.0012, 0.016, 0.0014}, 0.0003), T({sx * 0.0146, SY + 0.002, -0.137 - f32(k) * 0.0055}))
		}
		// ejection port (top right) with the barrel hood showing through it
		mb_add(&g, K_BLACK, prim_box({0.017, 0.0016, 0.036}, 0.0004), T({0.0035, SY + 0.0142, -0.062}))
		mb_add(&g, K_BLACK, prim_box({0.0014, 0.012, 0.036}, 0.0004), T({0.0143, SY + 0.007, -0.062}))
		mb_add(&g, K_STEEL, prim_box({0.011, 0.0014, 0.033}, 0.0004), T({0.0025, SY + 0.0148, -0.063}))
		// striker plate on the back of the slide
		mb_add(&g, K_DARKMET, prim_box({0.017, 0.017, 0.0012}, 0.0005), T({0, SY, 0.0146}))
		// sights: a rear notch on a base, a front post
		mb_add(&g, K_BLACK, prim_box({0.017, 0.0022, 0.008}, 0.0006), T({0, SY + 0.0155, 0.006}))
		for sx in ([]f32{-1, 1}) do mb_add(&g, K_BLACK, prim_box({0.005, 0.0058, 0.006}, 0.0008), T({sx * 0.0044, SY + 0.0185, 0.006}))
		mb_add(&g, K_BLACK, prim_box({0.003, 0.0065, 0.004}, 0.0006), T({0, SY + 0.018, -0.162}))
		// muzzle: the barrel's crown and bore, the guide rod under it
		mb_add(&g, K_STEEL, prim_lathe({{0.0062, 0}, {0.0062, 0.0022}, {0.0046, 0.0028}, {0, 0.0028}}, 18), T({0, SY + 0.002, -0.1725}) * R(X, -math.PI / 2))
		mb_add(&g, K_BLACK, prim_lathe({{0.0042, 0.0029}, {0, 0.0029}}, 14), T({0, SY + 0.002, -0.1725}) * R(X, -math.PI / 2))
		mb_add(&g, K_STEEL, prim_lathe({{0.003, 0}, {0.003, 0.002}, {0, 0.002}}, 12), T({0, 0.004, -0.161}) * R(X, -math.PI / 2))
		// frame: the dust cover under the slide, with rail slots
		fh := Vec2{0.0132, 0.0072}
		mb_add(&g, polymer, prim_loft({
			{center = {0, 0.0028}, half = fh - 0.002, radius = 0.002, z = 0.009},
			{center = {0, 0.0028}, half = fh, radius = 0.003, z = 0.008, hard = true},
			{center = {0, 0.0028}, half = fh, radius = 0.003, z = -0.155},
			{center = {0, 0.0028}, half = fh - 0.002, radius = 0.0025, z = -0.16},
		}, cap_last = true), 1)
		for k in 0 ..< 3 do mb_add(&g, K_BLACK, prim_box({0.0236, 0.0014, 0.0045}, 0.0004), T({0, -0.0046, -0.112 - f32(k) * 0.012}))
		// grip: raked back, a little fuller at the palm, with textured panels and the
		// magazine's base plate under it
		grip_xf := T({0, -0.001, 0.012}) * R(X, -1.89)
		mb_add(&g, polymer, prim_loft({
			{half = {0.0145, 0.0238}, radius = 0.0095, z = 0.012},
			{half = {0.0150, 0.0236}, radius = 0.0095, z = -0.035},
			{half = {0.0150, 0.0230}, radius = 0.0095, z = -0.075},
			{half = {0.0147, 0.0224}, radius = 0.009, z = -0.098, hard = true},
			{half = {0.012, 0.019}, radius = 0.007, z = -0.1005},
		}, cap_last = true), grip_xf)
		for sx in ([]f32{-1, 1}) do mb_add(&g, grip_tex, prim_box({0.0016, 0.034, 0.062}, 0.0008), grip_xf * T({sx * 0.0149, 0.001, -0.05}))
		mb_add(&g, K_DARKMET, prim_box({0.031, 0.05, 0.006}, 0.0015), grip_xf * T({0, 0.001, -0.103}))
		// a beavertail over the web of the hand
		mb_add(&g, polymer, prim_box({0.026, 0.006, 0.016}, 0.0025), T({0, 0.0, 0.026}) * R(X, 0.35))
		// trigger guard, squared at the front, and the curved trigger with its safety blade
		mb_add(&g, polymer, prim_tube({{0, -0.003, -0.086}, {0, -0.028, -0.085}, {0, -0.037, -0.077}, {0, -0.038, -0.035}, {0, -0.035, -0.012}, {0, -0.028, -0.004}}, 0.0038, 8), 1)
		mb_add(&g, polymer, prim_tube({{0, -0.004, -0.051}, {0, -0.012, -0.0525}, {0, -0.02, -0.0505}, {0, -0.027, -0.0445}}, 0.0027, 8), 1)
		mb_add(&g, K_DARKMET, prim_box({0.0015, 0.012, 0.002}, 0.0004), T({0, -0.016, -0.0538}))
		// controls on the frame: slide stop (left), takedown lever, magazine release
		mb_add(&g, K_DARKMET, prim_box({0.0024, 0.0042, 0.022}, 0.0008), T({-0.0144, 0.0075, -0.058}))
		for sx in ([]f32{-1, 1}) do mb_add(&g, K_DARKMET, prim_box({0.0022, 0.006, 0.0065}, 0.0008), T({sx * 0.0141, 0.0045, -0.086}))
		mb_add(&g, K_DARKMET, prim_lathe({{0.0042, 0}, {0.0042, 0.0018}, {0.0034, 0.0024}, {0, 0.0024}}, 14), T({-0.0141, -0.012, -0.012}) * R({0, 0, 1}, math.PI / 2))
		b.gun = mb_finish(&g, ao = false)
	}

	mb = {}
	mb_add(&mb, K_CHROME, prim_box({0.07, 0.05, 0.03}, 0.004))
	b.key = mb_finish(&mb, ao = false)

	// fan: hub and five pitched blades
	mb = {}
	mb_add(&mb, K_DARKMET, prim_lathe({{0.06, -0.01}, {0.06, 0.015}, {0.045, 0.03}, {0, 0.034}}, 24), Y2Z())
	for i in 0 ..< 5 {
		a := f32(i) / 5 * math.TAU
		mb_add(&mb, K_DARKMET, prim_box({0.10, 0.17, 0.006}, 0.003), R({0, 0, 1}, a) * T({0, 0.15, 0.01}) * R({0, 1, 0}, 0.45))
	}
	b.fan = mb_finish(&mb, ao = false)

	// Speaker moving parts (they follow the music): a matte paper cone with a gloss dust
	// cap; the ribbed half-roll surround (separate, so it can flex); a silk tweeter dome
	// with a chrome phase plug; the glowing ring inside each bass-reflex port.
	mb = {}
	paper_cone := Mat_Key{effect = .Metal, kind = 2, color = {0.12, 0.112, 0.105}}
	cone_profile := make([dynamic]Vec2, context.temp_allocator)
	for k in 0 ..= 16 {
		u := f32(k) / 16
		r := 0.124 - 0.084 * u
		z := -0.004 - 0.04 * (u * 0.75 + 0.25 * u * u) + 0.0008 * math.sin(u * math.PI * 6) // shallow ribs
		append(&cone_profile, Vec2{r, z})
	}
	mb_add(&mb, paper_cone, prim_lathe(cone_profile[:], 48), Y2Z())
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = {0.02, 0.02, 0.024}}, prim_lathe({{0.042, -0.045}, {0.041, -0.038}, {0.034, -0.03}, {0.02, -0.025}, {0, -0.0235}}, 32), Y2Z())
	b.cone = mb_finish(&mb, ao = false)
	mb = {}
	roll := make([dynamic]Vec2, context.temp_allocator)
	for k in 0 ..= 32 {
		a := f32(k) / 32 * math.PI
		append(&roll, Vec2{0.1335 + 0.0095 * math.cos(a), 0.0105 * math.sin(a) + 0.0007 * math.sin(a * 12) * math.sin(a)})
	}
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.04, 0.04, 0.045}}, prim_lathe(roll[:], 64), Y2Z())
	b.surround = mb_finish(&mb, ao = false)
	mb = {}
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.07, 0.066, 0.062}}, prim_lathe({{0.021, -0.012}, {0.019, -0.006}, {0.014, -0.0015}, {0.007, 0.001}, {0, 0.0015}}, 32), Y2Z())
	mb_add(&mb, K_CHROME, prim_lathe({{0.0045, 0.0}, {0.004, 0.004}, {0.0025, 0.0068}, {0, 0.0075}}, 16), Y2Z())
	b.tweeter = mb_finish(&mb, ao = false)
	ring := prim_tube(circle_points({}, 0.0195, {1, 0, 0}, {0, 1, 0}, 32), 0.0022, 6, closed = true)
	b.port_ring = builder_mesh(&ring)
}

@(private = "file")
build_structure :: proc() {
	// Back wall: rusty plates with gaps and rivets, over a dark steel backing.
	for i in 0 ..< 10 {
		x := -2.30 + (f32(i) + 0.5) * 0.46
		add_box(K_STEEL, F(x, 1.66, -0.05), {0.47, 3.32, 0.06}, 0.002)
	}
	for row in 0 ..< 6 {
		for i in 0 ..< 8 {
			x := -2.30 + (f32(i) + 0.5) * 0.575
			y := (f32(row) + 0.5) * 0.553
			fr := F(x, y, -0.012 + rnd(-0.003, 0.003)) * R({0, 0, 1}, rnd(-0.005, 0.005))
			add_box(paint(PAINT_WALL * (0.85 + 0.15 * f32(rng_next(&booth.rng) % 3))), fr, {0.565, 0.543, 0.016}, 0.004, occlude = false)
			rivets(fr, {{-0.25, -0.24}, {0.25, -0.24}, {-0.25, 0.24}, {0.25, 0.24}, {0, 0.24}, {0, -0.24}}, 0.008, 0.0055)
		}
	}

	// Pillars with a riveted front strip.
	for side in ([]f32{-1, 1}) {
		fr := F(side * 2.39, 1.66, 0.34)
		add_box(paint(PAINT_CABINET), fr, {0.18, 3.32, 0.76}, 0.012)
		add_box(paint(PAINT_CABINET * 0.7), fr * T({0, 0, 0.38}), {0.11, 3.2, 0.012}, 0.003, occlude = false)
		pts := make([dynamic]Vec2, context.temp_allocator)
		for k in 0 ..< 16 {
			append(&pts, Vec2{-0.07, -1.55 + f32(k) * 0.207}, Vec2{0.07, -1.55 + f32(k) * 0.207})
		}
		rivets(fr * T({0, 0, 0.386}), pts[:], 0, 0.006)
	}
	// Header beam with fascia plates, corrugated roof.
	for i in 0 ..< 10 {
		x := -2.48 + (f32(i) + 0.5) * 0.496
		add_box(paint(PAINT_CABINET), F(x, 3.15, 0.36), {0.51, 0.32, 0.80}, 0.01)
		add_box(paint(PAINT_WALL * 1.2), F(x, 3.16, 0.77), {0.49, 0.26, 0.02}, 0.004, occlude = false)
	}
	roof := corrugated(0.56, 1.04)
	for i in 0 ..< 10 {
		x := -2.56 + (f32(i) + 0.5) * 0.512
		add(K_STEEL, roof, F(x, 3.34, 0.44) * R({1, 0, 0}, 0.06))
	}
	append(&booth.occluders, occluder_make(F(0, 3.35, 0.44), {5.2, 0.04, 1.04}))

	// Base cabinet and kick plate.
	for i in 0 ..< 8 {
		x := -2.30 + (f32(i) + 0.5) * 0.575
		if i == 3 || i == 4 {
			// behind the fan vent the cabinet is hollow: a shallow back, covers above and below
			add_box(paint(PAINT_CABINET), F(x, 0.47, 0.25), {0.59, 0.86, 0.50}, 0.006)
			add_box(paint(PAINT_CABINET), F(x, 0.875, 0.765), {0.59, 0.05, 0.03}, 0.004)
			add_box(paint(PAINT_CABINET), F(x, 0.075, 0.765), {0.59, 0.05, 0.03}, 0.004)
		} else {
			add_box(paint(PAINT_CABINET), F(x, 0.47, 0.39), {0.59, 0.86, 0.78}, 0.006)
		}
		add_box(K_STEEL, F(x, 0.03, 0.37), {0.59, 0.06, 0.74}, 0.004)
	}
	// Counters with chrome edge trims; brackets under the shelf.
	counter :: proc(y, depth, h, d: f32) {
		for i in 0 ..< 10 {
			x := -2.30 + (f32(i) + 0.5) * 0.46
			add_box(K_STEEL, F(x, y, depth), {0.475, h, d}, 0.008)
		}
		trim := make([dynamic]Vec3, context.temp_allocator)
		for k in 0 ..= 40 do append(&trim, arc_point(-2.30 + 4.6 * f32(k) / 40, y + h * 0.5 - 0.004, depth + d * 0.5 + 0.004))
		add_detail(K_CHROME, prim_tube(trim[:], 0.007, 8), 1)
	}
	counter(0.93, 0.43, 0.06, 0.86)
	counter(1.325, 0.31, 0.05, 0.62)
	counter(2.285, 0.27, 0.05, 0.54)
	for x in ([]f32{-1.9, -0.6, 0.6, 1.9}) {
		fr := F(x, 2.2, 0.15)
		add_box(K_STEEL, fr, {0.02, 0.12, 0.25}, 0.003)
		add_box(K_STEEL, fr * T({0, -0.03, 0.06}) * R({1, 0, 0}, 0.6), {0.016, 0.02, 0.25}, 0.003, occlude = false)
	}

	// Stickers.
	label(F(-1.76, 0.80, 0.815), {0, 0}, 0.045, 0, text = "電子部品", font = &ui.font_cjk, tilt = -0.03)
	label(F(1.76, 0.80, 0.815), {0, 0}, 0.10, 1, w = 0.11, tilt = 0.06)
	label(F(1.0, 0.24, 0.815), {0, 0}, 0.04, 0, text = "WAYLAND ONLY", font = &ui.font_bold, tilt = 0.02)
	label(F(-2.39, 2.05, 0.725), {0, 0}, 0.035, 0, text = "NO X11", font = &ui.font_bold, tilt = -0.05, z = 0.008)
	label(F(2.39, 1.30, 0.725), {0, 0}, 0.03, 0, text = "NO TEARING", font = &ui.font_bold, tilt = 0.04, z = 0.008)
	label(F(-0.975, 2.70, 0.36), {0, 0}, 0.08, 1, w = 0.09, tilt = -0.04)
}

// A corrugated steel sheet in XZ (ridges run front to back).
@(private = "file")
corrugated :: proc(w, d: f32) -> Builder {
	b := builder_make()
	nx, nz := 48, 6
	wave, amp := f32(0.076), f32(0.011)
	for j in 0 ..= nz {
		for i in 0 ..= nx {
			x := (f32(i) / f32(nx) - 0.5) * w
			z := (f32(j) / f32(nz) - 0.5) * d
			ph := x / wave * math.TAU
			dy := amp * math.cos(ph) * math.TAU / wave
			append(&b.vertices, Vertex{pos = {x, amp * math.sin(ph), z}, normal = linalg.normalize(Vec3{-dy, 1, 0}), uv = {f32(i) / f32(nx), f32(j) / f32(nz)}})
		}
	}
	w1 := u32(nx + 1)
	for j in 0 ..< u32(nz) {
		for i in 0 ..< u32(nx) {
			a := j * w1 + i
			append(&b.indices, a, a + w1, a + w1 + 1, a, a + w1 + 1, a + 1)
		}
	}
	return b
}

// A device's body: a bevelled box behind its front face (local frame at the face centre).
@(private)
body :: proc(frame: Mat4, w, h, d: f32, color: Vec3, r: f32 = 0.008) {
	add_box(paint(color), frame * T({0, 0, -d * 0.5}), {w, h, d}, r)
}

// A chrome frame around a face, with optional glass in front of it.
@(private)
window_frame :: proc(frame: Mat4, center: Vec2, w, h: f32, rim: f32 = 0.006, glass := false) {
	for s in ([]f32{-1, 1}) {
		add_box(K_CHROME, frame * T({center.x, center.y + s * (h * 0.5 + rim * 0.5), 0.003}), {w + 2 * rim, rim, 0.006}, 0.0015, occlude = false)
		add_box(K_CHROME, frame * T({center.x + s * (w * 0.5 + rim * 0.5), center.y, 0.003}), {rim, h, 0.006}, 0.0015, occlude = false)
	}
	if glass do add(K_GLASS, prim_panel(w, h, 1, 1), frame * T({center.x, center.y, 0.005}))
}
