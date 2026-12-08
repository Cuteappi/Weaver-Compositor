// The drawers each frame: sliding, the tiles' physics, and their icon textures.
package booth

import "core:fmt"
import "core:strings"
import "core:math/linalg"
import b3 "packages:bindings/box3d"

// ---------------------------------------------------------------------------- update

drawers_update :: proc(dt: f32) {
	d := &drawers
	apps_check()
	if scene.current >= 0 do d.last_docked = scene.current
	// Any flight elsewhere (MOD+0, a workspace, Tab) ends the drawer view.
	if d.view >= 0 && !scene_looking_at() {
		booth.drawer_open[d.view] = false
		d.view = -1
	}
	for &t, i in d.tiles {
		t.pop = max(t.pop - dt * 2.2, 0)
		t.sel = damp(t.sel, 1 if i == d.selected && d.view >= 0 else 0, 14, dt)
	}

	// Grabbing a tile picks it up out of the pile. The grab holds the point at a fixed
	// distance along the pointer's ray, and seen from above that keeps it near the tray's
	// floor; held higher, a flick can throw it over the walls.
	g := &physics.grab
	if !g.active {
		d.lifted = false
	} else if !d.lifted && g.object < len(physics.objects) && physics.objects[g.object].kind >= TILE_KIND {
		d.lifted = true
		dir := linalg.normalize(g.target - scene.camera.eye)
		g.distance -= TILE_LIFT
		g.target -= dir * TILE_LIFT
	}

	if d.launch >= 0 && scene.time >= d.launch_at {
		t := d.launch
		d.launch = -1
		spawn(app_command(&d.apps[d.tiles[t].app]), d.apps[d.tiles[t].app].name)
		if d.view >= 0 do booth.drawer_open[d.view] = false
		d.view = -1
		// a new window opens on the current workspace (scene_handle_window_events)
		scene_go_to(d.return_to if d.return_to >= 0 else d.last_docked)
	}

	// The live drawer starts closing: freeze its tiles.
	if d.live >= 0 && !booth.drawer_open[d.live] do freeze(d.live)
	// The viewed drawer has finished opening: bring its tray and tiles to life.
	if d.live < 0 && d.view >= 0 && booth.drawer_open[d.view] && booth.drawer_anim[d.view] > 0.995 && physics.ok {
		go_live(d.view)
	}
	if d.live >= 0 && len(d.drops) > 0 && scene.time >= d.next_drop {
		drop(pop_front(&d.drops))
		d.next_drop = scene.time + TILE_DROP_EVERY
	}
}

@(private)
tile_object :: proc(t: int) -> int {
	for o, i in physics.objects do if o.kind == TILE_KIND + t do return i
	return -1
}

@(private = "file")
TILE_MATERIAL :: Phys_Material{density = 1100, friction = 0.55, restitution = 0.3}

// Static colliders for the tray (floor, side walls, drawer front, the divider), thicker
// than the steel so fast tiles cannot tunnel through, then the tiles.
@(private = "file")
go_live :: proc(i: int) {
	d := &drawers
	d.live = i
	m := drawer_frame(i, 1)
	bd := b3.DefaultBodyDef()
	bd.position = xf(m, {})
	bd.rotation = linalg.quaternion_from_matrix4_f32(m)
	d.tray = b3.CreateBody(physics.world, bd)
	sd := b3.DefaultShapeDef()
	sd.baseMaterial.friction = 0.6
	sd.baseMaterial.restitution = 0.2
	T :: 0.03 // collider thickness, outwards from the inside faces
	Box :: struct { c, h: Vec3 }
	zc := (TRAY_FRONT + TRAY_BACK) * 0.5
	zh := (TRAY_FRONT - TRAY_BACK) * 0.5 + T
	ymid := (TRAY_FLOOR + TRAY_WALL) * 0.5
	yh := (TRAY_WALL - TRAY_FLOOR) * 0.5
	boxes := [?]Box {
		{{0, TRAY_FLOOR - T, zc}, {TRAY_X + T, T, zh}},
		{{-TRAY_X - T, ymid, zc}, {T, yh, zh}},
		{{TRAY_X + T, ymid, zc}, {T, yh, zh}},
		{{0, -0.001, TRAY_FRONT + T}, {TRAY_X + T, 0.118, T}}, // the drawer front, up to its top edge
		{{0, ymid, TRAY_BACK - T}, {TRAY_X + T, yh, T}},
	}
	for bx in boxes {
		hull := b3.MakeOffsetBoxHull(bx.h.x, bx.h.y, bx.h.z, bx.c)
		_ = b3.CreateHullShape(d.tray, sd, &hull.base)
	}

	g := &d.groups[i]
	clear(&d.drops)
	for t in g.first ..< g.first + g.count {
		tile := &d.tiles[t]
		if tile.has_rest {
			add_tile_body(t, xf(m, tile.rest_pos), linalg.quaternion_from_matrix4_f32(m) * tile.rest_rot)
		} else {
			append(&d.drops, t)
		}
	}
	// a random order makes a natural pile
	for k := len(d.drops) - 1; k > 0; k -= 1 {
		j := int(rng_next(&d.rng) % u32(k + 1))
		d.drops[k], d.drops[j] = d.drops[j], d.drops[k]
	}
	d.next_drop = scene.time
}

@(private = "file")
add_tile_body :: proc(t: int, pos: Vec3, rot: Quat) {
	physics_add_object(Phys_Box{TILE_SIZE * 0.5}, TILE_MATERIAL, pos, rot, TILE_KIND + t)
}

// Drops a tile into the live drawer from a little above, at a random spot over the tray
// with some tilt; each falls from higher than the last, so the later ones land on and
// against the earlier ones and the pile looks thrown together.
@(private = "file")
drop :: proc(t: int) {
	d := &drawers
	i := d.live
	r := &d.rng
	k := d.groups[i].count - len(d.drops) // how many dropped before this one
	m := TILE_SIZE.x * 0.75
	pos := Vec3 {
		rng_range(r, -TRAY_X + m, TRAY_X - m),
		TRAY_WALL + 0.03 + f32(k) * 0.012,
		rng_range(r, TRAY_BACK + m, TRAY_FRONT - m),
	}
	tilt := quat_axis_angle(linalg.normalize(Vec3{rng_range(r, -1, 1), 0, rng_range(r, -1, 1)}), rng_range(r, 0, 0.5))
	yaw := quat_axis_angle({0, 1, 0}, rng_range(r, -0.35, 0.35))
	frame := drawer_frame(i, 1)
	add_tile_body(t, xf(frame, pos), linalg.quaternion_from_matrix4_f32(frame) * tilt * yaw)
	if o := tile_object(t); o >= 0 do physics_set_velocity(o, {0, -0.8, 0}, {})
}

// Remembers where each tile lies in the tray and takes the drawer out of the physics
// world. Tiles outside the tray (in the street) will drop in again next time.
@(private = "file")
freeze :: proc(i: int) {
	d := &drawers
	m := drawer_frame(i, 1)
	inv := linalg.inverse(m)
	inv_rot := linalg.quaternion_inverse(linalg.quaternion_from_matrix4_f32(m))
	g := &d.groups[i]
	for t in g.first ..< g.first + g.count {
		tile := &d.tiles[t]
		o := tile_object(t)
		if o < 0 {
			tile.has_rest = false
			continue
		}
		wt := b3.Body_GetTransform(physics.objects[o].body)
		p := xf(inv, wt.p)
		tile.has_rest = abs(p.x) < TRAY_X + 0.01 && p.z > TRAY_BACK - 0.01 && p.z < TRAY_FRONT + 0.01 && p.y > TRAY_FLOOR - 0.02 && p.y < TRAY_WALL + 0.06
		tile.rest_pos = p
		tile.rest_rot = inv_rot * wt.q
		physics_remove_object(o)
	}
	b3.DestroyBody(d.tray)
	clear(&d.drops)
	d.live = -1
}

// The icon of the app a window belongs to (by its xdg app_id), for the title bar down a
// TV's side: the installed app whose desktop file id, program or icon name matches, else
// a generated face. Made once per app_id and kept.
app_icon_texture :: proc(app_id: string) -> Texture_Handle {
	d := &drawers
	if app_id == "" do return {}
	if t, ok := d.window_icons[app_id]; ok do return t
	id := strings.to_lower(app_id, context.temp_allocator)
	found: ^App
	for &a in d.apps {
		desk := strings.to_lower(strings.trim_suffix(a.id, ".desktop"), context.temp_allocator)
		last := desk[strings.last_index_byte(desk, '.') + 1:]
		if a.wm_class == id || desk == id || last == id || a.program == id || strings.to_lower(a.icon, context.temp_allocator) == id {
			found = &a
			break
		}
	}
	// no installed app for it: the icon theme may still have one named after the app_id
	// (or its last part: org.gnome.Nautilus -> nautilus), else a generated face
	px: []u32
	if found != nil {
		px = apps_icons({found})[0]
	} else {
		probe := App{name = app_id, icon = app_id}
		px = apps_icons({&probe})[0]
		if dot := strings.last_index_byte(app_id, '.'); dot >= 0 && dot + 1 < len(app_id) {
			probe2 := App{name = app_id[dot + 1:], icon = strings.to_lower(app_id[dot + 1:], context.temp_allocator)}
			if icon_path(probe.icon) == "" do px = apps_icons({&probe2})[0]
		}
	}
	t := texture_create(APP_ICON_PX, APP_ICON_PX, opaque = false)
	if px != nil do texture_upload(t, raw_data(px), APP_ICON_PX * 4, APP_ICON_PX, APP_ICON_PX)
	d.window_icons[strings.clone(app_id)] = t
	return t
}

// Icon and name textures for a drawer's tiles, and its label, when it is first opened.
@(private)
load_textures :: proc(i: int) {
	d := &drawers
	g := &d.groups[i]
	if g.ready do return
	g.ready = true
	apps := make([]^App, g.count, context.temp_allocator)
	for k in 0 ..< g.count do apps[k] = &d.apps[d.tiles[g.first + k].app]
	icons := apps_icons(apps)
	for k in 0 ..< g.count {
		t := &d.tiles[g.first + k]
		t.face = texture_create(APP_ICON_PX, APP_ICON_PX, opaque = false)
		texture_upload(t.face, raw_data(icons[k]), APP_ICON_PX * 4, APP_ICON_PX, APP_ICON_PX)
		name := apps[k].name
		if len(name) > 22 do name = fmt.tprintf("%s…", name[:20])
		t.label = canvas_texture(&ui.font_bold, name, LABEL_W, LABEL_H, 40)
	}
}

// The group name on the drawer's label holder, made when the booth is first drawn.
@(private)
group_label :: proc(i: int) -> Texture_Handle {
	g := &drawers.groups[i]
	if texture_get(g.label) == nil do g.label = canvas_texture(&ui.font_mono_bold, g.name, 264, 90, 56)
	return g.label
}

LABEL_W :: 288 // the printed name on a tile's front edge (0.058 x 0.011 m)
LABEL_H :: 56

@(private = "file")
canvas_texture :: proc(font: ^Font, text: string, w, h: i32, px: f32) -> Texture_Handle {
	pix := text_canvas(font, text, w, h, px)
	tex := texture_create(u32(w), u32(h), opaque = false)
	texture_upload(tex, raw_data(pix), int(w) * 4, u32(w), u32(h))
	return tex
}
