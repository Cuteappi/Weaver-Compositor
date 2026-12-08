// Each TV's controls: the bulbs, the knobs, the name plate, the control bar, the title strip.
package booth

import "core:fmt"
import "core:strings"
import "core:math"
import "core:math/linalg"
import "core:unicode/utf8"

// ---------------------------------------------------------------------------- the TV's controls
//
// Every CRT carries its workspace's state on its own frame, in a strip above the glass
// and a bar down its left side, so that docked (the camera keeps them in view, see
// tiling.odin dock_frame) they are your status bar, and from the overview every TV tells
// you about its workspace.
//
//   top     a name plate (click: back to the booth), a row of marquee bulbs, one per
//           workspace (lit: the one you are on; glowing: it has windows; click one to
//           change channel), and a red LED clock
//           the window count, and a vacuum-fluorescent display with the focused
//           window's title (and messages)
//   left    a thin bar, its legends written top to bottom: three jewel lamps for the
//           layout (click one to pick it), two knobs, MODE (plain or CRT) and DOT (the
//           CRT's pixel size), and the GLARE button (the glass's reflections: full, low, off)
//
// Everything is sized from the glass height, so the strips look alike on every TV.

// The sloped lip between the glass and the bezel's face (m).
tv_lip :: proc(h: f32) -> f32 {
	return 0.008 * clamp(h / 0.42, 0.6, 1)
}

// The height of a strip of controls (m).
tv_band :: proc(h: f32) -> f32 {
	return max(0.07 * h, 0.014)
}

// How much frame the docked camera keeps in view above and below the glass (m), at the
// depth of the frame's face (TV_FACE_Z in front of the glass).
tv_frame_strip :: proc(h: f32) -> f32 {
	return tv_lip(h) * 0.6 + 0.002 + tv_band(h) + 0.004 // the strip, and the housing's edge just past it
}

// Centre height (local y) of the top strip; the bottom strip is its mirror.
@(private = "file")
tv_strip_y :: proc(h: f32) -> f32 {
	return h * 0.5 + tv_lip(h) * 0.6 + 0.002 + tv_band(h) * 0.5 // right above the opening
}

// Where the TV's controls sit (local x, y on the frame), shared by building and drawing.
// The top strip carries the name plate, the window count, the bulbs and the channel
// readout. A thin bar down the left side is a vertical title bar: the app's icon and the
// focused window's title written top to bottom, and under it the layout lamps and the
// MODE, DOT and GLARE controls, each showing its setting.
@(private = "file")
Tv_Layout_Spots :: struct {
	plate_x, plate_w:    f32,
	count_x:             f32,
	bulb_x0, bulb_gap:   f32,
	bulb_r:              f32,
	clock_x, clock_w:    f32,
	// the left bar (sized from its width u)
	bar_x, bar_w:        f32,
	icon_y, icon_s:      f32,
	title_top, title_bottom: f32, // the title display's extent
	lamp_y0, lamp_step:  f32,
	mode_y, dot_y:       f32,
	glare_y:             f32,
	knob_r:              f32,
	legend_h:            f32, // letter height of the bar's text (across the bar)
}

@(private = "file")
tv_spots :: proc(w, h: f32) -> Tv_Layout_Spots {
	bd := tv_band(h)
	lip := tv_lip(h)
	p: Tv_Layout_Spots
	u := tv_bar(h)
	p.bar_w = u
	p.bar_x = -w * 0.5 - lip - u * 0.5
	// top strip, left to right
	p.plate_w = bd * 3.0
	p.plate_x = p.bar_x - u * 0.5 + bd * 0.1 + p.plate_w * 0.5
	p.count_x = p.plate_x + p.plate_w * 0.5 + bd * 0.6
	p.bulb_r = bd * 0.36
	p.bulb_gap = bd * 0.95
	p.bulb_x0 = -p.bulb_gap * f32(MAX_WORKSPACES - 1) * 0.5
	p.clock_w = bd * 2.6
	p.clock_x = w * 0.5 - bd * 0.3 - p.clock_w * 0.5
	// the bar, from the bottom up: GLARE, DOT and MODE (a knob over its setting), the
	// three layout lamps; the icon at the top and the title filling what is left between
	p.knob_r = u * 0.3
	p.legend_h = u * 0.36
	block := u * 1.85
	p.glare_y = -h * 0.5 + u * 1.15
	p.dot_y = p.glare_y + block
	p.mode_y = p.dot_y + block
	p.lamp_step = u * 1.05
	p.lamp_y0 = p.mode_y + u * 0.75 + p.lamp_step * 3 // the top lamp
	p.icon_s = u * 0.62 // the icon's little screen (the icon itself is a little smaller)
	p.icon_y = h * 0.5 - u * 0.25 - p.icon_s * 0.5
	p.title_top = p.icon_y - p.icon_s * 0.5 - u * 0.2
	p.title_bottom = p.lamp_y0 + u * 0.55
	return p
}

// The width of the control bar down a TV's left side (m).
tv_bar :: proc(h: f32) -> f32 {
	return max(h * 0.06, 0.013)
}

// The bezel above the glass: tall enough for the strip of bulbs (m).
tv_top_bezel :: proc(h: f32) -> f32 {
	return max(BEZEL, tv_lip(h) * 0.6 + 0.002 + tv_band(h) + 0.025) // reaches past the top of the docked view
}

// How much of the TV the docked camera keeps in view around the glass, at the depth of
// the frame's face: left (the control bar), right, top (the strip of bulbs) and bottom
// (just past the glass: the chin below stays out of the way).
tv_dock_frame :: proc(w, h: f32) -> (left, right, top, bottom: f32) {
	lip := tv_lip(h)
	left = w * 0.5 + lip + tv_bar(h) + 0.006
	right = w * 0.5 + lip + 0.006
	top = h * 0.5 + tv_frame_strip(h)
	bottom = h * 0.5 + lip + 0.004
	return
}

// The fixed parts: the plate, chrome bulb sockets and lamp bezels, the display windows'
// frames. The model is in the monitor's local space (glass centre, +z towards you).
@(private)
tv_controls_build :: proc(mb: ^Model_Builder, i: int, w, h: f32) {
	bd := tv_band(h)
	p := tv_spots(w, h)
	yt := tv_strip_y(h)
	z := f32(0.016)
	// name plate: brushed aluminium on two rivets
	mb_add(mb, K_CHROME, prim_box({p.plate_w, bd * 0.72, 0.0016}, 0.0006), T({p.plate_x, yt, z + 0.0008}))
	for sx in ([]f32{-1, 1}) {
		mb_add(mb, K_DARKMET, prim_lathe({{bd * 0.06, 0}, {bd * 0.05, bd * 0.03}, {0, bd * 0.04}}, 10), T({p.plate_x + sx * (p.plate_w * 0.5 - bd * 0.14), yt, z + 0.0016}) * Y2Z())
	}
	// bulb sockets: a brass screw base in a dark collar
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		r := p.bulb_r
		mb_add(mb, K_RUBBER, prim_lathe({{r * 1.2, 0}, {r * 1.2, r * 0.12}, {r * 1.05, r * 0.2}, {r * 0.8, r * 0.2}}, 20), T({x, yt, z}) * Y2Z())
		mb_add(mb, K_BRASS, prim_lathe({{r * 0.62, r * 0.15}, {r * 0.62, r * 0.25}, {r * 0.54, r * 0.31}, {r * 0.62, r * 0.38}, {r * 0.54, r * 0.44}, {r * 0.62, r * 0.51}, {r * 0.52, r * 0.58}, {r * 0.48, r * 0.6}}, 16), T({x, yt, z}) * Y2Z())
	}
	// display windows: a chrome bezel around each
	bezel :: proc(mb: ^Model_Builder, x, y, w, h, z: f32) {
		t := min(w, h) * 0.09 // from the narrow side: the bar's tall title display too
		mb_add(mb, K_DARKMET, prim_box({w + 2 * t, t, 0.002}, 0.0006), T({x, y + h * 0.5 + t * 0.5, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({w + 2 * t, t, 0.002}, 0.0006), T({x, y - h * 0.5 - t * 0.5, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({t, h, 0.002}, 0.0006), T({x - w * 0.5 - t * 0.5, y, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({t, h, 0.002}, 0.0006), T({x + w * 0.5 + t * 0.5, y, z + 0.001}))
	}
	bezel(mb, p.clock_x, yt, p.clock_w, bd * 0.74, z)
	bezel(mb, p.count_x, yt, bd * 0.9, bd * 0.66, z)
	// the bar: the icon's little screen and the title display's window, jewel lamp bezels
	bezel(mb, p.bar_x, p.icon_y, p.icon_s, p.icon_s, z)
	bezel(mb, p.bar_x, (p.title_top + p.title_bottom) * 0.5, p.bar_w * 0.8, p.title_top - p.title_bottom, z)
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		r := p.bar_w * 0.12
		mb_add(mb, K_CHROME, prim_lathe({{r * 1.6, 0}, {r * 1.6, r * 0.3}, {r * 1.2, r * 0.45}, {r * 1.05, r * 0.3}}, 16), T({p.bar_x, y, z}) * Y2Z())
	}

	slot := BOOTH_SLOTS[i]
	add_prop(.Tv_Plate, i, fmt.aprintf("%02d %s / NAME PLATE", i + 1, slot.name), 1, {p.plate_x, yt, z + 0.004}, {p.plate_w * 0.5, bd * 0.4, 0.008}, screen = i)
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		add_prop(.Tv_Bulb, k, fmt.aprintf("%02d %s / BULB %d · %s", i + 1, slot.name, k + 1, BOOTH_SLOTS[k].name), 1, {x, yt, z + 0.004}, {p.bulb_gap * 0.5, bd * 0.5, 0.01}, screen = i)
	}
	names := [3]string{"DWINDLE", "MASTER", "FLOATING"}
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		add_prop(.Tv_Layout, l, fmt.aprintf("%02d %s / LAYOUT %s", i + 1, slot.name, names[l]), 1, {p.bar_x, y - p.bar_w * 0.15, z + 0.004}, {p.bar_w * 0.5, p.lamp_step * 0.5, 0.01}, screen = i)
	}
	knob_half := Vec3{p.bar_w * 0.5, p.bar_w * 0.85, 0.012}
	add_prop(.Tv_Mode, i, fmt.aprintf("%02d %s / MODE", i + 1, slot.name), 1, {p.bar_x, p.mode_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
	add_prop(.Tv_Dot, i, fmt.aprintf("%02d %s / DOT", i + 1, slot.name), 1, {p.bar_x, p.dot_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
	add_prop(.Tv_Glare, i, fmt.aprintf("%02d %s / GLARE", i + 1, slot.name), 1, {p.bar_x, p.glare_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
}

// The prop of `kind` and `index` on monitor `screen`: how hovered it is.
@(private = "file")
tv_hover :: proc(kind: Prop_Kind, index, screen: int) -> f32 {
	for &p in booth.props do if p.kind == kind && p.index == index && p.screen == screen do return p.hover
	return 0
}

// Emissive text on a monitor's frame: `x`, `y` in its local space.
@(private = "file")
tv_text :: proc(out: ^[dynamic]Draw, s: ^Screen, id: string, font: ^Font, text: string, px: f32, x, y, height: f32, align: Align, color: Vec3, intensity: f32, mode: f32 = 2) {
	world_text(out, id, font, text, px, s.pos + s.right * x + s.up * y + s.normal * 0.0185, s.rot, s.right, height, align, color, intensity, mode, 0)
}

// The same, written top to bottom (the letters turned a quarter clockwise), starting at
// `x`, `y`: the legends in a TV's thin control bar. The capitals are centred on `x` (not
// the line box, whose descender room would push them off the lamp or knob above).
@(private = "file")
tv_text_down :: proc(out: ^[dynamic]Draw, s: ^Screen, id: string, font: ^Font, text: string, px: f32, x, y, height: f32, color: Vec3, intensity: f32, mode: f32 = 1) {
	rot := s.rot * quat_axis_angle({0, 0, 1}, -math.PI / 2)
	letter_up := linalg.mul(rot, Vec3{0, 1, 0}) // the way the letters' tops point
	origin := s.pos + s.right * x + s.up * y + s.normal * 0.0185 - letter_up * (font_caps_shift(font) * height)
	world_text(out, id, font, text, px, origin, rot, -s.up, height, .Left, color, intensity, mode, 0)
}

VFD_CYAN  :: Vec3{0.35, 1.0, 0.82}

// The GLARE button's settings: how much the glass reflects.
GLARE_STEP :: f32(0.05) // one click (or wheel notch) of the GLARE knob

// Turns a TV's GLARE knob by `steps` clicks, 0..100%.
screen_step_glare :: proc(s: ^Screen, steps: int) {
	s.glare = clamp(math.round((s.glare + f32(steps) * GLARE_STEP) * 100) / 100, 0, 1)
	osd_show(fmt.tprintf("GLARE %d%%", int(math.round(s.glare * 100))))
}
LED_RED   :: Vec3{1.0, 0.07, 0.03}
BULB_WARM :: Vec3{1.0, 0.56, 0.22}
LAMP_AMBER :: Vec3{1.0, 0.42, 0.05}

// The moving and glowing parts of a TV's controls, from the workspace's state.
@(private)
tv_controls_draw :: proc(solid, trans, glow: ^[dynamic]Draw, ws: ^Workspace, i: int, world: Mat4, power: f32) {
	b := &booth
	s := &ws.screen
	w, h := s.height * s.aspect, s.height
	bd := tv_band(h)
	p := tv_spots(w, h)
	yt := tv_strip_y(h)
	z := f32(0.016)
	on := power > 0.5

	// the name plate's engraving
	append(solid, Draw {
		mesh = &scene.quad, model = world * T({p.plate_x, yt, z + 0.0017}) * S({p.plate_w * 0.8, bd * 0.42, 1}),
		color = {1, 1, 1, 1}, texture = ui_text_texture(fmt.tprintf("tv.plate.%d", i), &ui.font_mono_bold, fmt.tprintf("%02d %s", i + 1, ws.name), 64).texture,
		effect = .Metal, opacity = 1, extra = {3, 0, 0}, uv_rect = {4, 0, 0, 0}, highlight = tv_hover(.Tv_Plate, i, i),
	})

	// bulbs: the filament glows from dull red to orange-white as it heats, light fills the
	// glass around it, and the globe catches the booth's reflections
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		heat := b.bulb_heat[k] * power
		hv := tv_hover(.Tv_Bulb, k, i)
		r := p.bulb_r
		m := world * T({x, yt, z}) * S({r, r, r})
		if heat > 0.03 {
			col := linalg.lerp(Vec3{1.0, 0.18, 0.02}, BULB_WARM, min(heat * 1.3, 1))
			append(solid, Draw{mesh = &b.filament, model = m, color = {col.r, col.g, col.b, 1}, effect = .Neon, intensity = 0.5 + heat * heat * 16, opacity = 1, highlight = hv})
			// light filling the glass, and a soft halo around it
			centre := xf_point(world, {x, yt, z + r * 1.75})
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(centre, Vec2(r * 2.4)), color = {col.r, col.g * 0.85, col.b * 0.6, 1},
				effect = .Glow, intensity = heat * 3.5, opacity = 1, blend = .Additive, no_depth_write = true,
			})
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(centre, Vec2(r * (5 + 3 * heat))), color = {col.r, col.g * 0.7, col.b * 0.4, 1},
				effect = .Glow, intensity = heat * 0.9, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		} else {
			append(solid, key_draw(K_DARKMET, &b.filament, m, hv))
		}
		append(trans, key_draw(K_GLASS, &b.globe, m, hv))
	}

	// the clock: a seven-segment LED readout behind smoked red glass, the colon blinking
	// (booth.slang device_face kind 15 draws the segments)
	{
		now := local_time_string("%H%M")
		hh := f32((int(now[0]) - '0') * 10 + int(now[1]) - '0')
		mm := f32((int(now[2]) - '0') * 10 + int(now[3]) - '0')
		colon := f32(1) if math.mod(scene.time, 1) < 0.5 else 0
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.clock_x, yt, z + 0.0012}) * S({p.clock_w, bd * 0.74, 1}),
			color = {0.05, 0.004, 0.003, 1}, effect = .Device, opacity = 1, extra = {15, 0, 0},
			uv_rect = {hh, mm, colon, 1 if on else 0},
		})
	}

	// the bar: layout lamps, each with its letter under it
	letters := [3]string{"D", "M", "F"}
	legend := Vec3{0.9, 0.85, 0.8}
	// the legends: small, like the printing on a set's case (the panel face is wide, so a
	// little smaller than the old mono lettering keeps "100%" on the bar)
	lh := p.legend_h * 0.8 * font_caps_height(&ui.font_mono_bold) / font_caps_height(&ui.font_panel)
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		lit := on && int(s.layout) == l
		hv := tv_hover(.Tv_Layout, l, i)
		m := world * T({p.bar_x, y, z + 0.0004}) * Y2Z() * S(p.bar_w * 0.12 / 0.0045)
		append(solid, Draw{mesh = &b.led, model = m, color = {LAMP_AMBER.r, LAMP_AMBER.g, LAMP_AMBER.b, 1}, effect = .Neon, intensity = 7 if lit else 0.25, opacity = 1, highlight = hv})
		if on do tv_text_down(glow, s, fmt.tprintf("tv.lay.%d.%d", i, l), &ui.font_panel, letters[l], 48, p.bar_x, y - p.bar_w * 0.26, lh * 0.9, legend, 0.45 + 0.3 * hv + (0.4 if lit else 0))
	}

	// top strip: the window count, right of the name plate
	{
		count := min(ws_window_count(ws), 99)
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.count_x, yt, z + 0.0012}) * S({bd * 0.9, bd * 0.66, 1}),
			color = {0.003, 0.03, 0.006, 1}, effect = .Device, opacity = 1, extra = {11, 0, 0}, uv_rect = {0.2, 1, 0.3, 0.6 if on else 0.1},
		})
		if on do tv_text(glow, s, fmt.tprintf("tv.count.%d", i), &ui.font_mono_bold, fmt.tprintf("%02d", count), 48, p.count_x, yt, bd * 0.48, .Center, {0.25, 1.0, 0.35}, 2.4)
	}

	// the bar's title display: the app's icon on top, then the focused window's title (or
	// a message on the TV you are on) written top to bottom on a vacuum-fluorescent
	// strip; a title too long to fit scrolls through it a character at a time
	{
		th := p.title_top - p.title_bottom
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.bar_x, (p.title_top + p.title_bottom) * 0.5, z + 0.0012}) * S({p.bar_w * 0.8, th, 1}),
			color = {0.003, 0.02, 0.018, 1}, effect = .Device, opacity = 1, extra = {11, 0, 0}, uv_rect = {VFD_CYAN.r, VFD_CYAN.g, VFD_CYAN.b, 0.6 if on else 0.1},
		})
		fw := ws_focused_window(ws)
		// the icon on its own little CRT: dark glass when there is nothing to show
		icon := app_icon_texture(window_app_id(fw)) if on else {}
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.bar_x, p.icon_y, z + 0.0012}) * S({p.icon_s, p.icon_s, 1}),
			color = {1, 1, 1, 1}, texture = icon, effect = .Metal, extra = {14, 1 if icon != {} else 0, 0}, opacity = 1,
		})
		if on {
			text := ""
			color := VFD_CYAN
			toast_msg, toast_until, toast_error := toast_state()
			if i == scene.current && scene.time < toast_until && toast_msg != "" {
				text = strings.to_upper(toast_msg, context.temp_allocator)
				if toast_error do color = {1.0, 0.4, 0.15}
			} else if title := window_title(fw); title != "" {
				text = title
			} else {
				mod := strings.to_upper(scene.mod_name, context.temp_allocator)
				text = fmt.tprintf("NO SIGNAL  %s+Q TERMINAL  %s+D LAUNCHER", mod, mod)
			}
			height := p.bar_w * 0.42
			fit := max(int((th - p.bar_w * 0.2) / (height * 0.6)), 4)
			runes := utf8.string_to_runes(text, context.temp_allocator)
			if len(runes) > fit {
				loop := make([dynamic]rune, context.temp_allocator)
				append(&loop, ..runes)
				for _ in 0 ..< 4 do append(&loop, ' ')
				start := int(scene.time * 5) % len(loop)
				shown := make([dynamic]rune, context.temp_allocator)
				for c in 0 ..< fit do append(&shown, loop[(start + c) % len(loop)])
				text = utf8.runes_to_string(shown[:], context.temp_allocator)
			}
			tv_text_down(glow, s, fmt.tprintf("tv.vfd.%d", i), &ui.font_vfd, text, 48, p.bar_x, p.title_top - p.bar_w * 0.1, height, color, 2.0, 2)
		}
	}

	// the bar: MODE and DOT knobs and the GLARE button, each with its setting running
	// down underneath. The knobs are low (a third of their height) so they read as dials.
	{
		mode := 1 if s.effect == .CRT else 0
		ks := p.knob_r / 0.014
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.mode_y, z}) * R({0, 0, 1}, -b.mode_turn[i]) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Mode, i, i))
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.dot_y, z}) * R({0, 0, 1}, -b.dot_turn[i]) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Dot, i, i))
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.glare_y, z}) * R({0, 0, 1}, -(s.glare * 2 - 1) * 2.2 - math.sin(b.glare_press[i] * math.PI) * 0.1) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Glare, i, i))
		if on {
			modes := [2]string{"PLN", "CRT"}
			dot := fmt.tprintf("%dX", clamp(s.dot, 1, MAX_DOT)) if s.effect == .CRT else "--"
			below := p.knob_r + p.bar_w * 0.12
			tv_text_down(glow, s, fmt.tprintf("tv.mode.%d", i), &ui.font_panel, modes[mode], 48, p.bar_x, p.mode_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Mode, i, i))
			tv_text_down(glow, s, fmt.tprintf("tv.dot.%d", i), &ui.font_panel, dot, 48, p.bar_x, p.dot_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Dot, i, i))
			tv_text_down(glow, s, fmt.tprintf("tv.glare.%d", i), &ui.font_panel, fmt.tprintf("%d%%", int(math.round(s.glare * 100))), 48, p.bar_x, p.glare_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Glare, i, i))
		}
	}
}

// An old TV lying on the street, still showing static.
@(private)
build_floor_tv :: proc() {
	b := &booth
	b.tv_style = 6
	w, h := f32(0.3), f32(0.23)
	b.tv_frame = trs({-2.85, 0.19, 1.75}, quat_axis_angle({0, 1, 0}, 0.55) * quat_axis_angle({0, 0, 1}, 0.07), 1)
	mb: Model_Builder
	contours := []Contour {
		{half = {w * 0.5, h * 0.5}, radius = 0.03, z = -0.012},
		{half = {w * 0.5 + 0.012, h * 0.5 + 0.012}, radius = 0.036, z = 0.014},
		{half = {w * 0.5 + 0.05, h * 0.5 + 0.05}, radius = 0.04, z = 0.016, hard = true},
		{half = {w * 0.5 + 0.055, h * 0.5 + 0.055}, radius = 0.045, z = 0.005},
		{half = {w * 0.5 + 0.055, h * 0.5 + 0.055}, radius = 0.045, z = -0.15, hard = true},
		{half = {w * 0.3, h * 0.3}, radius = 0.05, z = -0.32},
	}
	mb_add(&mb, paint({0.16, 0.13, 0.09}), prim_loft(contours, cap_last = true))
	mb_add(&mb, K_CHROME, prim_tube({{-0.04, h * 0.5 + 0.05, -0.1}, {-0.12, h * 0.5 + 0.3, -0.12}}, 0.0025, 6))
	mb_add(&mb, K_CHROME, prim_tube({{0.04, h * 0.5 + 0.05, -0.1}, {0.15, h * 0.5 + 0.26, -0.08}}, 0.0025, 6))
	mb_add(&mb, K_RUBBER, prim_box({0.3, 0.02, 0.25}, 0.004), T({0, -h * 0.5 - 0.065, -0.12}))
	mb_finish_baked(&mb, b.tv_frame, &b.tv)
	gb := builder_make()
	builder_merge(&gb, prim_panel(w, h, 12, 9, 0.01), T({0, 0, -0.008}))
	b.tv_glass = builder_mesh(&gb)
	add_prop(.Floor_TV, 0, "BROKEN TV", b.tv_frame, {0, 0, -0.1}, {0.21, 0.19, 0.18})
}

@(private)
build_alley :: proc() {
	b := &booth
	facade :: proc(center, size: Vec3, seed: f32) {
		append(&booth.faces, Draw {
			mesh = &booth.box, model = trs(center, 1, size), effect = .Facade, opacity = 1, extra = {0, seed, 0},
		})
		append(&booth.occluders, occluder_make(trs(center, 1, 1), size))
	}
	facade({-9.2, 15, 1}, {12, 30, 26}, 1)
	facade({9.4, 15, 1}, {12, 30, 26}, 2)
	facade({0, 15, -8.6}, {40, 30, 12}, 3)

	// Drain pipes with bands, wall brackets and an outlet bend.
	pipe :: proc(x, z, wall: f32) {
		out := f32(1) if x < 0 else -1
		add(K_STEEL, prim_tube({{x, 7.5, z}, {x, 0.32, z}, {x + out * 0.1, 0.14, z}, {x + out * 0.22, 0.1, z}}, 0.055, 14), 1)
		for y in ([]f32{0.9, 2.1, 3.3, 4.5, 5.7}) {
			add(K_DARKMET, prim_tube(circle_points({x, y, z}, 0.062, {1, 0, 0}, {0, 0, 1}, 20), 0.008, 6, closed = true), 1)
			add_box(K_DARKMET, T({(x + wall) * 0.5, y, z}), {abs(wall - x), 0.03, 0.02}, 0.003, occlude = false)
		}
	}
	pipe(-3.09, 2.3, -3.2)
	pipe(3.29, 1.4, 3.4)

	// Wall AC units with a round fan grille.
	ac :: proc(pos: Vec3, facing: f32) {
		fr := trs(pos, quat_axis_angle({0, 1, 0}, facing), 1)
		add_box(paint({0.16, 0.16, 0.15}), fr * T({0, 0, -0.2}), {0.8, 0.55, 0.4}, 0.012)
		face(fr, {0.12, 0}, 0.42, 0.42, 9, color = {0.14, 0.14, 0.13}, z = 0.001)
		add(K_DARKMET, prim_tube(circle_points({0.12, 0, 0.004}, 0.215, {1, 0, 0}, {0, 1, 0}, 32), 0.006, 6, closed = true), fr)
	}
	ac({-2.8, 3.4, 3.2}, math.PI / 2)
	ac({3.0, 2.7, 3.6}, -math.PI / 2)

	// Stacked crates beside the booth.
	crate :: proc(pos: Vec3, size: Vec3, yaw: f32, col: Vec3) {
		fr := trs(pos, quat_axis_angle({0, 1, 0}, yaw), 1)
		add_box(paint(col), fr, size, 0.012)
		for k in 0 ..< 3 {
			add_box(paint(col * 0.8), fr * T({0, (f32(k) - 1) * size.y * 0.35, 0}), {size.x + 0.01, 0.025, size.z + 0.01}, 0.004, occlude = false)
		}
	}
	// (they are loose objects now: see booth_physics_init)
	_ = crate

	// String lights across the alley.
	a, c := Vec3{-3.2, 4.9, 2.6}, Vec3{3.4, 4.7, 2.2}
	pts := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 32 {
		t := f32(k) / 32
		append(&pts, linalg.lerp(a, c, t) - Vec3{0, 0.55 * 4 * t * (1 - t), 0})
	}
	add(K_RUBBER, prim_tube(pts[:], 0.006, 6), 1)
	for k in 1 ..< 12 {
		t := f32(k) / 12
		append(&b.string_bulbs, linalg.lerp(a, c, t) - Vec3{0, 0.55 * 4 * t * (1 - t) + 0.035, 0})
	}
	add_light(a + {0.5, -0.4, 0}, c + {-0.5, -0.4, 0}, 4, WARM * 0.5)

	// Neon signs: a vertical blade sign on each wall and a big one above the booth.
	blade :: proc(x, y, z: f32, chars: []string, color: Vec3, flicker: f32, id: string) {
		h := f32(len(chars)) * 0.42 + 0.2
		add_box(K_BLACK, T({x, y, z}), {0.5, h, 0.08}, 0.01)
		cs := []Vec3{{-0.22, -h * 0.5 + 0.03, 0.045}, {0.22, -h * 0.5 + 0.03, 0.045}, {0.22, h * 0.5 - 0.03, 0.045}, {-0.22, h * 0.5 - 0.03, 0.045}}
		for k in 0 ..< 4 do add_neon(Vec3{x, y, z} + cs[k], Vec3{x, y, z} + cs[(k + 1) % 4], 0.007, 4, -1, flicker, color)
		for ch, i in chars {
			append(&booth.signs, Sign_Text{fmt.aprintf("%s.%d", id, i), ch, &ui.font_cjk, {x, y + h * 0.5 - 0.31 - f32(i) * 0.42, z + 0.042}, 1, {1, 0, 0}, 0.36, color, 7, flicker})
		}
		add_light({x, y + h * 0.4, z + 0.3}, {x, y - h * 0.4, z + 0.3}, 4.5, color, flicker = flicker)
		wall := f32(-3.2) if x < 0 else 3.4
		for s in ([]f32{-1, 1}) do add_box(K_DARKMET, T({(x + wall) * 0.5, y + s * h * 0.3, z}), {abs(wall - x), 0.04, 0.04}, 0.004, occlude = false)
	}
	blade(-2.85, 4.3, 1.6, {"電", "脳", "街"}, {1.0, 0.10, 0.55}, 0, "sign.l")
	blade(3.05, 4.0, 2.6, {"ラ", "ー", "メ", "ン"}, {0.10, 0.85, 1.00}, 0.53, "sign.r")

	put := Vec3{0.3, 5.0, -2.55}
	add_box(K_BLACK, T(put), {2.6, 0.9, 0.1}, 0.012)
	pink := Vec3{1.0, 0.25, 0.65}
	append(&b.signs, Sign_Text{"sign.back", "夜市", &ui.font_cjk, put + {-0.45, 0.02, 0.055}, 1, {1, 0, 0}, 0.62, pink, 6, 0})
	append(&b.signs, Sign_Text{"sign.back2", "NIGHT MARKET", &ui.font_mono_bold, put + {0.65, 0.0, 0.055}, 1, {1, 0, 0}, 0.16, {1.0, 0.75, 0.4}, 5, 0})
	bc := []Vec3{{-1.25, -0.4, 0.06}, {1.25, -0.4, 0.06}, {1.25, 0.4, 0.06}, {-1.25, 0.4, 0.06}}
	for k in 0 ..< 4 do add_neon(put + bc[k], put + bc[(k + 1) % 4], 0.009, 4, -1, color = pink)
	add_light(put + {-1.2, 0, 0.6}, put + {1.2, 0, 0.6}, 5.5, pink * 1.5)

	// Cool street light from somewhere above and in front.
	add_light({0.5, 7, 6}, {0.5, 7, 6}, 16, Vec3{0.35, 0.45, 0.9} * 1.5)

	build_corners()

	// the pistol, lying on its side on the counter between the rack and the bottles
	{
		p, rot, _, _ := arc(1.28, 0.96 + 0.045, 0.74)
		base := trs(p, rot, 1)
		b.gun_frame = base * R({0, 1, 0}, 2.3) * R({0, 0, 1}, math.PI / 2)
		add_prop(.Gun, 0, "PISTOL", base, {0, 0.01, 0}, {0.11, 0.035, 0.11})
	}
}

// The corners between the booth and the alley walls: on the left a ribbed bin, trash bags
// and a meter box with its conduits; on the right a glowing drinks machine and a stack of
// tyres. All of them are solid to the loose objects.
@(private = "file")
build_corners :: proc() {
	b := &booth
	Y :: Vec3{0, 1, 0}
	bag_key := Mat_Key{effect = .Metal, kind = 5, color = {0.018, 0.018, 0.022}}
	// trash bags: a sack with a tied neck, squashed and leant each its own way
	bag := prim_lathe({{0, 0}, {0.17, 0.015}, {0.24, 0.1}, {0.245, 0.2}, {0.2, 0.3}, {0.11, 0.37}, {0.035, 0.4}, {0.028, 0.44}, {0.05, 0.47}, {0.03, 0.5}, {0, 0.505}}, 18)
	for bg in ([]struct{p: Vec3, yaw, tilt: f32, s: Vec3}{
		{{-2.95, 0, 1.22}, 0.4, 0.12, {1.0, 0.78, 1.15}},
		{{-2.62, 0, 1.42}, 2.1, -0.18, {0.9, 0.66, 1.0}},
		{{-2.88, 0, 1.68}, 4.0, 0.25, {0.95, 0.55, 1.1}},
	}) {
		xf := T(bg.p) * R(Y, bg.yaw) * R({1, 0, 0}, bg.tilt) * S(bg.s)
		add(bag_key, bag, xf)
		append(&b.occluders, occluder_make(T(bg.p + {0, 0.18 * bg.s.y, 0}) * R(Y, bg.yaw), {0.42 * bg.s.x, 0.36 * bg.s.y, 0.42 * bg.s.z}))
	}
	// a ribbed metal bin with its lid pushed open
	{
		c := Vec3{-2.88, 0, 0.62}
		green := paint({0.10, 0.14, 0.11})
		add(green, prim_lathe({{0.19, 0}, {0.2, 0.02}, {0.215, 0.66}, {0.225, 0.68}, {0.225, 0.7}, {0.2, 0.7}, {0.19, 0.05}, {0, 0.05}}, 28), T(c))
		for y in ([]f32{0.12, 0.34, 0.56}) do add(green, prim_tube(circle_points(c + {0, y, 0}, 0.212, {1, 0, 0}, {0, 0, 1}, 28), 0.008, 6, closed = true), 1)
		add(green, prim_lathe({{0.235, 0}, {0.235, 0.02}, {0.18, 0.06}, {0, 0.075}}, 28), T(c + {0.06, 0.71, -0.04}) * R({1, 0, 0}, -0.35))
		append(&b.occluders, occluder_make(T(c + {0, 0.36, 0}), {0.44, 0.72, 0.44}))
	}
	// a meter box on the left wall, conduits running up and down out of it
	{
		fr := trs({-3.2 + 0.002, 1.45, 0.95}, quat_axis_angle(Y, math.PI / 2), 1)
		add_box(paint({0.13, 0.13, 0.12}), fr * T({0, 0, 0.07}), {0.34, 0.44, 0.14}, 0.01)
		face(fr * T({0, 0, 0.14}), {0, 0.07}, 0.16, 0.06, 6, z = 0.002)
		label(fr * T({0, 0, 0.14}), {0, -0.1}, 0.07, 1, z = 0.002)
		for dz in ([]f32{-0.08, 0.08}) {
			add(K_DARKMET, prim_tube({{-3.17, 1.67, 0.95 + dz}, {-3.17, 3.6, 0.95 + dz}}, 0.016, 8), 1)
		}
		add(K_DARKMET, prim_tube({{-3.17, 1.23, 0.95}, {-3.17, 0.12, 0.95}, {-3.12, 0.02, 0.95}}, 0.02, 8), 1)
		// a caged bulkhead lamp above it, lighting the corner
		lf := trs({-3.2 + 0.002, 2.25, 1.0}, quat_axis_angle(Y, math.PI / 2), 1)
		add(K_DARKMET, prim_lathe({{0.09, 0}, {0.09, 0.03}, {0.07, 0.05}, {0, 0.05}}, 20), lf * Y2Z())
		face(lf, {0, 0}, 0.11, 0.11, 2, color = {1.0, 0.7, 0.4}, z = 0.052, extra_w = 2.5)
		for k in 0 ..< 3 do add(K_DARKMET, prim_tube(circle_points({0, 0, 0.055 + f32(k) * 0.012}, 0.065, {1, 0, 0}, {0, 1, 0}, 16), 0.003, 5, closed = true), lf)
		add_light(xf_point(lf, {0, 0, 0.3}), xf_point(lf, {0, -0.6, 0.3}), 2.6, Vec3{1.0, 0.62, 0.32} * 1.4)
	}

	// The drinks machine: a Japanese street vending machine against the right wall, facing
	// into the alley (+z local). A glossy chamfered cabinet under a roof cap; a lit header;
	// three rows of drinks in front of a glowing backdrop, behind glass, each with a price
	// tag and a lit selection button; the payment panel (coin and bill slots, the change
	// readout, the coin-return lever); a pickup flap and a kick plate; a lit graphic down the
	// street-facing side, and a pair of recycling bins beside it.
	{
		fr := trs({3.4 - 0.72, 0.0, 0.72}, quat_axis_angle(Y, -math.PI / 2), 1) // origin on the ground
		W, H, D := f32(0.86), f32(1.83), f32(0.70)
		body := Mat_Key{effect = .Metal, kind = 5, color = {0.42, 0.035, 0.06}} // glossy red
		cream := Mat_Key{effect = .Metal, kind = 5, color = {0.78, 0.76, 0.70}}
		// the cabinet: chamfered vertical edges, a slight draft to the front face
		add(body, prim_loft({
			{center = {0, H * 0.5}, half = {W * 0.5 - 0.012, H * 0.5 - 0.012}, radius = 0.02, z = 0.0, chamfer = true},
			{center = {0, H * 0.5}, half = {W * 0.5, H * 0.5}, radius = 0.03, z = -0.012, chamfer = true},
			{center = {0, H * 0.5}, half = {W * 0.5, H * 0.5}, radius = 0.03, z = -D, hard = true, chamfer = true},
		}, cap_last = true), fr)
		append(&b.occluders, occluder_make(fr * T({0, H * 0.5, -D * 0.5}), {W, H, D}))
		// roof cap and plinth
		add(K_DARKMET, prim_box({W + 0.04, 0.035, D + 0.03}, 0.008), fr * T({0, H + 0.017, -D * 0.5 + 0.015}))
		add(K_BLACK, prim_box({W - 0.02, 0.06, 0.02}, 0.004), fr * T({0, 0.03, 0.004}))
		// the header: a lit panel in a cream surround
		add(cream, prim_box({W - 0.06, 0.17, 0.02}, 0.006), fr * T({0, H - 0.12, 0.004}))
		face(fr, {0, H - 0.12}, W - 0.12, 0.12, 2, color = {1.0, 0.25, 0.55}, z = 0.016, extra_w = 1.8)
		append(&b.signs, Sign_Text{"sign.vend", "つめた〜い  ドリンク", &ui.font_cjk, xf_point(fr, {0, H - 0.12, 0.02}), frame_rot(fr), xf_dir(fr, {1, 0, 0}), 0.06, {1.0, 0.95, 0.98}, 3.5, 0})

		// the display: three rows of five drinks
		dx0, dx1 := f32(-0.38), f32(0.38)
		dy0, dy1 := f32(0.80), f32(1.60)
		dw, dh := dx1 - dx0, dy1 - dy0
		dc := Vec2{(dx0 + dx1) * 0.5, (dy0 + dy1) * 0.5}
		// the window's well: a back panel and four walls (the drinks stand inside it)
		add(K_BLACK, prim_box({dw + 0.03, dh + 0.03, 0.01}, 0.003), fr * T({dc.x, dc.y, -0.155}))
		for sx in ([]f32{-1, 1}) {
			add(K_BLACK, prim_box({0.012, dh + 0.03, 0.15}, 0.003), fr * T({dc.x + sx * (dw * 0.5 + 0.009), dc.y, -0.08}))
			add(K_BLACK, prim_box({dw + 0.03, 0.012, 0.15}, 0.003), fr * T({dc.x, dc.y + sx * (dh * 0.5 + 0.009), -0.08}))
		}
		face(fr, dc, dw, dh, 2, color = {0.75, 0.9, 1.0}, z = -0.145, extra_w = 1.5) // backlight
		can_profile := []Vec2{{0, 0}, {0.022, 0.0}, {0.026, 0.006}, {0.026, 0.104}, {0.021, 0.116}, {0.021, 0.12}, {0, 0.12}}
		pet_profile := []Vec2{{0, 0}, {0.026, 0.0}, {0.028, 0.01}, {0.028, 0.11}, {0.016, 0.15}, {0.012, 0.165}, {0, 0.165}}
		colors := [?]Vec3{{0.75, 0.05, 0.06}, {0.05, 0.22, 0.65}, {0.92, 0.62, 0.05}, {0.08, 0.5, 0.18}, {0.85, 0.84, 0.82}, {0.05, 0.05, 0.06}, {0.55, 0.1, 0.5}, {0.9, 0.35, 0.08}}
		prices := [?]string{"¥120", "¥130", "¥150", "¥110", "¥160"}
		row_h := dh / 3
		for row in 0 ..< 3 {
			y0 := dy0 + f32(row) * row_h // the row's floor
			// shelf: a chrome lip, then the strip with price tags and buttons below the drinks
			add(K_CHROME, prim_box({dw, 0.006, 0.12}, 0.002), fr * T({dc.x, y0 + 0.06, -0.07}))
			add(cream, prim_box({dw, 0.05, 0.01}, 0.003), fr * T({dc.x, y0 + 0.03, -0.004}))
			for k in 0 ..< 5 {
				x := dx0 + dw * (f32(k) + 0.5) / 5
				c := colors[(k + row * 3) % len(colors)]
				pet := (k + row) % 3 == 2
				prod := fr * T({x, y0 + 0.064, -0.07})
				if pet {
					add(Mat_Key{effect = .Metal, kind = 5, color = c * 0.6 + 0.25}, prim_lathe(pet_profile, 16), prod)
					add(paint(c), prim_lathe({{0.0285, 0.05}, {0.0285, 0.09}, {0, 0.09}}, 16), prod) // the label
					add(paint({0.9, 0.9, 0.9}), prim_lathe({{0.012, 0.165}, {0.012, 0.18}, {0, 0.18}}, 12), prod) // cap
				} else {
					add(paint(c), prim_lathe(can_profile, 16), prod)
					add(K_CHROME, prim_lathe({{0.021, 0.116}, {0.021, 0.121}, {0, 0.121}}, 16), prod) // the lid
				}
				label(fr, {x, y0 + 0.042}, 0.016, 0, text = prices[(k + row * 2) % len(prices)], font = &ui.font_mono_bold, z = 0.002)
				// the selection button: a lit pill
				add(K_DARKMET, prim_box({0.05, 0.022, 0.006}, 0.004), fr * T({x, y0 + 0.017, 0.002}))
				face(fr, {x, y0 + 0.017}, 0.04, 0.013, 2, color = {0.2, 0.7, 1.0} if (k + row) % 4 != 1 else {1.0, 0.2, 0.15}, z = 0.0055, extra_w = 2.2)
			}
		}
		window_frame(fr, dc, dw, dh, 0.014, glass = true)

		// lower panel: a cold-drinks sticker on the left, the payment panel on the right
		add(cream, prim_box({0.5, 0.52, 0.012}, 0.008), fr * T({-0.16, 0.48, 0.004}))
		label(fr, {-0.16, 0.62}, 0.05, 0, text = "COLD 冷", font = &ui.font_cjk, z = 0.011)
		label(fr, {-0.16, 0.5}, 0.11, 2, w = 0.36, z = 0.011) // a barcode-ish product sticker
		face(fr, {-0.16, 0.36}, 0.42, 0.07, 2, color = {0.3, 0.8, 1.0}, z = 0.011, extra_w = 1.2)
		pay := fr * T({0.27, 0.48, 0.004})
		add(K_DARKMET, prim_box({0.18, 0.52, 0.016}, 0.008), pay)
		face(pay, {0, 0.19}, 0.13, 0.045, 6, z = 0.009) // the change readout
		window_frame(pay, {0, 0.19}, 0.13, 0.045, 0.004)
		add(K_CHROME, prim_box({0.1, 0.07, 0.012}, 0.006), pay * T({0, 0.08, 0.012}))   // coin slot plate
		add(K_BLACK, prim_box({0.008, 0.04, 0.004}, 0.002), pay * T({0, 0.08, 0.019}))
		add(K_CHROME, prim_box({0.13, 0.05, 0.012}, 0.006), pay * T({0, -0.02, 0.012}))  // bill slot
		add(K_BLACK, prim_box({0.09, 0.006, 0.004}, 0.002), pay * T({0, -0.02, 0.019}))
		add(K_CHROME, prim_tube({{0.03, -0.1, 0.012}, {0.03, -0.1, 0.03}, {-0.02, -0.12, 0.03}}, 0.006, 8), pay) // coin-return lever
		add(K_BLACK, prim_box({0.07, 0.045, 0.02}, 0.006), pay * T({0, -0.19, 0.006}))  // the change cup
		// the pickup flap, recessed, with a chrome hinge bar; the kick plate
		add(K_BLACK, prim_box({0.56, 0.18, 0.05}, 0.008), fr * T({-0.08, 0.17, -0.02}))
		add(Mat_Key{effect = .Metal, kind = 5, color = {0.06, 0.06, 0.07}}, prim_box({0.52, 0.15, 0.008}, 0.004), fr * T({-0.08, 0.165, 0.004}) * R({1, 0, 0}, -0.12))
		add(K_CHROME, prim_box({0.54, 0.014, 0.014}, 0.005), fr * T({-0.08, 0.245, 0.01}))
		label(fr, {-0.08, 0.14}, 0.016, 0, text = "取出口 PUSH", font = &ui.font_cjk, z = 0.011)
		add(K_STEEL, prim_box({W - 0.04, 0.05, 0.008}, 0.003), fr * T({0, 0.03, 0.012}))

		// the street-facing side (+x local): a tall lit graphic, stickers
		sf := fr * T({W * 0.5 + 0.0015, H * 0.55, -D * 0.5}) * R(Y, math.PI / 2)
		face(sf, {0, 0}, D - 0.14, 1.2, 2, color = {0.2, 0.55, 1.0}, z = 0, extra_w = 0.9)
		append(&b.signs, Sign_Text{"sign.vend.side", "自販機", &ui.font_cjk, xf_point(sf, {0, 0.38, 0.004}), frame_rot(sf), xf_dir(sf, {1, 0, 0}), 0.12, {0.95, 0.98, 1.0}, 2.5, 0})
		label(sf, {-0.1, -0.35}, 0.08, 1, z = 0.003)
		label(sf, {0.12, -0.45}, 0.05, 3, w = 0.16, tilt = 0.08, z = 0.003)

		add_light(xf_point(fr, {0, 1.4, 0.45}), xf_point(fr, {0, 0.5, 0.45}), 2.8, Vec3{0.5, 0.78, 1.0} * 1.4)

		// recycling bins beside it: two blue drums with round can holes
		for k in 0 ..< 2 {
			bf := fr * T({W * 0.5 + 0.17, 0, -0.12 - f32(k) * 0.26})
			add(Mat_Key{effect = .Metal, kind = 5, color = {0.08, 0.22, 0.55}}, prim_lathe({{0.11, 0}, {0.115, 0.02}, {0.12, 0.56}, {0.11, 0.58}, {0.11, 0.6}, {0, 0.6}}, 24), bf)
			add(K_BLACK, prim_lathe({{0.045, 0.601}, {0, 0.601}}, 18), bf)
			add(K_CHROME, prim_tube(circle_points({0, 0.602, 0}, 0.048, {1, 0, 0}, {0, 0, 1}, 18), 0.004, 6, closed = true), bf)
			label(bf * T({0, 0.35, 0.12}), {0, 0}, 0.05, 0, text = "缶 CANS" if k == 0 else "PET", font = &ui.font_cjk, z = 0.001)
			append(&b.occluders, occluder_make(bf * T({0, 0.3, 0}), {0.24, 0.6, 0.24}))
		}
	}
	// a stack of tyres in the right corner
	for k in 0 ..< 3 {
		c := Vec3{3.05 + f32(k % 2) * 0.03, 0.085 + f32(k) * 0.165, 2.78 - f32(k) * 0.02}
		add(K_RUBBER, prim_tube(circle_points(c, 0.24, {1, 0, 0}, {0, 0, 1}, 28), 0.085, 10, closed = true), 1)
	}
	append(&b.occluders, occluder_make(T({3.06, 0.25, 2.76}), {0.66, 0.5, 0.66}))
}

booth_workspace_create :: proc(i: int) -> Workspace {
	slot := BOOTH_SLOTS[i]
	pos, rot, normal, right := arc(slot.x, slot.y, slot.depth)
	w := slot.h * slot.aspect
	hotspot := add_hotspot({home = pos, pos = pos, radius = math.sqrt(w * w + slot.h * slot.h) * 0.62, veins = 1})
	return Workspace {
		name = slot.name,
		hotspot = hotspot,
		screen = {
			pos = pos, rot = rot, normal = normal, up = {0, 1, 0}, right = right,
			effect = .CRT, // every TV starts as a real tube; MOD+Enter / the MODE knob changes it
			height = slot.h, aspect = slot.aspect, style = slot.style, tint = slot.tint, power = 1,
		},
	}
}
