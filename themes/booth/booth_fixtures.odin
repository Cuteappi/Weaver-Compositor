// The neon, the drawers (the launcher), and the TVs' bodies.
package booth

import "core:fmt"
import "core:math"

@(private)
build_neon :: proc() {
	b := &booth
	// Tube A under the header, tube B under the shelf, a tube-A glow under the counter.
	for seg in ([][2]f32{{-1.85, -1.1}, {-1.05, -0.35}, {0.35, 1.05}, {1.1, 1.85}}) {
		neon_tube(arc_point(seg.x, 2.975, 0.74), arc_point(seg.y, 2.975, 0.74), 0.016, 7, 0, flicker = 0.37 if seg.x == 1.1 else 0)
	}
	add_light(arc_point(-1.8, 2.94, 0.85), arc_point(-0.4, 2.94, 0.85), 3.2, 0.8, role = 0)
	add_light(arc_point(0.4, 2.94, 0.85), arc_point(1.8, 2.94, 0.85), 3.2, 0.8, role = 0, flicker = 0.37)
	for i in 0 ..< 4 {
		x0 := -2.1 + f32(i) * 1.05
		neon_tube(arc_point(x0 + 0.04, 2.245, 0.50), arc_point(x0 + 1.01, 2.245, 0.50), 0.010, 6, 1)
	}
	add_light(arc_point(-2.0, 2.2, 0.62), arc_point(2.0, 2.2, 0.62), 2.2, 0.5, role = 1)
	for i in 0 ..< 4 {
		x0 := -2.1 + f32(i) * 1.05
		neon_tube(arc_point(x0 + 0.04, 0.885, 0.82), arc_point(x0 + 1.01, 0.885, 0.82), 0.008, 5, 0, clips = false)
	}
	add_light(arc_point(-2.0, 0.84, 0.95), arc_point(2.0, 0.84, 0.95), 1.8, 0.55, role = 0)
	// the counter neon bouncing back off the wet street onto the drawers
	add_light(arc_point(-2.1, 0.12, 1.5), arc_point(2.1, 0.12, 1.5), 1.6, 0.35, role = 0)

	// Vertical tubes in glass sleeves on the pillars; caged lamps on brackets outside them.
	for side, i in ([]f32{-1, 1}) {
		a := arc_point(side * 2.39, 1.42, 0.79)
		c := arc_point(side * 2.39, 2.32, 0.79)
		fl := f32(0.71) if side > 0 else 0
		add_neon(a, c, 0.012, 6, 0, fl)
		fr := F(side * 2.39, 1.87, 0.79)
		add(K_GLASS, prim_lathe({{0.03, -0.45}, {0.03, 0.45}}, 20), fr)
		for s in ([]f32{-1, 1}) {
			add(K_CHROME, prim_lathe({{0.036, -0.03}, {0.036, 0.03}, {0.02, 0.04}, {0, 0.04}}, 20), fr * T({0, s * 0.46, 0}) * R({1, 0, 0}, 0 if s > 0 else math.PI))
			add_box(K_STEEL, fr * T({0, s * 0.46, -0.03}), {0.03, 0.03, 0.06}, 0.003, occlude = false)
		}
		add_light(a, c, 2.6, 0.8, role = 0, flicker = fl)

		_, lrot, _, _ := arc(side * 2.66, 2.60, 0.52)
		lamp := arc_point(side * 2.66, 2.60, 0.52)
		b.lamps[i] = lamp
		lf := trs(lamp, lrot, 1)
		arm := []Vec3{xf_point(lf, {-side * 0.18, 0.17, -0.1}), xf_point(lf, {-side * 0.06, 0.19, -0.05}), xf_point(lf, {0, 0.17, 0}), xf_point(lf, {0, 0.125, 0})}
		add(K_DARKMET, prim_tube(arm, 0.009, 8), 1)
		add(K_DARKMET, prim_lathe({{0.065, 0.0}, {0.064, 0.012}, {0.03, 0.05}, {0.014, 0.06}, {0, 0.062}}, 24), lf * T({0, 0.065, 0}))
		for k in 0 ..< 8 {
			ang := f32(k) / 8 * math.TAU
			pts := make([dynamic]Vec3, context.temp_allocator)
			for j in 0 ..= 10 {
				t := f32(j) / 10
				rr := 0.064 * math.sin(math.PI * (0.15 + 0.85 * t)) + 0.012
				append(&pts, Vec3{math.cos(ang) * rr, 0.065 - t * 0.16, math.sin(ang) * rr})
			}
			add_detail(K_DARKMET, prim_tube(pts[:], 0.0022, 5), lf)
		}
		for yy in ([]f32{0.02, -0.04}) {
			rr := 0.064 * math.sin(math.PI * (0.15 + 0.85 * (0.065 - yy) / 0.16)) + 0.012
			add_detail(K_DARKMET, prim_tube(circle_points({0, yy, 0}, rr, {1, 0, 0}, {0, 0, 1}, 24), 0.0024, 5, closed = true), lf)
		}
		add_light(lamp, lamp, 3.0, WARM * 0.9, group = .Lamp_L if i == 0 else .Lamp_R)
		add_prop(.Lamp, i, "LAMP", lf, {0, -0.01, 0}, {0.08, 0.1, 0.08})
	}
}

@(private)
build_drawers :: proc() {
	b := &booth
	// drawer front: raised centre panel, chrome bar handle, label holder
	mb: Model_Builder
	mb_add(&mb, paint(PAINT_CABINET * 1.15), prim_box({0.72, 0.235, 0.022}, 0.005), T({0, 0, -0.011}))
	mb_add(&mb, paint(PAINT_CABINET * 1.05), prim_box({0.64, 0.17, 0.008}, 0.004), T({0, 0, 0.002}))
	mb_add(&mb, K_CHROME, prim_tube({{-0.13, 0.04, 0.004}, {-0.13, 0.04, 0.03}, {-0.12, 0.04, 0.038}, {0.12, 0.04, 0.038}, {0.13, 0.04, 0.03}, {0.13, 0.04, 0.004}}, 0.0065, 10))
	mb_add(&mb, K_CHROME, prim_box({0.10, 0.04, 0.004}, 0.0015), T({0, -0.035, 0.007}))
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 3, color = {1, 1, 1}}, prim_panel(0.088, 0.03), T({0, -0.035, 0.0092}))
	b.drawer = mb_finish(&mb, ao = false)
	mb = {}
	mb_add(&mb, K_STEEL, prim_box({0.012, 0.17, 0.5}, 0.002), T({-0.33, -0.01, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.012, 0.17, 0.5}, 0.002), T({0.33, -0.01, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.67, 0.012, 0.5}, 0.002), T({0, -0.09, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.67, 0.17, 0.012}, 0.002), T({0, -0.01, -0.515}))
	b.tray = mb_finish(&mb, ao = false)

	// contents: floppies, cassettes, a coiled cable, a manual
	items := Rng{state = 77}
	for i in 0 ..< 12 {
		mb = {}
		switch i % 4 {
		case 0:
			for k in 0 ..< 7 {
				col := Vec3{rng_range(&items, 0.02, 0.25), rng_range(&items, 0.02, 0.15), rng_range(&items, 0.03, 0.3)}
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = col}, prim_box({0.09, 0.09, 0.0033}, 0.001), T({-0.2 + f32(k) * 0.01, -0.035, -0.15 - f32(k) * 0.012}) * R({1, 0, 0}, -0.5))
			}
		case 1:
			for k in 0 ..< 5 {
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = {0.05, 0.05, 0.06}}, prim_box({0.1, 0.064, 0.013}, 0.002), T({0.12 - f32(k % 3) * 0.11, -0.077, -0.12 - f32(k / 3) * 0.08}) * R({1, 0, 0}, -math.PI / 2))
			}
		case 2:
			for k in 0 ..< 3 {
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.1, 0.01, 0.01}}, prim_tube(circle_points({0.1, -0.075 + f32(k) * 0.009, -0.25}, 0.08 - f32(k) * 0.006, {1, 0, 0}, {0, 0, 1}, 28), 0.0045, 6, closed = true))
			}
		case 3:
			mb_add(&mb, Mat_Key{effect = .Metal, kind = 0, color = {0.25, 0.04, 0.05}}, prim_box({0.21, 0.025, 0.29}, 0.003), T({-0.05, -0.07, -0.25}) * R({0, 1, 0}, 0.2))
		}
		b.drawer_items[i] = mb_finish(&mb, ao = false)
	}

	for side in ([]f32{-1, 1}) {
		for col in 0 ..< 2 {
			for row in 0 ..< 3 {
				idx := (0 if side < 0 else 6) + col * 3 + row
				fr := F(side * (0.99 + f32(col) * 0.77), 0.20 + f32(row) * 0.27, 0.80)
				b.drawers[idx] = fr
				add_box(K_BLACK, fr * T({0, 0, -0.021}), {0.75, 0.255, 0.004}, 0.001, occlude = false)
				add_prop(.Drawer, idx, "DRAWER", fr, {0, 0, 0}, {0.36, 0.12, 0.03})
			}
		}
	}

	// the vent: a frame, angled slats, a fan behind them, the glow behind the fan
	fr := F(0, 0.47, 0.80)
	b.fan_frame = fr
	for s in ([]f32{-1, 1}) {
		add_box(paint(PAINT_CABINET * 1.1), fr * T({s * 0.545, 0, -0.012}), {0.09, 0.74, 0.03}, 0.004)
		add_box(paint(PAINT_CABINET * 1.1), fr * T({0, s * 0.355, -0.012}), {1.0, 0.03, 0.03}, 0.004)
		add_box(K_BLACK, fr * T({s * 0.5, 0, -0.1}), {0.01, 0.68, 0.2}, 0.002, occlude = false)
		add_box(K_BLACK, fr * T({0, s * 0.34, -0.1}), {1.0, 0.01, 0.2}, 0.002, occlude = false)
	}
	add_box(K_BLACK, fr * T({0, 0, -0.2}), {1.0, 0.68, 0.02}, 0.002, occlude = false)
	append(&b.glow_faces, face(fr * T({0, 0, -0.188}), {0, 0}, 0.98, 0.66, 2, color = {1, 0.1, 0.6}, z = 0, extra_w = 1))
	// louvres: thin horizontal blades, open enough to see the fan glowing behind them
	for k in 0 ..< 12 {
		y := -0.30 + f32(k) * 0.055
		add_box(paint(PAINT_CABINET * 0.9), fr * T({0, y, -0.02}) * R({1, 0, 0}, -0.35), {1.0, 0.004, 0.034}, 0.0015, occlude = false)
	}
	add(K_DARKMET, prim_lathe({{0.29, -0.06}, {0.3, -0.05}, {0.3, 0.0}, {0.29, 0.005}}, 48), fr * T({0, 0, -0.1}) * Y2Z())
	add_prop(.Fan, 0, "FAN", fr, {0, 0, 0}, {0.5, 0.35, 0.03})
	add_light(xf_point(fr, {-0.4, 0, 0.1}), xf_point(fr, {0.4, 0, 0.1}), 1.4, 0.5, role = 0, group = .Fan)
}

@(private)
monitor_occluder :: proc(i: int) -> Occluder {
	s := &scene.workspaces[i].screen
	w, h := s.height * s.aspect, s.height
	bar := tv_bar(h)
	top := tv_top_bezel(h)
	return occluder_make(trs(s.pos, s.rot, 1) * T({-bar * 0.5, (top - BEZEL - CHIN) * 0.5, -0.12}), {w + 2 * BEZEL + bar, h + top + BEZEL + CHIN, 0.26})
}

// The CRT model for workspace i: bezel and tapered housing in one loft, a curved glass
// screen, a chin with a power button, LED and channel knob, a name plate, and feet or a
// pedestal down to the surface below.
@(private)
build_monitor :: proc(i: int) {
	b := &booth
	s := &scene.workspaces[i].screen
	slot := BOOTH_SLOTS[i]
	w, h := s.height * s.aspect, s.height
	// the housing: a bezel round the glass, wider on the left where the control bar is
	bar := tv_bar(h)
	top := tv_top_bezel(h) // taller than the others: it carries the strip of bulbs
	bw, bh := w + 2 * BEZEL + bar, h + top + BEZEL + CHIN
	oc := Vec2{-bar * 0.5, (top - BEZEL - CHIN) * 0.5}
	hr := min(0.008, h * 0.02) // the opening's corners: tight, like the windows' (tiling.odin screen_corner)
	depth := 0.36 * (0.6 + 0.4 * h / 0.62)
	mb: Model_Builder
	lip := tv_lip(h)
	bulge := h * TUBE_BULGE // the glass bows out like the phosphor behind it (tiling.odin screen_bulge)
	contours := []Contour {
		// the opening's walls widen going back (an undercut, like a picture frame's), so
		// from in front only the front edge shows: a camera looking into a straight-sided
		// opening sees its inner walls in perspective, as a dark band round the picture
		// The lip follows the glass: the faceplate's edge is level with the screen's plane at
		// the middle of each side and half the bulge further back at the corners, so the
		// opening's edge curves back with it and stands the same small step in front of the
		// picture all the way round (a flat lip leaves deep wells at the corners)
		{half = {w * 0.5 + lip * 0.6 + 0.035, h * 0.5 + lip * 0.6 + 0.035}, radius = hr + lip * 0.4 + 0.035, z = -0.02 - bulge * 0.5},
		{half = {w * 0.5 + lip * 0.6, h * 0.5 + lip * 0.6}, radius = hr + lip * 0.4, z = 0.010, dome = bulge * DOME_OPEN_K2},
		{half = {w * 0.5 + lip, h * 0.5 + lip}, radius = hr + lip * 0.67, z = 0.016, dome = bulge * DOME_OPEN_K2 * 0.6},
		{center = oc, half = {bw * 0.5 - 0.012, bh * 0.5 - 0.012}, radius = 0.03, z = 0.016, hard = true},
		{center = oc, half = {bw * 0.5 - 0.003, bh * 0.5 - 0.003}, radius = 0.035, z = 0.013},
		{center = oc, half = {bw * 0.5, bh * 0.5}, radius = 0.036, z = 0.006},
		{center = oc, half = {bw * 0.5, bh * 0.5}, radius = 0.036, z = -0.05, hard = true},
		{center = oc, half = {bw * 0.5 - 0.01, bh * 0.5 - 0.01}, radius = 0.034, z = -0.06},
		{center = oc + {0, 0.01}, half = {bw * 0.46, bh * 0.44}, radius = 0.05, z = -0.14, hard = true},
		{center = oc + {0, 0.03}, half = {bw * 0.31, bh * 0.3}, radius = 0.06, z = -depth},
	}
	mb_add(&mb, paint(PAINT_HOUSING), prim_loft(contours, cap_last = true))
	glass := prim_panel(w + lip * 1.2, h + lip * 1.2, 32, 24, bulge, dome = true) // fills the opening
	gb := builder_make()
	builder_merge(&gb, glass, T({0, 0, 0.002 - bulge})) // its apex stays 2 mm in front of the screen plane
	b.glass[i] = builder_mesh(&gb)

	cy := -h * 0.5 - (BEZEL + CHIN) * 0.5 - 0.006
	mb_add(&mb, K_DARKMET, prim_lathe({{0.016, 0}, {0.016, 0.002}, {0.012, 0.003}, {0, 0.003}}, 20), T({w * 0.5 - 0.02, cy, 0.016}) * Y2Z())
	mb_add(&mb, K_CHROME, prim_box({0.075, 0.018, 0.002}, 0.0008), T({-w * 0.5 + 0.045, cy, 0.017}))
	for k in 0 ..< 7 {
		mb_add(&mb, K_BLACK, prim_box({0.012, 0.004, 0.09}, 0.0015), T({oc.x + (f32(k) - 3) * bw * 0.07, oc.y + bh * 0.5 - 0.004, -0.12}) * R({1, 0, 0}, 0.25))
	}
	bottom := s.pos.y + oc.y - bh * 0.5
	gap := bottom - slot.rest
	if gap > 0.03 {
		mb_add(&mb, K_STEEL, prim_box({bw * 0.5, gap, 0.26}, 0.006), T({oc.x, oc.y - bh * 0.5 - gap * 0.5, -0.16}))
		mb_add(&mb, K_STEEL, prim_box({bw * 0.62, 0.012, 0.3}, 0.004), T({oc.x, oc.y - bh * 0.5 - gap + 0.006, -0.16}))
	} else if gap > 0.002 {
		for sx in ([]f32{-1, 1}) {
			mb_add(&mb, K_RUBBER, prim_box({0.05, gap, 0.05}, 0.004), T({oc.x + sx * bw * 0.32, oc.y - bh * 0.5 - gap * 0.5, -0.12}))
		}
	}
	tv_controls_build(&mb, i, w, h)
	world := trs(s.pos, s.rot, 1)
	mb_finish_baked(&mb, world, &b.monitor[i])

	label(world * T({-w * 0.5 + 0.045, cy, 0.0185}), {0, 0}, 0.011, 0, text = fmt.tprintf("NODE-%02d", i + 1), font = &ui.font_mono_bold, z = 0)
	add_prop(.Monitor_Power, i, fmt.aprintf("%02d %s / POWER", i + 1, slot.name), 1, {w * 0.5 - 0.02, cy, 0.022}, {0.016, 0.016, 0.012}, screen = i)
	add_prop(.Monitor_Channel, i, fmt.aprintf("%02d %s / CHANNEL", i + 1, slot.name), 1, {w * 0.5 - 0.1, cy, 0.024}, {0.018, 0.018, 0.016}, screen = i)
}
