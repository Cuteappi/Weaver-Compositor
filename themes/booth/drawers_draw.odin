// Drawing the drawers: the tiles, the search bar, and their light.
package booth

import "core:fmt"
import "core:strings"
import "core:math"
import "core:math/linalg"
import b3 "packages:bindings/box3d"

// ---------------------------------------------------------------------------- drawing

// The tiles (simulated, or riding in their drawer), the group labels, the drawer lights'
// LED strips and the search bars.
drawers_build_draws :: proc(solid, glow: ^[dynamic]Draw) {
	d := &drawers
	T :: linalg.matrix4_translate_f32
	S :: linalg.matrix4_scale_f32
	for i in 0 ..< DRAWER_COUNT {
		k := booth.drawer_anim[i]
		m := drawer_frame(i, k)
		// the label holder's paper (booth.odin's drawer model has the holder itself)
		append(solid, Draw {
			mesh = &scene.quad, model = m * T({0, -0.035, 0.0094}) * S({0.088, 0.03, 1}),
			color = {1, 1, 1, 1}, texture = group_label(i), effect = .Metal, opacity = 1, extra = {3, 0, 0},
		})
		search_bar(solid, glow, i, m)
		if k < 0.01 do continue
		// an LED strip on the inside of the front, under its top edge, lights the tray
		// (drawers_uniforms)
		append(solid, Draw {
			mesh = &booth.box, model = m * T({0, 0.098, TRAY_FRONT - 0.0015}) * S({0.56, 0.003, 0.003}),
			color = {1.0, 0.86, 0.7, 1}, effect = .Neon, intensity = k, opacity = 1,
		})
		if i == d.live || d.groups[i].count == 0 do continue
		g := &d.groups[i]
		for t in g.first ..< g.first + g.count {
			tile := &d.tiles[t]
			if tile.has_rest do tile_draws(solid, tile, m * trs(tile.rest_pos, tile.rest_rot, 1), 0)
		}
	}
	for o in physics.objects {
		t := o.kind - TILE_KIND
		if t < 0 || t >= len(d.tiles) do continue
		wt := b3.Body_GetTransform(o.body)
		tile_draws(solid, &d.tiles[t], trs(wt.p, wt.q, 1), o.hover)
	}
}

// A tile: a glossy body in a dark tint of the app's colour, the icon on top and the name
// printed on its front edge. The icon glows a little, more when the tile matches the
// search, is hovered, selected (it also lifts) or launching; tiles that do not match the
// search dim.
@(private = "file")
tile_draws :: proc(out: ^[dynamic]Draw, t: ^App_Tile, model: Mat4, hover: f32) {
	T :: linalg.matrix4_translate_f32
	S :: linalg.matrix4_scale_f32
	searching := len(drawers.query) > 0
	dim: f32 = 0.75 if searching && t.score == 0 else 0
	glow := 0.28 + (0.45 if searching && t.score > 0 else 0) + hover * 0.35 + t.sel * 1.1 + t.pop * 2.5
	lit := max(hover, t.sel * 0.8)
	m := T({0, t.sel * 0.014, 0}) * model
	body := t.tint * (1 - dim)
	append(out, Draw {
		mesh = &drawers.body_mesh, model = m, color = {body.r, body.g, body.b, 1},
		effect = .Metal, opacity = 1, highlight = lit, extra = {5, 0, 0},
	})
	top := linalg.matrix4_from_quaternion_f32(quat_axis_angle({1, 0, 0}, -math.PI / 2))
	append(out, Draw {
		mesh = &scene.quad, model = m * T({0, TILE_SIZE.y * 0.5 + 0.0003, 0}) * top * S({0.058, 0.058, 1}),
		color = {body.r, body.g, body.b, 1}, texture = t.face, effect = .Metal, opacity = 1,
		highlight = lit, extra = {8, 0, 0}, uv_rect = {glow, dim, 0, 0},
	})
	append(out, Draw {
		mesh = &scene.quad, model = m * T({0, 0, TILE_SIZE.z * 0.5 + 0.0003}) * S({0.058, 0.058 * f32(LABEL_H) / f32(LABEL_W), 1}),
		color = {body.r, body.g, body.b, 1}, texture = t.label, effect = .Metal, opacity = 1,
		highlight = lit, extra = {8, 0, 0}, uv_rect = {0.25 + t.sel * 0.5 + t.pop, dim, 0, 0},
	})
}

// The search bar: a VFD strip in a black housing on the drawer's top lip, tilted up
// towards whoever looks into the drawer. Dark glass on every drawer; on the open one it
// lights up with the search text and a blinking cursor on the left, and the selected app
// with the match count (or the drawer's name) on the right.
@(private = "file")
search_bar :: proc(solid, glow: ^[dynamic]Draw, i: int, m: Mat4) {
	d := &drawers
	T :: linalg.matrix4_translate_f32
	S :: linalg.matrix4_scale_f32
	tilt := quat_axis_angle({1, 0, 0}, -math.PI / 3)
	frame := m * T({0, 0.1235, -0.011}) * linalg.matrix4_from_quaternion_f32(tilt)
	append(solid, Draw {
		mesh = &booth.box, model = frame * T({0, 0, -0.0105}) * S({0.64, 0.032, 0.02}),
		color = {0.014, 0.014, 0.016, 1}, effect = .Metal, opacity = 1, extra = {5, 0, 0},
	})
	on := i == d.view
	append(solid, Draw {
		mesh = &scene.quad, model = frame * T({0, 0, 0.0003}) * S({0.6, 0.024, 1}),
		color = {0.05, 0.05, 0.05, 1}, effect = .Device, opacity = 1, extra = {10, 0, 0}, uv_rect = {1 if on else 0, 0, 0, 0},
	})
	if !on do return

	rot := linalg.quaternion_from_matrix4_f32(m) * tilt
	right := linalg.normalize(xf(frame, {1, 0, 0}) - xf(frame, {}))
	VFD :: Vec3{0.3, 1.0, 0.82}
	cursor := "_" if math.mod(scene.time, 1) < 0.55 else " "
	left := fmt.tprintf("> %s%s", string(d.query[:]), cursor)
	world_text(glow, "drawers.search.left", &ui.font_mono_bold, left, 48, xf(frame, {-0.15, 0, 0.0008}), rot, right, 0.0068, .Left, VFD, 2.4, 2, 9)
	name := ""
	if d.selected >= 0 do name = strings.to_upper(d.apps[d.tiles[d.selected].app].name, context.temp_allocator)
	if len(name) > 22 do name = fmt.tprintf("%s~", name[:21])
	status := fmt.tprintf("< %s >", d.groups[i].name)
	if len(d.query) > 0 do status = fmt.tprintf("%d MATCH%s", d.matches, "" if d.matches == 1 else "ES")
	if disp := spawn_display(); disp != "" do status = fmt.tprintf("%s  ON %s", status, strings.to_upper(disp, context.temp_allocator))
	text := fmt.tprintf("%s   %s", name, status) if name != "" else status
	world_text(glow, "drawers.search.right", &ui.font_mono_bold, text, 48, xf(frame, {0.15, 0, 0.0008}), rot, right, 0.0068, .Right, VFD, 2.0, 2, 9)
}

// The open drawers' LED strips, as line lights (after booth_uniforms filled its own).
drawers_uniforms :: proc(u: ^Frame_Uniforms) {
	n := int(u.world.x)
	for i in 0 ..< DRAWER_COUNT {
		k := booth.drawer_anim[i]
		if k < 0.01 || n >= MAX_LIGHTS do continue
		m := drawer_frame(i, k)
		// (moved up and into the tray: right at the strip it would flood the front and
		// leave a hot spot on the floor below it)
		a, b := xf(m, {-0.24, 0.2, TRAY_FRONT - 0.12}), xf(m, {0.24, 0.2, TRAY_FRONT - 0.12})
		c := Vec3{1.0, 0.86, 0.7} * 0.4 * k
		u.lights_a[n] = {a.x, a.y, a.z, 0.7}
		u.lights_b[n] = {b.x, b.y, b.z, 0}
		u.lights_c[n] = {c.r, c.g, c.b, 0}
		n += 1
	}
	u.world.x = f32(n)
}
