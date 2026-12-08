// The devices on the shelves: rack units, speakers, the BT LINK unit, panels and meters.
package booth

import "core:math"
import "core:math/linalg"
import "core:slice"

@(private)
build_devices :: proc() {
	b := &booth
	row_y, row_d := f32(1.115), f32(0.46)

	// Radio: two-tone body, chrome face plate, LCD, tuning scale, knobs, grille, handle, antenna.
	b.radio = F(-1.90, row_y, row_d)
	b.radio_size = {0.58, 0.30, row_d}
	body(b.radio, 0.58, 0.30, row_d, PAINT_RADIO, 0.025)
	add_box(K_DARKMET, b.radio * T({0, 0, 0.001}), {0.55, 0.27, 0.002}, 0.001, occlude = false)
	b.lcd_face = face(b.radio, {-0.08, 0.05}, 0.30, 0.085, 1, z = 0.0035)
	window_frame(b.radio, {-0.08, 0.05}, 0.30, 0.085, glass = true)
	b.band_face = face(b.radio, {-0.08, -0.035}, 0.30, 0.04, 5, z = 0.003)
	face(b.radio, {-0.08, -0.105}, 0.32, 0.05, 7, z = 0.003)
	add_prop(.Radio_Tune, 0, "RADIO / TUNING", b.radio, {0.18, 0.04, 0.02}, {0.04, 0.04, 0.03})
	add_prop(.Radio_Volume, 0, "RADIO / VOLUME", b.radio, {0.18, -0.075, 0.015}, {0.025, 0.025, 0.025})
	add_prop(.Radio_Power, 0, "RADIO / POWER", b.radio, {0.245, -0.11, 0.01}, {0.015, 0.015, 0.02})
	handle := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 16 {
		a := f32(k) / 16 * math.PI
		append(&handle, Vec3{-0.22 * math.cos(a), 0.15 + 0.07 * math.sin(a), -0.23})
	}
	add(K_CHROME, prim_tube(handle[:], 0.009, 10), b.radio)
	add(K_CHROME, prim_tube({{0.24, 0.15, -0.35}, {0.33, 0.62, -0.42}}, 0.003, 6), b.radio)
	add(K_CHROME, prim_lathe({{0.008, 0}, {0.008, 0.012}, {0, 0.014}}, 10), b.radio * T({0.24, 0.149, -0.35}))

	// Patch panel, then the two tape decks.
	bt_unit(F(-1.345, row_y, row_d), 0.45, 0.30)
	for i in 0 ..< 2 {
		fr := F(-0.77 if i == 0 else -0.10, row_y, row_d)
		b.decks[i] = fr
		body(fr, 0.64, 0.30, row_d, PAINT_DECK, 0.01)
		// the cassette door on the left, the level display and tape counter on the right
		add_box(K_BLACK, fr * T({DECK_DOOR_X, 0.045, -0.012}), {0.40, 0.15, 0.02}, 0.004, occlude = false)
		b.cassettes[i] = face(fr, {DECK_DOOR_X, 0.045}, 0.36, 0.13, 8, color = {0.9, 0.85, 0.75}, z = 0.003)
		window_frame(fr, {DECK_DOOR_X, 0.045}, 0.40, 0.15, 0.008, glass = true)
		b.deck_levels[i] = face(fr, {0.222, 0.035}, 0.15, 0.115, 12, z = 0.003)
		window_frame(fr, {0.222, 0.035}, 0.15, 0.115, 0.005, glass = true)
		face(fr, {0.222, 0.118}, 0.08, 0.026, 6, z = 0.002)
		window_frame(fr, {0.222, 0.118}, 0.08, 0.026, 0.004)
		label(fr, {-0.215, 0.136}, 0.022, 0, text = "DECK A" if i == 0 else "DECK B", font = &ui.font_mono_bold)
		add_prop(.Deck, i, "TAPE DECK A" if i == 0 else "TAPE DECK B", fr, {0, -0.03, 0.02}, {0.32, 0.15, 0.04})
		// the fast-forward key skips to the next track (its box stands proud of the deck's)
		add_prop(.Deck_Next, i, "TAPE DECK A / NEXT" if i == 0 else "TAPE DECK B / NEXT", fr, {0.042, -0.09, 0.05}, {0.036, 0.026, 0.03})
	}

	// Server rack: ears with screws, four 1U units with handles and drive bays.
	{
		fr := F(0.725, row_y, row_d)
		body(fr, 0.95, 0.30, row_d, PAINT_DEVICE * 0.8, 0.004)
		for s in ([]f32{-1, 1}) {
			add_box(K_DARKMET, fr * T({s * 0.455, 0, 0.004}), {0.04, 0.29, 0.008}, 0.002)
			rivets(fr * T({s * 0.455, 0, 0.008}), {{0, -0.11}, {0, -0.04}, {0, 0.04}, {0, 0.11}}, 0, 0.005)
		}
		for u in 0 ..< 4 {
			y := -0.105 + f32(u) * 0.07
			add_box(paint(PAINT_DEVICE * (0.7 + 0.15 * f32(u % 2))), fr * T({0, y, 0.008}), {0.86, 0.066, 0.016}, 0.003)
			b.rack_faces[u] = face(fr * T({0, 0, 0.016}), {0, y}, 0.74, 0.06, 3, z = 0.0005)
			for s in ([]f32{-1, 1}) {
				add_detail(K_CHROME, prim_tube({{s * 0.40, y - 0.02, 0.016}, {s * 0.40, y - 0.02, 0.03}, {s * 0.40, y + 0.02, 0.03}, {s * 0.40, y + 0.02, 0.016}}, 0.004, 6), fr)
			}
		}
		add_prop(.Rack, 0, "SERVER RACK", fr, {0, 0, 0.02}, {0.47, 0.15, 0.03})
	}

	// Vent panel and a riveted blank at the end of the row.
	fr := F(1.455, row_y, row_d)
	body(fr, 0.45, 0.30, row_d, PAINT_DEVICE)
	face(fr, {0, 0}, 0.40, 0.25, 9, z = 0.001)
	fr = F(1.955, row_y, row_d)
	body(fr, 0.49, 0.30, row_d, PAINT_CABINET)
	rivets(fr, {{-0.22, -0.13}, {0.22, -0.13}, {-0.22, 0.13}, {0.22, 0.13}}, 0)

	// Middle row: speakers with panels above, VU meters, a channel strip.
	for side, i in ([]f32{-1, 1}) {
		sf := F(side * 1.99, 1.66, 0.42)
		b.speakers[i] = sf
		speaker(sf, 0.46, 0.46, 0.42)
		add_prop(.Speaker, i, "SPEAKER", sf, {0, -0.03, 0.01}, {0.2, 0.2, 0.04})
		top := F(side * 1.99, 2.07, 0.34)
		if side < 0 {
			lights_panel(top, 0.44, 0.30, 0.34)
		} else {
			knob_panel(top, 0.44, 0.30, "AUX")
		}
		// the stand under the speaker: narrower and set back, so the cabinet's chamfered
		// corners stand clear of it
		body(F(side * 1.99, 1.385, 0.30), 0.30, 0.07, 0.30, PAINT_DEVICE * 0.7)
	}
	vu_panel(F(-0.53, 1.57, 0.40), 0.38, 0.40, 0.40)

	// Top row fillers, the electrical box with the rain switch.
	knob_panel(F(-2.00, 2.60, 0.36), 0.42, 0.46, "MOD")
	// (no fillers between the top row's TVs: they are 16:9 now and fill the row)
	electrical_box(F(1.97, 2.58, 0.36), 0.50, 0.50, 0.36)

	// The nameplate on the header: a black box, neon lettering, a neon tube border.
	nf := F(0, 3.14, 0.79)
	add_box(K_BLACK, nf * T({0, 0, -0.015}), {1.40, 0.20, 0.03}, 0.006)
	append(&b.signs, Sign_Text{"sign.node", "WAYLAND NODE 07", &ui.font_mono_bold, xf_point(nf, {0, 0, 0.002}), frame_rot(nf), xf_dir(nf, {1, 0, 0}), 0.085, {0.1, 0.85, 1.0}, 5, 0})
	loop := make([dynamic]Vec3, context.temp_allocator)
	for p in circle_points({}, 1, {1, 0, 0}, {0, 1, 0}, 64) {
		q := Vec2{math.sign(p.x) * math.pow(abs(p.x), 0.2), math.sign(p.y) * math.pow(abs(p.y), 0.2)}
		append(&loop, xf_point(nf, {q.x * 0.665, q.y * 0.08, 0.008}))
	}
	for k in 0 ..< len(loop) do add_neon(loop[k], loop[(k + 1) % len(loop)], 0.004, 4, 1)

	// Cables, with plugs where they meet the structure.
	dark := Vec3{0.02, 0.02, 0.022}
	red := Vec3{0.12, 0.015, 0.015}
	blue := Vec3{0.015, 0.03, 0.08}
	cable(arc_point(-2.3, 3.0, 0.80), arc_point(-0.75, 2.98, 0.80), 0.16, 0.012, dark)
	cable(arc_point(-1.9, 3.0, 0.82), arc_point(-1.1, 3.0, 0.82), 0.10, 0.009, red)
	cable(arc_point(0.75, 2.98, 0.80), arc_point(2.3, 3.0, 0.80), 0.18, 0.012, dark)
	cable(arc_point(1.2, 3.0, 0.83), arc_point(2.0, 3.0, 0.83), 0.09, 0.008, blue)
	cable(arc_point(-2.25, 2.25, 0.5), arc_point(-1.75, 2.25, 0.5), 0.06, 0.008, red)
	for i in 0 ..< 4 {
		fi := f32(i)
		drop_cable(arc_point(-2.45, 3.2 - fi * 0.08, 0.3 + fi * 0.08), arc_point(-3.0 - fi * 0.1, 2.0, 0.6 + fi * 0.1), arc_point(-2.75 - fi * 0.12, 0.0, 0.9 + fi * 0.15), 0.010 + fi * 0.002, dark if i % 2 == 0 else red)
		// (down the booth's right side, clear of the drinks machine)
		drop_cable(arc_point(2.45, 3.15 - fi * 0.1, 0.35 + fi * 0.07), arc_point(2.5 + fi * 0.04, 1.6, 0.72), arc_point(2.42 + fi * 0.06, 0.0, 0.95 + fi * 0.1), 0.011, blue if i == 1 else dark)
	}
}

@(private = "file")
cable :: proc(a, b: Vec3, sag, radius: f32, color: Vec3) {
	pts := make([dynamic]Vec3, context.temp_allocator)
	for i in 0 ..= 28 {
		t := f32(i) / 28
		append(&pts, linalg.lerp(a, b, t) - Vec3{0, sag * 4 * t * (1 - t), 0})
	}
	add(Mat_Key{effect = .Metal, kind = 2, color = color}, prim_tube(pts[:], radius, 8), 1)
	for p in ([]Vec3{a, b}) do add_detail(K_DARKMET, prim_box({radius * 3, radius * 3, radius * 3}, 0.002), T(p))
}

@(private = "file")
drop_cable :: proc(a, ctrl, b: Vec3, radius: f32, color: Vec3) {
	pts := make([dynamic]Vec3, context.temp_allocator)
	for i in 0 ..= 36 do append(&pts, bezier2(a, ctrl, b, f32(i) / 36))
	add(Mat_Key{effect = .Metal, kind = 2, color = color}, prim_tube(pts[:], radius, 8), 1)
}

// Where a speaker's drivers sit on its front face.
SPEAKER_WOOFER  :: Vec3{0, -0.045, 0.004}
SPEAKER_WOOFER_SCALE :: 0.84 // the woofer's parts are modelled at 1; it sits well inside the opening
SPEAKER_TWEETER :: Vec3{0, 0.148, 0.004}
SPEAKER_PORTS   :: [2]Vec3{{-0.142, 0.148, 0.004}, {0.142, 0.148, 0.004}}

// A flat plate (normal +z) filling `rect` (x0, y0, x1, y1) around a round hole: a quad
// strip from the hole's edge out to the border along rays from its centre, with rays
// through the four corners so the corners are covered exactly.
@(private = "file")
plate_hole :: proc(rect: [4]f32, c: Vec2, r: f32) -> Builder {
	N :: 48
	angles: [N + 5]f32
	for i in 0 ..< N do angles[i] = f32(i) / N * math.TAU
	corners := [4]Vec2{{rect[0], rect[1]}, {rect[2], rect[1]}, {rect[2], rect[3]}, {rect[0], rect[3]}}
	for k in 0 ..< 4 {
		a := math.atan2(corners[k].y - c.y, corners[k].x - c.x)
		angles[N + k] = a if a >= 0 else a + math.TAU
	}
	slice.sort(angles[:N + 4])
	angles[N + 4] = angles[0] + math.TAU
	b := builder_make()
	size := Vec2{rect[2] - rect[0], rect[3] - rect[1]}
	for a in angles {
		dir := Vec2{math.cos(a), math.sin(a)}
		t := f32(1e9)
		if dir.x > 1e-6 do t = min(t, (rect[2] - c.x) / dir.x)
		if dir.x < -1e-6 do t = min(t, (rect[0] - c.x) / dir.x)
		if dir.y > 1e-6 do t = min(t, (rect[3] - c.y) / dir.y)
		if dir.y < -1e-6 do t = min(t, (rect[1] - c.y) / dir.y)
		for p in ([2]Vec2{c + dir * r, c + dir * t}) {
			append(&b.vertices, Vertex{pos = {p.x, p.y, 0}, normal = {0, 0, 1}, uv = {(p.x - rect[0]) / size.x, (p.y - rect[1]) / size.y}})
		}
	}
	for i in 0 ..< u32(len(angles) - 1) {
		k := i * 2
		append(&b.indices, k, k + 1, k + 3, k, k + 3, k + 2)
	}
	return b
}

// Speaker: an open tolex-covered cabinet with chrome corner caps, a gloss black baffle
// (cut out for the drivers) in a chrome frame, a woofer behind a gasket and screwed trim
// ring with a deep basket behind the cone, a dome tweeter in a flared waveguide and two
// flared bass-reflex ports. The cone, surround, tweeter dome and port glow are moving
// parts (booth_build_draws).
@(private = "file")
speaker :: proc(fr: Mat4, w, h, d: f32) {
	tolex := Mat_Key{effect = .Metal, kind = 2, color = {0.055, 0.05, 0.058}}
	// The cabinet: one rounded shell, not a box. Generous corners, a soft lip round the
	// front, sides that bow out a little, and a body that tapers towards the back.
	cr := min(w, h) * 0.16 // how far the chamfers cut in
	shell := []Contour {
		{half = {w * 0.5 - 0.042, h * 0.5 - 0.042}, radius = cr - 0.04, z = -0.03, hard = true, chamfer = true}, // the recess's floor, round the baffle
		{half = {w * 0.5 - 0.02, h * 0.5 - 0.02}, radius = cr - 0.016, z = -0.006, chamfer = true},        // the opening's edge
		{half = {w * 0.5 - 0.009, h * 0.5 - 0.009}, radius = cr - 0.006, z = 0.004, chamfer = true},        // the lip rolling over
		{half = {w * 0.5 - 0.002, h * 0.5 - 0.002}, radius = cr - 0.001, z = 0.002, chamfer = true},
		{half = {w * 0.5, h * 0.5}, radius = cr, z = -0.01, chamfer = true},
		{half = {w * 0.5 + 0.007, h * 0.5 + 0.004}, radius = cr + 0.006, z = -d * 0.35, chamfer = true}, // the bow
		{half = {w * 0.5 - 0.004, h * 0.5 - 0.006}, radius = cr + 0.004, z = -d * 0.8, chamfer = true},
		{half = {w * 0.42, h * 0.42}, radius = cr * 0.9, z = -d, hard = true, chamfer = true},
	}
	add(tolex, prim_loft(shell, cap_last = true), fr, {})
	append(&booth.occluders, occluder_make(fr * T({0, 0, -d * 0.5}), {w, h, d}))
	// the baffle, recessed: its square corners stay under the opening's sloped walls
	iw, ih := w * 0.5 - 0.04, h * 0.5 - 0.04
	split_y := f32(0.103)
	split_x := f32(0.084)
	baffle := fr * T({0, 0, -0.031})
	add(K_BLACK, plate_hole({-iw, -ih, iw, split_y}, SPEAKER_WOOFER.xy, 0.146 * SPEAKER_WOOFER_SCALE), baffle)
	add(K_BLACK, plate_hole({-iw, split_y, -split_x, ih}, SPEAKER_PORTS[0].xy, 0.033), baffle)
	add(K_BLACK, plate_hole({-split_x, split_y, split_x, ih}, SPEAKER_TWEETER.xy, 0.044), baffle)
	add(K_BLACK, plate_hole({split_x, split_y, iw, ih}, SPEAKER_PORTS[1].xy, 0.033), baffle)
	// a thin chrome trim following the rounded opening
	trim := make([dynamic]Vec3, context.temp_allocator)
	tw_, th_, tr := w * 0.5 - 0.021, h * 0.5 - 0.021, cr - 0.017
	for c in 0 ..< 4 {
		cx := tw_ - tr if c == 0 || c == 3 else -(tw_ - tr)
		cy := th_ - tr if c < 2 else -(th_ - tr)
		a0 := f32(c) * math.PI * 0.5
		for k in 0 ..= 1 { // a chamfer: the two ends of the cut
			a := a0 + f32(k) * math.PI * 0.5
			append(&trim, Vec3{cx + tr * math.cos(a), cy + tr * math.sin(a), 0})
		}
	}
	add_detail(K_CHROME, prim_tube(trim[:], 0.0022, 6, closed = true), fr * T({0, 0, -0.004}))
	// rubber feet
	for sx in ([]f32{-1, 1}) {
		add_detail(K_RUBBER, prim_lathe({{0.018, 0}, {0.018, 0.008}, {0.014, 0.012}, {0, 0.012}}, 16), fr * T({sx * w * 0.3, -h * 0.5 - 0.002, -d * 0.4}) * R({1, 0, 0}, math.PI))
	}
	// woofer: basket, gasket, trim ring and screws
	wf := fr * T(SPEAKER_WOOFER) * S(SPEAKER_WOOFER_SCALE)
	add(K_DARKMET, prim_lathe({{0.146, 0.0}, {0.13, -0.03}, {0.06, -0.07}, {0, -0.075}}, 40), wf * Y2Z())
	add(K_RUBBER, prim_lathe({{0.162, 0.002}, {0.162, 0.005}, {0.143, 0.005}, {0.143, 0.002}}, 48), wf * Y2Z())
	add(K_CHROME, prim_tube(circle_points({}, 0.155, {1, 0, 0}, {0, 1, 0}, 64), 0.0055, 8, closed = true), wf * T({0, 0, 0.006}))
	for k in 0 ..< 8 {
		a := (f32(k) + 0.5) / 8 * math.TAU
		add_detail(K_DARKMET, prim_lathe({{0.0045, 0}, {0.004, 0.003}, {0, 0.004}}, 8), wf * T({0.155 * math.cos(a), 0.155 * math.sin(a), 0.011}) * Y2Z())
	}
	// tweeter: a flared black waveguide with a chrome rim
	tw := fr * T(SPEAKER_TWEETER)
	add(K_BLACK, prim_lathe({{0.045, 0.003}, {0.04, 0.0}, {0.031, -0.006}, {0.023, -0.012}, {0.0, -0.013}}, 40), tw * Y2Z())
	add(K_CHROME, prim_tube(circle_points({}, 0.045, {1, 0, 0}, {0, 1, 0}, 40), 0.0025, 6, closed = true), tw * T({0, 0, 0.004}))
	// bass-reflex ports: flared rubber mouths into dark tubes
	for pc in SPEAKER_PORTS {
		pf := fr * T(pc)
		add(K_RUBBER, prim_lathe({{0.033, 0.004}, {0.031, 0.0}, {0.026, -0.005}, {0.024, -0.012}, {0.024, -0.09}, {0, -0.09}}, 28), pf * Y2Z())
		add(K_CHROME, prim_tube(circle_points({}, 0.034, {1, 0, 0}, {0, 1, 0}, 28), 0.002, 6, closed = true), pf * T({0, 0, 0.004}))
	}
	label(fr, {0, -h * 0.5 + 0.011}, 0.012, 0, text = "夜 AUDIO", font = &ui.font_cjk, z = 0.006) // on the lip, below the woofer
}

// A panel with a 7-segment readout, knobs, toggle switches and a label.
@(private = "file")
knob_panel :: proc(fr: Mat4, w, h: f32, name: string) {
	body(fr, w, h, 0.34, PAINT_DEVICE)
	dh := min(h * 0.2, 0.07)
	face(fr, {0, h * 0.3}, w * 0.72, dh, 6, z = 0.002)
	window_frame(fr, {0, h * 0.3}, w * 0.72, dh, 0.005)
	n := 3 if w > 0.3 else 2
	for k in 0 ..< n do static_knob(fr * T({(f32(k) - f32(n - 1) * 0.5) * w * 0.3, -h * 0.02, 0}) * R({0, 0, 1}, rnd(-2, 2)))
	for k in 0 ..< 2 do toggle(fr * T({(f32(k) - 0.5) * w * 0.4, -h * 0.3, 0}), rnd(-0.5, 0.5))
	label(fr, {-w * 0.5 + 0.04, h * 0.5 - 0.025}, 0.02, 0, text = name, font = &ui.font_mono_bold)
}

// BT LINK: where Bluetooth headphones connect (bluetooth.odin). A fluorescent display shows
// the device the SELECT knob is on and its state; LINK connects or disconnects it (pairing
// a new set first), SCAN searches for sets in pairing mode. Blue LEDs show the link and the
// search, and a neon headphones sign lights while a set is connected.
@(private = "file")
bt_unit :: proc(fr: Mat4, w, h: f32) {
	b := &booth
	b.bt_frame = fr
	body(fr, w, h, 0.34, Vec3{0.06, 0.065, 0.085})
	label(fr, {-w * 0.5 + 0.06, h * 0.5 - 0.024}, 0.02, 0, text = "BT LINK", font = &ui.font_mono_bold)
	// the display: smoked glass over a dot grid, in a chrome frame
	add_box(K_BLACK, fr * T({0, BT_DISPLAY_Y, -0.008}), {BT_DISPLAY_W + 0.02, BT_DISPLAY_H + 0.02, 0.02}, 0.004, occlude = false)
	face(fr, {0, BT_DISPLAY_Y}, BT_DISPLAY_W, BT_DISPLAY_H, 10, z = 0.003, param = {1, 0, 0, 0})
	window_frame(fr, {0, BT_DISPLAY_Y}, BT_DISPLAY_W, BT_DISPLAY_H, 0.006, glass = true)
	// the whole unit: a click from the booth zooms in on it; the controls stand in front
	add_prop(.Bt_Unit, 0, "BT LINK", fr, {0, 0, 0.008}, {w * 0.5, h * 0.5, 0.012})
	// controls, with their legends under them
	add_prop(.Bt_Select, 0, "BLUETOOTH / SELECT", fr, {BT_KNOB_X, BT_CONTROL_Y, 0.015}, {0.025, 0.025, 0.025})
	add_prop(.Bt_Link, 0, "BLUETOOTH / LINK", fr, {BT_LINK_X, BT_CONTROL_Y, 0.01}, {0.018, 0.018, 0.02})
	add_prop(.Bt_Scan, 0, "BLUETOOTH / SCAN", fr, {BT_SCAN_X, BT_CONTROL_Y, 0.01}, {0.018, 0.018, 0.02})
	for c in ([]struct{x: f32, text: string}{{BT_KNOB_X, "SELECT"}, {BT_LINK_X, "LINK"}, {BT_SCAN_X, "SCAN"}}) {
		label(fr, {c.x, BT_CONTROL_Y - 0.042}, 0.013, 0, text = c.text, font = &ui.font_mono_bold)
	}
	rivets(fr * T({0, 0, 0.002}), {{-w * 0.5 + 0.015, h * 0.5 - 0.015}, {w * 0.5 - 0.015, h * 0.5 - 0.015}, {-w * 0.5 + 0.015, -h * 0.5 + 0.015}, {w * 0.5 - 0.015, -h * 0.5 + 0.015}}, 0, 0.004)
}

BT_DISPLAY_Y :: f32(0.035)
BT_DISPLAY_W :: f32(0.39)
BT_DISPLAY_H :: f32(0.105)
BT_CONTROL_Y :: f32(-0.075)
BT_KNOB_X    :: f32(-0.13)
BT_LINK_X    :: f32(0.03)
BT_SCAN_X    :: f32(0.14)
BT_BLUE      :: Vec3{0.15, 0.45, 1.0}

index_of_device :: proc(snap: ^Bt_Snapshot, mac: string) -> int {
	for d, i in snap.devices do if d.mac == mac do return i
	return 0
}

// Zooms the camera in on the BT LINK unit, straight on and close enough that it fills the
// view (like looking into a drawer). Any other flight ends it.
bt_zoom :: proc() {
	b := &booth
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	tan_v := math.tan(f32(FOV_Y) * 0.5)
	dist := max(0.27 / (tan_v * aspect), 0.19 / tan_v) // the unit (0.45 x 0.30) and a little around it
	eye := xf_point(b.bt_frame, {0, 0.01, dist})
	target := xf_point(b.bt_frame, {0, 0, 0})
	scene_look_at(eye, target)
	b.bt_view = true
}

bt_leave :: proc() {
	booth.bt_view = false
	scene_go_to(-1)
}

bt_view_active :: proc() -> bool {
	return booth.bt_view && scene_looking_at()
}

// The device the SELECT knob is on (the first one when it has gone away).
bt_selected :: proc(snap: ^Bt_Snapshot) -> (Bt_Device, bool) {
	if len(snap.devices) == 0 do return {}, false
	for d in snap.devices do if d.mac == booth.bt_mac do return d, true
	return snap.devices[0], true
}

// A bat-handle toggle switch: hex nut and an angled chrome lever.
@(private = "file")
toggle :: proc(fr: Mat4, tilt: f32) {
	add_detail(K_CHROME, prim_lathe({{0.009, 0}, {0.009, 0.004}, {0.006, 0.006}, {0, 0.006}}, 6), fr * Y2Z())
	add_detail(K_CHROME, prim_lathe({{0.0025, 0}, {0.0022, 0.02}, {0.0035, 0.024}, {0, 0.026}}, 10), fr * R({1, 0, 0}, tilt) * Y2Z())
}

// LIGHTS panel: a big rotary selector for the neon colour scheme (knob and LEDs are live).
@(private = "file")
lights_panel :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, PAINT_DEVICE)
	label(fr, {-w * 0.5 + 0.045, h * 0.5 - 0.03}, 0.022, 0, text = "LIGHTS", font = &ui.font_mono_bold)
	booth.lights_prop = add_prop(.Lights, 0, "LIGHTS", fr, {0, -0.02, 0.02}, {0.05, 0.05, 0.03})
	toggle(fr * T({w * 0.33, -0.08, 0}), 0.4)
	toggle(fr * T({-w * 0.33, -0.08, 0}), -0.4)
}

// Electrical box: a door with hinges, a hazard sticker and the rotary RAIN switch.
@(private = "file")
electrical_box :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, Vec3{0.12, 0.10, 0.06})
	add_box(paint(Vec3{0.14, 0.12, 0.07}), fr * T({0, 0, 0.006}), {w - 0.05, h - 0.05, 0.012}, 0.005, occlude = false)
	add_box(K_CHROME, fr * T({-w * 0.5 + 0.03, 0.12, 0.016}), {0.012, 0.06, 0.012}, 0.003, occlude = false)
	add_box(K_CHROME, fr * T({-w * 0.5 + 0.03, -0.12, 0.016}), {0.012, 0.06, 0.012}, 0.003, occlude = false)
	label(fr, {0.08, 0.12}, 0.11, 1, w = 0.12, z = 0.013)
	label(fr, {0.0, -0.17}, 0.026, 0, text = "RAIN", font = &ui.font_mono_bold, z = 0.013)
	booth.rain_prop = add_prop(.Rain, 0, "RAIN", fr, {0.0, -0.06, 0.03}, {0.045, 0.045, 0.03})
}

// Two analog VU meters behind glass in chrome bezels, four knobs below.
@(private = "file")
vu_panel :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, PAINT_DEVICE)
	dials := [2]struct{numbers: []string, unit, sub: string} {
		{{"0", "50", "100", "150", "200", "250"}, "VOLTS", "AC  CLASS 1.5"},
		{{"0", "1", "2", "3", "4", "5"}, "AMPS", "DC  CLASS 1.5"},
	}
	for i in 0 ..< 2 {
		c := Vec2{(f32(i) - 0.5) * w * 0.48, h * 0.17}
		add_box(K_BLACK, fr * T({c.x, c.y, -0.008}), {w * 0.44, h * 0.42, 0.012}, 0.003, occlude = false)
		booth.vu_faces[i] = face(fr, c, w * 0.42, h * 0.4, 4, color = {0.85, 0.74, 0.5}, z = 0.002)
		booth.faces[booth.vu_faces[i]].texture = meter_dial(dials[i].numbers, dials[i].unit, dials[i].sub)
		window_frame(fr, c, w * 0.42, h * 0.4, 0.007, glass = true)
	}
	for k in 0 ..< 4 do static_knob(fr * T({(f32(k) - 1.5) * w * 0.22, -h * 0.3, 0}) * R({0, 0, 1}, rnd(-2, 2)))
}

// The printing on a panel meter's dial, as a texture whose alpha is ink: the scale's
// numbers inside the arc, the unit, and the maker's small print. The arc itself, its
// ticks and the needle are drawn by the shader (booth.slang device_face kind 4), which
// places the scale on the same circle: its pivot at (0.5, 0.12), radius 0.62, +-0.72 rad.
@(private = "file")
meter_dial :: proc(numbers: []string, unit, sub: string) -> Texture_Handle {
	N :: 512
	img := make([]u32, N * N, context.temp_allocator)
	blit :: proc(img: []u32, f: ^Font, text: string, px, cx, cy: f32) {
		pix, w, h := text_image(f, text, px, 2, context.temp_allocator)
		if pix == nil do return
		x0, y0 := i32(cx) - w / 2, i32(cy) - h / 2
		for y in 0 ..< h {
			for x in 0 ..< w {
				ix, iy := x0 + x, y0 + y
				if ix < 0 || iy < 0 || ix >= N || iy >= N do continue
				a := pix[y * w + x] >> 24
				dst := &img[iy * N + ix]
				if a > dst^ >> 24 do dst^ = a << 24 | a << 16 | a << 8 | a
			}
		}
	}
	// (u, v from the bottom) -> image pixels (rows from the top)
	at :: proc(u, v: f32) -> (f32, f32) { return u * N, (1 - v) * N }
	n := len(numbers)
	for k in 0 ..< n {
		a := -0.72 + 1.44 * f32(k) / f32(max(n - 1, 1))
		x, y := at(0.5 + math.sin(a) * 0.5, 0.12 + math.cos(a) * 0.5)
		blit(img, &ui.font_bold, numbers[k], 30, x, y)
	}
	x, y := at(0.5, 0.36)
	blit(img, &ui.font_bold, unit, 46, x, y)
	x, y = at(0.5, 0.27)
	blit(img, &ui.font_regular, sub, 20, x, y)
	x, y = at(0.5, 0.95)
	blit(img, &ui.font_regular, "WAYLAND INSTRUMENT CO.", 16, x, y)
	tex := texture_create(N, N, opaque = false)
	texture_upload(tex, raw_data(img), N * 4, N, N)
	return tex
}
