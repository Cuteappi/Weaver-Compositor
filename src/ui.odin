// The 2D layer: glass top bar, desktop clock widget, arrival titles, overview tags,
// toasts, editor bar and the cursor. (In the booth the docked TV's frame takes the bar's
// place, see frame.odin.) Drawn in screen pixels after post-processing, on top
// of the 3D "wallpaper" and the windows.
package wc

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

// Palette (sRGB): neon cyan and magenta on smoked, purple-tinted glass.
UI_ACCENT    :: [4]f32{0.35, 0.95, 1.00, 1}
UI_HOT       :: [4]f32{1.00, 0.30, 0.72, 1}
UI_TEXT      :: [4]f32{0.96, 0.94, 0.98, 1}
UI_TEXT_DIM  :: [4]f32{0.70, 0.64, 0.78, 1}
UI_GLASS     :: [4]f32{0.05, 0.02, 0.07, 0.62}
UI_BORDER    :: [4]f32{1.0, 0.45, 0.85, 0.16}
UI_WARN      :: [4]f32{1.00, 0.55, 0.45, 1}

UI_State :: struct {
	font_regular, font_medium, font_bold: Font,
	font_mono, font_mono_bold, font_cjk: Font,
	font_panel:   Font, // the legends printed on a TV's case (Michroma, assets/fonts)
	font_vfd:     Font, // the TVs' title strips: a dot-matrix vacuum fluorescent display (Doto, assets/fonts)
	texts:        map[string]^Text_Texture,
	out:          ^[dynamic]Draw,
	s:            f32, // UI scale (1 at 1080p)
	arrive_time:  f32, // when the current workspace was entered (arrival title)
	overview_alpha: f32,
}

ui: UI_State

ui_init :: proc() {
	ui.font_regular = font_load({"/usr/share/fonts/noto/NotoSans-Regular.ttf", "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf"})
	ui.font_medium = font_load({"/usr/share/fonts/noto/NotoSans-Medium.ttf", "/usr/share/fonts/noto/NotoSans-Regular.ttf"})
	ui.font_bold = font_load({"/usr/share/fonts/noto/NotoSans-Bold.ttf", "/usr/share/fonts/noto/NotoSans-Medium.ttf"})
	ui.font_mono = font_load({"/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf", "/usr/share/fonts/noto/NotoSansMono-Regular.ttf", "/usr/share/fonts/TTF/DejaVuSansMono.ttf"})
	ui.font_mono_bold = font_load({"/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Bold.ttf", "/usr/share/fonts/noto/NotoSansMono-Bold.ttf", "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf"})
	// a wide, squared-off face like the Microgramma lettering on 70s and 80s sets; WC ships
	// it (OFL), so look next to the binary first, then fall back to the mono
	ui.font_panel = font_load({
		data_file("../assets/fonts/Michroma-Regular.ttf"), data_file("../share/weaver/fonts/Michroma-Regular.ttf"),
		"/usr/share/weaver/fonts/Michroma-Regular.ttf",
		"/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Bold.ttf", "/usr/share/fonts/noto/NotoSansMono-Bold.ttf",
	})
	// a dot-matrix face for the glowing title strips, like the VFD readouts on 80s decks and
	// VCRs (Doto, OFL, a static bold instance with softened dots)
	ui.font_vfd = font_load({
		data_file("../assets/fonts/Doto-Bold.ttf"), data_file("../share/weaver/fonts/Doto-Bold.ttf"),
		"/usr/share/weaver/fonts/Doto-Bold.ttf",
		"/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf", "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
	})
	ui.font_cjk = font_load({"/usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc", "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", "/usr/share/fonts/noto/NotoSans-Bold.ttf"})
	ui.arrive_time = -100
}

// sRGB colour -> linear (shaders work in linear; the swapchain encodes back to sRGB).
srgb :: proc(c: [4]f32) -> [4]f32 {
	lin :: proc(x: f32) -> f32 {
		return x / 12.92 if x <= 0.04045 else math.pow((x + 0.055) / 1.055, 2.4)
	}
	return {lin(c.r), lin(c.g), lin(c.b), c.a}
}

with_alpha :: proc(c: [4]f32, a: f32) -> [4]f32 {
	return {c.r, c.g, c.b, c.a * a}
}

// Unit quad -> pixel rect in clip space (Vulkan clip space: y down).
quad_model :: proc(x, y, w, h: f32) -> Mat4 {
	W, H := f32(scene.output.x), f32(scene.output.y)
	return Mat4 {
		w / W * 2, 0, 0, (x + w * 0.5) / W * 2 - 1,
		0, -h / H * 2, 0, (y + h * 0.5) / H * 2 - 1,
		0, 0, 1, 0,
		0, 0, 0, 1,
	}
}

ui_rect :: proc(x, y, w, h: f32, fill: [4]f32, radius: f32, border: [4]f32 = {}, border_w: f32 = 0, shadow: f32 = 0, opacity: f32 = 1) {
	b := srgb(border)
	append(ui.out, Draw {
		mesh = &scene.quad, model = quad_model(x - shadow, y - shadow, w + 2 * shadow, h + 2 * shadow),
		color = srgb(fill), uv_rect = {radius, border_w, shadow, 0.35},
		extra = b.rgb, intensity = b.a, effect = .UI_Rect, opacity = opacity,
	})
}

// Frosted glass panel: the blurred scene behind it, tinted, with a hairline border.
ui_glass :: proc(x, y, w, h: f32, radius: f32, opacity: f32 = 1, tint: [4]f32 = UI_GLASS) {
	b := srgb(UI_BORDER)
	append(ui.out, Draw {
		mesh = &scene.quad, model = quad_model(x - 24 * ui.s, y - 24 * ui.s, w + 48 * ui.s, h + 48 * ui.s),
		color = srgb(tint), uv_rect = {radius, 1, 24 * ui.s, 0.28},
		extra = b.rgb, intensity = b.a, effect = .UI_Glass, backdrop = true, opacity = opacity,
	})
}

Align :: enum {
	Left,
	Center,
	Right,
}

// The cached texture for a line of text, re-rendered only when the text changes.
ui_text_texture :: proc(id: string, font: ^Font, text: string, px: f32) -> ^Text_Texture {
	tt, ok := ui.texts[id]
	if !ok {
		tt = new(Text_Texture)
		ui.texts[strings.clone(id)] = tt
	}
	text_texture_set(tt, font, text, math.round(px), pad = 2)
	return tt
}

// Size of a line of text in pixels (without padding).
ui_measure :: proc(id: string, font: ^Font, text: string, px: f32) -> [2]f32 {
	tt := ui_text_texture(id, font, text, px)
	return {f32(tt.size.x - 2 * tt.pad), f32(tt.size.y - 2 * tt.pad)}
}

// Draws text with its box's top edge at y. Returns the text size.
ui_text :: proc(id: string, font: ^Font, text: string, px: f32, x, y: f32, color: [4]f32, align := Align.Left, opacity: f32 = 1) -> [2]f32 {
	if text == "" do return {}
	tt := ui_text_texture(id, font, text, px)
	if texture_get(tt.texture) == nil do return {}
	w, h := f32(tt.size.x), f32(tt.size.y)
	pad := f32(tt.pad)
	tx := x - pad
	switch align {
	case .Left:
	case .Center: tx = x - (w - 2 * pad) * 0.5 - pad
	case .Right:  tx = x - (w - 2 * pad) - pad
	}
	append(ui.out, Draw {
		mesh = &scene.quad, model = quad_model(math.round(tx), math.round(y - pad), w, h),
		color = srgb(color), texture = tt.texture, effect = .UI_Text, opacity = opacity,
	})
	return {w - 2 * pad, h - 2 * pad}
}

// Projects a world point to output pixels. ok = in front of the camera.
project :: proc(p: Vec3) -> (pos: Vec2, ok: bool) {
	view, proj := camera_view_proj()
	clip := proj * view * Vec4{p.x, p.y, p.z, 1}
	if clip.w <= 0.01 do return {}, false
	ndc := clip.xy / clip.w
	return {(ndc.x * 0.5 + 0.5) * f32(scene.output.x), (ndc.y * 0.5 + 0.5) * f32(scene.output.y)}, true
}

ui_on_arrive :: proc() {
	ui.arrive_time = scene.time
}

// ---------------------------------------------------------------------------- layout

ui_build :: proc(out: ^[dynamic]Draw, dt: f32) {
	ui.out = out
	W, H := f32(scene.output.x), f32(scene.output.y)
	ui.s = clamp(H / 1080, 0.85, 1.6)
	s := ui.s

	ui.overview_alpha = damp(ui.overview_alpha, 1 if scene.current < 0 else 0, 6, dt)

	// The empty-workspace clock lives on the CRT itself (booth.odin draw_monitor).
	if ui.overview_alpha > 0.01 do booth_tags(ui.overview_alpha)
	// The bar, the arrival title and docked messages are parts of the TV (frame.odin).
	if docked_workspace() < 0 {
		prop_tooltip(W, H)
		toast(W, s)
	}
	editor_bar(W, H, s)
	shot_ui(W, H, s)
	perf_draw(W, H, s) // MOD+Shift+P
	if gun_held() {
		crosshair()
	} else if !screenshot_capturing() {
		cursor() // a screenshot is the screen without the pointer
	}
}

// Booth overview: a small chip above each monitor (number, name, and the app on it).
@(private = "file")
booth_tags :: proc(a: f32) {
	s := ui.s
	for &ws, i in scene.workspaces {
		sc := &ws.screen
		p, ok := project(sc.pos + sc.up * (sc.height * 0.5 + tv_top_bezel(sc.height) + 0.012))
		if !ok do continue
		count := ws_window_count(&ws)
		occupied := count > 0
		label := fmt.tprintf("%02d %s", i + 1, ws.name)
		size := ui_measure(fmt.tprintf("bt.%d", i), &ui.font_mono_bold, label, 11 * s)
		app := ""
		if occupied {
			fw := ws_focused_window(&ws)
			app = window_app_id(fw)
			if app == "" do app = window_title(fw)
			if len(app) > 16 do app = fmt.tprintf("%s…", app[:15])
			if count > 1 do app = fmt.tprintf("%s +%d", app, count - 1)
		}
		app_w := ui_measure(fmt.tprintf("bt.app.%d", i), &ui.font_mono, app, 11 * s).x + 10 * s if app != "" else 0
		w := size.x + app_w + 26 * s
		h := 20 * s
		hovered := scene.hotspots[ws.hotspot].hover
		x := p.x - w * 0.5
		y := p.y - h - (2 + 4 * hovered) * s
		ui_glass(x, y, w, h, 4 * s, a)
		dot := UI_HOT if occupied else with_alpha(UI_TEXT, 0.3)
		ui_rect(x + 8 * s, y + h * 0.5 - 2.5 * s, 5 * s, 5 * s, dot, 1 * s, opacity = a)
		col := UI_ACCENT if hovered > 0.5 || i == scene.current else UI_TEXT
		ui_text(fmt.tprintf("bt.%d", i), &ui.font_mono_bold, label, 11 * s, x + 18 * s, y + h * 0.5 - 11 * s * 0.66, col, opacity = a)
		if app != "" {
			ui_text(fmt.tprintf("bt.app.%d", i), &ui.font_mono, app, 11 * s, x + 28 * s + size.x, y + h * 0.5 - 11 * s * 0.66, UI_TEXT_DIM, opacity = a)
		}
	}
}

// Next to the pointer over a booth prop: what it is and what a click does.
@(private = "file")
prop_tooltip :: proc(W, H: f32) {
	@(static) alpha: f32
	@(static) last_name, last_action: string
	name, action, ok := booth_tooltip()
	if ok {
		delete(last_name)
		delete(last_action)
		last_name = strings.clone(name)
		last_action = strings.clone(action)
	}
	alpha = clamp(alpha + (0.12 if ok else -0.2), 0, 1)
	if alpha <= 0 || last_name == "" do return
	s := ui.s
	a := ease_in_out_cubic(alpha)
	head := ui_measure("tip.name", &ui.font_mono_bold, last_name, 11 * s)
	body := ui_measure("tip.action", &ui.font_regular, last_action, 13 * s)
	w := max(head.x, body.x + 18 * s) + 28 * s
	h := head.y + body.y + 22 * s
	x := clamp(input.mouse.x + 18 * s, 8 * s, W - w - 8 * s)
	y := clamp(input.mouse.y + 20 * s, 60 * s, H - h - 8 * s)
	ui_glass(x, y, w, h, 8 * s, a)
	ui_rect(x, y + 8 * s, 2.5 * s, h - 16 * s, UI_HOT, 1 * s, opacity = a)
	ui_text("tip.name", &ui.font_mono_bold, last_name, 11 * s, x + 14 * s, y + 9 * s, UI_ACCENT, opacity = a)
	ui_rect(x + 14 * s, y + 15 * s + head.y, 10 * s, 10 * s, {1, 1, 1, 0.14}, 2 * s, opacity = a)
	ui_text("tip.click", &ui.font_mono_bold, "L", 8 * s, x + 16.5 * s, y + 16 * s + head.y, UI_TEXT, opacity = a)
	ui_text("tip.action", &ui.font_regular, last_action, 13 * s, x + 32 * s, y + 12 * s + head.y, UI_TEXT, opacity = a)
}

@(private = "file")
toast :: proc(W, s: f32) {
	if scene.time >= script.toast_until || script.toast_msg == "" do return
	a := clamp((script.toast_until - scene.time) * 3, 0, 1)
	label := "Script error" if script.toast_error else "WC"
	msg := script.toast_msg
	if len(msg) > 90 do msg = fmt.tprintf("%s…", msg[:88])
	head := ui_measure("toast.head", &ui.font_bold, label, 12 * s)
	body := ui_measure("toast.body", &ui.font_regular, msg, 14 * s)
	w := max(head.x, body.x) + 40 * s
	h := head.y + body.y + 30 * s
	x := W - 12 * s - w
	y := 62 * s
	ui_glass(x, y, w, h, 12 * s, a)
	accent := UI_WARN if script.toast_error else UI_ACCENT
	ui_rect(x + 10 * s, y + 12 * s, 3 * s, h - 24 * s, accent, 1.5 * s, opacity = a)
	ui_text("toast.head", &ui.font_bold, label, 12 * s, x + 24 * s, y + 12 * s, accent, opacity = a)
	ui_text("toast.body", &ui.font_regular, msg, 14 * s, x + 24 * s, y + 18 * s + head.y, UI_TEXT, opacity = a)
}

@(private = "file")
editor_bar :: proc(W, H, s: f32) {
	if !editor.active do return
	sel := "Click a monitor to select it" if editor.selected < 0 else fmt.tprintf("Selected  %s", editor_selection_name())
	keys := fmt.tprintf("Drag  move     Shift+Drag  depth     Right drag  orbit     %s+S  save     %s+E  done", scene.mod_name, scene.mod_name)
	a := ui_measure("ed.sel", &ui.font_bold, sel, 14 * s)
	b := ui_measure("ed.keys", &ui.font_regular, keys, 13 * s)
	w := a.x + b.x + 70 * s
	h := 44 * s
	x := (W - w) * 0.5
	y := H - h - 18 * s
	ui_glass(x, y, w, h, h * 0.5)
	ui_rect(x + 16 * s, y + h * 0.5 - 4 * s, 8 * s, 8 * s, {1.0, 0.72, 0.35, 1}, 4 * s)
	ui_text("ed.sel", &ui.font_bold, sel, 14 * s, x + 32 * s, y + h * 0.5 - 14 * s * 0.68, UI_TEXT)
	ui_text("ed.keys", &ui.font_regular, keys, 13 * s, x + 50 * s + a.x, y + h * 0.5 - 13 * s * 0.68, UI_TEXT_DIM)
}

// The pistol's crosshair in the middle of the screen: four short neon ticks round a gap
// and a dot, with a dark outline so it reads over any picture; it opens up on a shot.
@(private = "file")
crosshair :: proc() {
	s := ui.s
	cx, cy := math.round(f32(scene.output.x) * 0.5), math.round(f32(scene.output.y) * 0.5)
	kick := booth.gun_recoil
	gap := (6 + 10 * kick) * s
	l := 9 * s
	t := max(math.round(2 * s), 2)
	col := [4]f32{0.55, 1.0, 0.85, 0.95}
	dark := [4]f32{0, 0, 0, 0.55}
	ticks := [4][4]f32{
		{cx - gap - l, cy - t * 0.5, l, t}, {cx + gap, cy - t * 0.5, l, t},
		{cx - t * 0.5, cy - gap - l, t, l}, {cx - t * 0.5, cy + gap, t, l},
	}
	for r in ticks do ui_rect(r[0] - 1, r[1] - 1, r[2] + 2, r[3] + 2, dark, 1)
	for r in ticks do ui_rect(r[0], r[1], r[2], r[3], col, 1)
	ui_rect(cx - t * 0.5 - 1, cy - t * 0.5 - 1, t + 2, t + 2, dark, t)
	ui_rect(cx - t * 0.5, cy - t * 0.5, t, t, col, t * 0.5)
}

// The client's cursor surface replaces the host cursor while over a window.
@(private = "file")
cursor :: proc() {
	seat := &comp.seat
	cs := seat.cursor_surface
	if backend == .Drm && seat.pointer_focus == nil || seat.pointer_focus != nil && !seat.cursor_hidden && (cs == nil || !cs.has_buffer) {
		// on a VT nobody else draws one: ours, from the XCursor theme (xcursor.odin)
		if backend != .Drm || input.scripted do return
		c := xcursor_get(cursor_wanted_shape())
		x := math.round(input.mouse.x - c.hot.x)
		y := math.round(input.mouse.y - c.hot.y)
		append(ui.out, Draw {
			mesh = &scene.quad, model = quad_model(x, y, c.size.x, c.size.y),
			texture = c.texture, effect = .UI_Image, opacity = 1,
		})
		return
	}
	if cs == nil || !cs.has_buffer || seat.cursor_hidden || seat.pointer_focus == nil do return
	x := math.round(input.mouse.x) - f32(seat.cursor_hotspot.x)
	y := math.round(input.mouse.y) - f32(seat.cursor_hotspot.y)
	append(ui.out, Draw {
		mesh = &scene.quad, model = quad_model(x, y, f32(cs.size.x), f32(cs.size.y)),
		texture = cs.texture, effect = .UI_Image, opacity = 1,
	})
}

_ :: linalg
