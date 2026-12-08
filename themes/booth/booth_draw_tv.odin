// Drawing a TV: its model and controls in the scene, and its idle picture (booth_paint_screen).
package booth

import "core:fmt"
import "core:strings"
import "core:math"
import "core:math/linalg"

// ---------------------------------------------------------------------------- drawing

MIRROR_Y :: Mat4{1, 0, 0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}

// Emissive text on a plane through `origin` (the anchor at the text's vertical centre).
world_text :: proc(out: ^[dynamic]Draw, id: string, font: ^Font, text: string, px: f32, origin: Vec3, rot: Quat, right: Vec3, height: f32, align: Align, color: Vec3, intensity: f32, mode: f32 = 0, lines: f32 = 0) {
	if text == "" || intensity <= 0.001 do return
	tt := ui_text_texture(id, font, text, px)
	if texture_get(tt.texture) == nil do return
	k := height / px
	w := f32(tt.size.x) * k
	h := f32(tt.size.y) * k
	pad := f32(tt.pad) * k
	cx: f32
	switch align {
	case .Left:   cx = w * 0.5 - pad
	case .Center: cx = 0
	case .Right:  cx = -w * 0.5 + pad
	}
	append(out, Draw {
		mesh = &scene.quad, model = trs(origin + right * cx, rot, {w, h, 1}), color = {color.r, color.g, color.b, 1},
		texture = tt.texture, effect = .Screen_Text, intensity = intensity, opacity = 1, blend = .Additive,
		no_depth_write = true, extra = {mode, lines * h / height, 0},
	})
}

@(private)
cylinder :: proc(a, b: Vec3, radius: f32) -> Mat4 {
	dir := b - a
	l := linalg.length(dir)
	axis := linalg.cross(Vec3{0, 1, 0}, dir / l)
	rot: Quat = 1
	if linalg.length(axis) > 1e-5 {
		rot = quat_axis_angle(axis, math.acos(clamp(linalg.dot(Vec3{0, 1, 0}, dir / l), -1, 1)))
	} else if dir.y < 0 {
		rot = quat_axis_angle({1, 0, 0}, math.PI)
	}
	return trs(a, rot, {radius, l, radius})
}

@(private = "file")
screen_point :: proc(s: ^Screen, x, y: f32) -> Vec3 {
	return s.pos + s.right * x + s.up * y + s.normal * 0.004
}

@(private)
prop_hover :: proc(kind: Prop_Kind, index: int) -> f32 {
	for &p in booth.props do if p.kind == kind && p.index == index do return p.hover
	return 0
}

// One CRT: shell, glass, chin controls and, when it is empty, its idle text.
@(private)
draw_monitor :: proc(solid, trans, glow: ^[dynamic]Draw, ws: ^Workspace, i: int) {
	b := &booth
	s := &ws.screen
	hotspot := &scene.hotspots[ws.hotspot]
	w, h := s.height * s.aspect, s.height
	world := trs(s.pos, s.rot, 1)
	power := b.power_anim[i]

	draw_model(solid, trans, &b.monitor[i], world, hotspot.hover * 0.6)

	// the picture: the workspace's desktop, drawn into its texture (booth_paint_screen and
	// tiling.odin scene_build_windows), on the phosphor inside the tube
	append(solid, screen_surface_draw(ws, i))
	// the faceplate: the screen's own surface (the same size and curve as the picture,
	// running on under the bezel), a few millimetres in front of it, catching the light
	// Docked, the glass's reflections are turned down to a third of the GLARE knob (so the
	// desktop stays readable): at the default 15% that is about 5%, which no one can see, yet
	// it would run every light over the whole screen. Below that it is left out.
	glass_model := screen_surface_model(s) * T({0, 0, 0.003})
	if s.glare * (1 - 0.65 * s.focus) >= 0.06 || hotspot.hover > 0.01 {
		append(trans, Draw {
			mesh = &s.surface, model = glass_model, effect = .Metal, blend = .Screen, opacity = 1,
			color = {1, 1, 1, 1}, extra = {9, s.focus, s.glare}, highlight = hotspot.hover * 0.6, no_depth_write = true,
		})
	}
	// bullet holes in the glass, each laid on the dome where it hit
	if b.hole_count[i] > 0 && !b.hole_tex_tried do hole_textures_load()
	for k in 0 ..< min(b.hole_count[i], MAX_HOLES) {
		hl := b.holes[i][k]
		age := scene.time - hl.born
		if age > HOLE_LIFE do continue
		fade := clamp((HOLE_LIFE - age) / 4, 0, 1)
		dims := s.surface_dims
		bulge := dims.z
		ex, ey := 2 * hl.pos.x / max(dims.x, 1e-4), 2 * hl.pos.y / max(dims.y, 1e-4)
		z := tube_bulge_z(bulge, ex, ey) + 0.0038 // on the glass (the screen surface + 3 mm)
		n := linalg.normalize(Vec3{bulge * ex * 2 / max(dims.x, 1e-4), bulge * ey * 2 / max(dims.y, 1e-4), 1})
		xa := linalg.normalize(linalg.cross(Vec3{0, 1, 0}, n))
		ya := linalg.cross(n, xa)
		sz := hl.size
		// turned by the hole's own angle, so the same texture never looks the same twice
		ca, sa := math.cos(hl.angle), math.sin(hl.angle)
		xa, ya = xa * ca + ya * sa, ya * ca - xa * sa
		local := Mat4 {
			xa.x * sz, ya.x * sz, n.x, hl.pos.x,
			xa.y * sz, ya.y * sz, n.y, hl.pos.y,
			xa.z * sz, ya.z * sz, n.z, z,
			0, 0, 0, 1,
		}
		tex := b.hole_tex[int(hl.seed) % HOLE_VARIANTS]
		append(trans, Draw {
			mesh = &scene.quad, model = screen_surface_model(s) * local, effect = .Metal, blend = .Screen, opacity = 1,
			color = {1, 1, 1, 1}, extra = {13, hl.seed, fade}, no_depth_write = true,
			texture = tex, uv_rect = {1 if texture_get(tex) != nil else 0, 0, 0, 0},
		})
	}

	// chin: power button (sunk in when off), LED, channel knob
	cy := -h * 0.5 - (BEZEL + CHIN) * 0.5 - 0.006
	draw_model(solid, trans, &b.button, world * T({w * 0.5 - 0.02, cy, 0.019 + (0 if b.power[i] else -0.003)}), prop_hover(.Monitor_Power, i))
	led_col := Vec3{0.15, 1.0, 0.35} if b.power[i] else Vec3{1.0, 0.08, 0.05}
	append(solid, Draw {
		mesh = &b.led, model = world * T({w * 0.5 - 0.05, cy, 0.016}) * Y2Z(), color = {led_col.r, led_col.g, led_col.b, 1},
		effect = .Neon, intensity = 5 if b.power[i] else 1.5, opacity = 1,
	})
	draw_model(solid, trans, &b.knob_s, world * T({w * 0.5 - 0.1, cy, 0.016}) * R({0, 0, 1}, -b.channel_turn[i]), prop_hover(.Monitor_Channel, i))
	tv_controls_draw(solid, trans, glow, ws, i, world, power)
}

// A CRT's own picture, painted into its screen texture under the windows: its idle
// animation (booth.slang crt_* scenes), and with no windows the workspace's label and,
// on the workspace you are on, a hint.
booth_paint_screen :: proc(ws: ^Workspace, i: int, out: ^[dynamic]Draw) {
	b := &booth
	s := &ws.screen
	D := desk_size(s)
	has_window := ws_window_count(ws) > 0
	data: [4]f32
	if s.style == 7 do data = b.stats
	dim := f32(1) if has_window else s.focus * 0.7
	append(out, Draw {
		mesh = &scene.quad, model = target_quad(D, 0, 0, D.x, D.y), clip_space = true, effect = .Wallpaper,
		color = data, uv_rect = {D.x, D.y, 0, 0}, extra = {f32(s.style), dim, 0}, opacity = 1,
	})
	if has_window do return

	text :: proc(out: ^[dynamic]Draw, D: Vec2, id: string, font: ^Font, t: string, height, x, y: f32, align: Align, color: Vec3, a: f32) {
		tt := ui_text_texture(id, font, t, math.round(height))
		if texture_get(tt.texture) == nil do return
		w, h := f32(tt.size.x), f32(tt.size.y)
		pad := f32(tt.pad)
		tx := x - pad
		switch align {
		case .Left:
		case .Center: tx = x - w * 0.5
		case .Right:  tx = x - (w - pad)
		}
		append(out, Draw {
			mesh = &scene.quad, model = target_quad(D, math.round(tx), math.round(y - h * 0.5), w, h), clip_space = true,
			color = {color.r, color.g, color.b, 1}, texture = tt.texture, effect = .UI_Text, opacity = a,
		})
	}
	// Lay the text out inside what the bezel leaves visible from the docked camera
	// (tiling.odin visible_area): the picture runs on under the lip, so a fixed fraction
	// of the desktop puts the label half under the frame. The margin also clears the
	// tube's rounded corners.
	area := screen_text_area(s)
	tint := linalg.lerp(s.tint, Vec3{1, 1, 1}, 0.35)
	lh := D.y * 0.055
	label := fmt.tprintf("%02d %s", i + 1, ws.name)
	lx, ly := area[0], area[1] + lh * 0.5
	text(out, D, fmt.tprintf("mon.label.%d", i), &ui.font_mono_bold, label, lh, lx, ly, .Left, tint, 1)
	if s.style == 7 {
		for k in 0 ..< 4 {
			text(out, D, fmt.tprintf("mon.stat.%d.%d", i, k), &ui.font_mono_bold, b.stats_text[k], D.y * 0.085, lx, area[1] + area[3] * (0.25 + f32(k) * 0.2), .Left, {0.4, 0.95, 1.0}, 1)
		}
	}
	if s.focus > 0.01 {
		a := s.focus
		hint := fmt.tprintf("[ %s+Q ]  OPEN A TERMINAL", strings.to_upper(scene.mod_name, context.temp_allocator))
		blink := 0.75 + 0.25 * math.sin(scene.time * 3)
		hh := D.y * 0.034
		hx, hy := area[0] + area[2] * 0.5, area[1] + area[3] - hh * 1.5
		text(out, D, fmt.tprintf("mon.hint.%d", i), &ui.font_mono_bold, hint, hh, hx, hy, .Center, {0.4, 0.95, 1.0}, a * blink)
	}
}
