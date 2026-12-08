// The booth's drawers as an app launcher. Clicking a drawer slides it open and flies the
// camera above it, looking down into the tray. Inside lie your installed apps (apps.odin),
// one chunky physical tile each, sorted into drawers by category: click a tile to launch
// its app, or grab it and throw it, and the tiles smash into each other.
//
// The camera stays in "overview" terms (scene.current = -1, see scene_look_at), so prop
// picking and grabbing loose objects work exactly as in the overview.
//
// Tiles are Box3D bodies only while their drawer is open and still: once it has finished
// sliding out, the tray gets static colliders and the tiles drop in (or reappear where they
// lay last time). When the drawer closes, each tile's pose relative to the tray is kept and
// the bodies are removed; the tiles slide in with the drawer and come back the same way.
// A tile thrown out of the drawer stays in the street until then, and next time drops in
// with the others.
//
// A drawer view is also a keyboard launcher (MOD+D opens it from anywhere): Left/Right go
// from drawer to drawer, Up/Down pick a tile, typing searches every drawer, Enter launches.
// The search bar is a VFD strip on the drawer's top lip, lit while it is the one open.
package booth

import "wc:core"

import "core:fmt"
import "core:hash"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:strings"
import sdl "vendor:sdl3"
import b3 "packages:bindings/box3d"

DRAWER_COUNT    :: 12
DRAWER_TRAVEL   :: f32(0.32) // how far a drawer slides out (booth.odin draws it so)
DRAWER_CAPACITY :: 36        // tiles per drawer before a group spills into a spare one
TILE_SIZE       :: Vec3{0.07, 0.02, 0.07}
TILE_KIND       :: 1000      // physics object kind of tile t: TILE_KIND + t (booth kinds are below)
TILE_DROP_EVERY :: f32(0.03) // seconds between tiles dropping into a freshly opened drawer
LAUNCH_DELAY    :: f32(0.45) // the clicked tile pops before the camera leaves
TILE_LIFT       :: f32(0.2)  // a grabbed tile is picked up this far towards the camera
SLIDE_TIME      :: f32(0.25) // the camera's slide from drawer to drawer (keyboard)

// The open tray's inside, in the drawer's frame (opened; +z towards the viewer): between
// its side walls, on its floor, and between the drawer front and a divider at the cabinet
// face, so every tile stays in the part of the tray that is out in the light.
TRAY_X     :: f32(0.324)
TRAY_FLOOR :: f32(-0.084)
TRAY_WALL  :: f32(0.075) // top of the side walls and the divider
TRAY_FRONT :: f32(-0.022)
TRAY_BACK  :: f32(-0.297)

App_Tile :: struct {
	app:      int, // in drawers.apps
	drawer:   int,
	rest_pos: Vec3, // where it lay in the tray when the drawer closed (drawer frame)
	rest_rot: Quat,
	has_rest: bool,
	pop:      f32,  // launch feedback, 1 -> 0
	sel:      f32,  // selected by the keyboard, animated 0 -> 1
	score:    int,  // how well it matches the search (0 = not at all)
	face:     Texture_Handle, // the icon
	label:    Texture_Handle, // the printed name
	tint:     Vec3,
}

Drawer_Group :: struct {
	name:  string, // on the label holder
	first: int,    // tiles first ..< first + count
	count: int,
	label: Texture_Handle,
	ready: bool,   // textures loaded
	owned: bool,   // name allocated ("DEVELOPMENT 2")
}

@(private = "file")
drawers: struct {
	apps:        [dynamic]App,
	tiles:       [dynamic]App_Tile,
	groups:      [DRAWER_COUNT]Drawer_Group,
	body_mesh:   Mesh,
	apps_stamp:  i64, // the applications folders' modification times, combined
	window_icons: map[string]Texture_Handle, // app_id -> icon, for the TVs' title bars
	apps_check_at: f32,
	view:        int, // the drawer the camera looks into, -1 = none
	live:        int, // the drawer whose tray and tiles are in the physics world, -1 = none
	tray:        b3.BodyId,
	drops:       [dynamic]int, // tiles still to drop into the live drawer
	next_drop:   f32,
	last_docked: int, // where a launched app goes
	launch:      int, // tile being launched, -1 = none
	launch_at:   f32,
	lifted:      bool, // the current grab has picked its tile up
	rng:         Rng,

	// keyboard launcher
	return_to:   int, // where leaving goes: the workspace (or -1, the overview) it opened from
	last_view:   int, // the drawer MOD+D opens
	selected:    int, // tile, -1 = none
	query:       [dynamic]u8,
	matches:     int, // tiles matching the query, in every drawer
}

// Left/Right order: the drawers as they are laid out, row by row from the top, left to
// right (Left/Right skips drawers without apps).
@(private = "file")
NAV_ORDER := [DRAWER_COUNT]int{5, 2, 8, 11, 4, 1, 7, 10, 3, 0, 6, 9}

// Drawers in the order groups fill them: the middle columns before the outer ones, top
// rows first (index = side * 6 + column * 3 + row, row 0 at the bottom).
@(private = "file")
DRAWER_ORDER := [DRAWER_COUNT]int{2, 8, 1, 7, 5, 11, 4, 10, 0, 6, 3, 9}

drawers_init :: proc() {
	d := &drawers
	box := prim_box(TILE_SIZE, 0.0045, 3, 0.02)
	d.body_mesh = builder_mesh(&box)
	d.last_view = DRAWER_ORDER[0]
	d.rng = Rng{state = 0xD4A3_E125}
	drawers_fill()
}

// Apps installed or removed while WC runs (pacman, flatpak, an AppImage's .desktop file)
// show up in the drawers: every two seconds the applications folders' modification times
// are compared, and when one changed the drawers are refilled. That waits until no
// drawer is open, so nothing in your hands or the physics world goes away.
@(private = "file")
apps_check :: proc() {
	d := &drawers
	if scene.time < d.apps_check_at do return
	d.apps_check_at = scene.time + 2
	stamp := apps_dirs_stamp()
	if d.apps_stamp == 0 do d.apps_stamp = stamp
	if stamp == d.apps_stamp do return
	if d.view >= 0 || d.live >= 0 || d.launch >= 0 || physics.grab.active do return // later
	d.apps_stamp = stamp
	before := len(d.apps)
	drawers_clear()
	drawers_fill()
	log.infof("drawers: the installed apps changed (%d -> %d)", before, len(d.apps))
	if len(d.apps) > before do script_toast(fmt.tprintf("%d new app%s in the drawers", len(d.apps) - before, "" if len(d.apps) - before == 1 else "s"), false)
}

// The tiles and groups for the installed apps (the shared mesh stays).
@(private = "file")
drawers_fill :: proc() {
	d := &drawers
	d.view, d.live, d.launch, d.selected, d.return_to = -1, -1, -1, -1, -1
	d.apps = apps_load()
	d.apps_stamp = apps_dirs_stamp()

	// One drawer per non-empty group; a group too big for one drawer spills into spare ones.
	per_group: [App_Group][dynamic]int
	for &a, i in d.apps {
		if per_group[a.group] == nil do per_group[a.group] = make([dynamic]int, context.temp_allocator)
		append(&per_group[a.group], i)
	}
	slots := 0
	for g in App_Group do if len(per_group[g]) > 0 do slots += 1
	next := 0
	for g in App_Group {
		list := per_group[g][:]
		parts := 1
		for len(list) > parts * DRAWER_CAPACITY && slots < DRAWER_COUNT {
			parts += 1
			slots += 1
		}
		for p in 0 ..< parts {
			if len(list) == 0 || next >= DRAWER_COUNT do break
			n := len(list) / (parts - p) + (1 if len(list) % (parts - p) != 0 else 0)
			if p == parts - 1 || next == DRAWER_COUNT - 1 do n = len(list)
			di := DRAWER_ORDER[next]
			next += 1
			grp := &d.groups[di]
			grp.name = core.APP_GROUP_NAMES[g]
			if parts > 1 do grp.name, grp.owned = fmt.aprintf("%s %d", core.APP_GROUP_NAMES[g], p + 1), true
			grp.first = len(d.tiles)
			grp.count = n
			for ai in list[:n] {
				h := hash.fnv32a(transmute([]u8)d.apps[ai].name)
				hue := Vec3{f32(h & 0xff), f32(h >> 8 & 0xff), f32(h >> 16 & 0xff)} / 255
				append(&d.tiles, App_Tile{app = ai, drawer = di, tint = 0.025 + hue * 0.05})
			}
			list = list[n:]
		}
	}
	// Spare drawers keep their junk (floppies, cassettes) under a plain label.
	for &grp in d.groups do if grp.name == "" do grp.name = "JUNK"
	// Each drawer prop is named after its group, so a script can open one by name
	// (wc.prop("DRAWER GAMES")); "DRAWER" alone still finds the first.
	for &p in booth.props do if p.kind == .Drawer do p.name = fmt.aprintf("DRAWER %s", d.groups[p.index].name)
	summary := make([dynamic]string, context.temp_allocator)
	for di in DRAWER_ORDER do if d.groups[di].count > 0 do append(&summary, fmt.tprintf("%s %d", d.groups[di].name, d.groups[di].count))
	log.infof("drawers: %d apps: %v", len(d.apps), summary[:])
}

drawers_shutdown :: proc() {
	d := &drawers
	drawers_clear()
	apps_icons_free()
	if d.body_mesh.index_count > 0 do mesh_free_now(&d.body_mesh)
	d^ = {}
}

// Lets go of the apps, tiles and groups (textures are released, freed once the GPU is done).
@(private = "file")
drawers_clear :: proc() {
	d := &drawers
	for &p in booth.props {
		if p.kind == .Drawer {
			delete(p.name)
			p.name = "DRAWER"
		}
	}
	for &t in d.tiles {
		texture_release(t.face)
		texture_release(t.label)
	}
	for &g in d.groups {
		texture_release(g.label)
		if g.owned do delete(g.name)
	}
	delete(d.tiles)
	delete(d.drops)
	delete(d.query)
	apps_free(&d.apps)
	for k, t in d.window_icons {
		delete(k)
		texture_release(t)
	}
	delete(d.window_icons)
	d.window_icons = {}
	d.tiles, d.drops, d.query = {}, {}, {}
	d.groups = {}
	d.matches = 0
}

drawers_has_apps :: proc(i: int) -> bool {
	return drawers.groups[i].count > 0
}

// The drawer's frame, slid out by its animation (`k`: 0 closed, 1 open).
@(private = "file")
drawer_frame :: proc(i: int, k: f32) -> Mat4 {
	return booth.drawers[i] * linalg.matrix4_translate_f32({0, 0, ease_in_out_cubic(k) * DRAWER_TRAVEL})
}

@(private = "file")
xf :: proc(m: Mat4, p: Vec3) -> Vec3 { return (m * Vec4{p.x, p.y, p.z, 1}).xyz }

// Above the open tray, looking down at 75 degrees: steep enough to see over the drawer
// front to the tiles right behind it, close enough that the tray fills most of the output
// (its width, or its depth plus the front's top edge on a tall output).
@(private = "file")
view_pose :: proc(i: int) -> (eye, target: Vec3) {
	m := drawer_frame(i, 1)
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	tan_v := math.tan(f32(FOV_Y) * 0.5)
	dist := max(0.39 / (tan_v * aspect), 0.2 / tan_v)
	center := Vec3{0, TRAY_FLOOR, (TRAY_FRONT + TRAY_BACK) * 0.5 + 0.012}
	elevation := f32(75) * math.RAD_PER_DEG
	dir := Vec3{0, math.sin(elevation), math.cos(elevation)}
	return xf(m, center + dir * dist), xf(m, center)
}

// ---------------------------------------------------------------------------- input

// A click on drawer i (booth_activate): look into it, switch to it from another, or, when
// already looking into it, close it and go back to the overview.
drawers_click :: proc(i: int) {
	if drawers.view == i {
		drawers_leave()
		return
	}
	open_view(i)
}

// Opens drawer i (closing the one open before) and flies the camera above it. Entering
// the drawer view starts a fresh search and remembers where to go back to.
@(private = "file")
open_view :: proc(i: int, duration: f32 = -1) {
	d := &drawers
	if d.view == i do return
	if d.view >= 0 {
		booth.drawer_open[d.view] = false
	} else {
		d.return_to = scene.current
		clear(&d.query)
		search()
	}
	booth.drawer_open[i] = true
	d.view, d.last_view = i, i
	load_textures(i)
	if len(d.query) == 0 || d.selected < 0 || d.tiles[d.selected].drawer != i do d.selected = first_tile(i)
	eye, target := view_pose(i)
	scene_look_at(eye, target, duration)
}

// Closes the drawer being looked into and flies back to where the view was opened from
// (the overview, or the workspace MOD+D was pressed on). False if there is no drawer view.
drawers_leave :: proc() -> bool {
	d := &drawers
	if d.view < 0 do return false
	booth.drawer_open[d.view] = false
	d.view = -1
	scene_go_to(d.return_to)
	return true
}

// A right press in a drawer view: on a tile it does nothing (it is not a click), anywhere
// else it leaves. False outside drawer views.
drawers_right_click :: proc() -> bool {
	if drawers.view < 0 do return false
	if hovered_tile() < 0 do drawers_leave()
	return true
}

// Releasing the left button on a tile that was pressed without dragging launches it (any
// other release throws or knocks, physics_grab_end). True if it launched.
drawers_grab_release :: proc() -> bool {
	g := &physics.grab
	if !g.active || g.moved || g.object < 0 || g.object >= len(physics.objects) do return false
	t := physics.objects[g.object].kind - TILE_KIND
	if t < 0 do return false
	physics_grab_end()
	launch(t)
	return true
}

// A click on the tile under the pointer (scripted clicks, the middle button). True if
// there was one.
drawers_click_tile :: proc() -> bool {
	t := hovered_tile()
	if t < 0 do return false
	launch(t)
	return true
}

@(private = "file")
hovered_tile :: proc() -> int {
	if physics.hover < 0 || physics.hover >= len(physics.objects) do return -1
	t := physics.objects[physics.hover].kind - TILE_KIND
	return t if t >= 0 else -1
}

// The tile pops up and glows; the app starts a moment later (drawers_update) as the camera
// flies to the workspace it will open on.
@(private = "file")
launch :: proc(t: int) {
	d := &drawers
	if d.launch >= 0 do return
	d.launch, d.launch_at = t, scene.time + LAUNCH_DELAY
	d.tiles[t].pop = 1
	if o := tile_object(t); o >= 0 {
		body := physics.objects[o].body
		m := b3.Body_GetMass(body)
		b3.Body_ApplyLinearImpulseToCenter(body, {0, m * 1.7, 0}, true)
		b3.Body_SetAngularVelocity(body, {rng_range(&d.rng, -4, 4), rng_range(&d.rng, -2, 2), rng_range(&d.rng, -4, 4)})
	}
}

// What the tooltip says over a tile, or over a drawer front.
drawers_tooltip :: proc() -> (name, action: string, ok: bool) {
	d := &drawers
	if t := hovered_tile(); t >= 0 {
		return d.apps[d.tiles[t].app].name, "click to launch · drag to throw", true
	}
	if booth.hover >= 0 && booth.hover < len(booth.props) {
		p := &booth.props[booth.hover]
		if p.kind == .Drawer {
			g := &d.groups[p.index]
			if d.view == p.index do return p.name, "close", true
			if g.count > 0 do return p.name, fmt.tprintf("look inside  (%d apps)", g.count), true
			return p.name, "look inside", true
		}
	}
	return "", "", false
}

// ---------------------------------------------------------------------------- keyboard

// MOD+D: opens the drawer view on the last drawer used (Favourites at first), from
// anywhere, or closes it.
drawers_launcher_toggle :: proc() {
	if drawers_leave() do return
	open_view(drawers.last_view)
}

// A key while a drawer is open: WC keeps every key press (releases still go to the seat,
// which drops those it never saw pressed, so no modifier sticks in a client). MOD
// combinations stay compositor keybinds; MOD+D closes. False if no drawer is open.
drawers_key :: proc(sc: sdl.Scancode, key: sdl.Keycode, mod: sdl.Keymod, down: bool) -> bool {
	d := &drawers
	if d.view < 0 || !down do return false
	// MOD+D or Super+Space closes it; other MOD keys go to the compositor
	if mod & input_mod() != {} || mod & sdl.KMOD_GUI != {} {
		if sc != .D && !(sc == .SPACE && mod & sdl.KMOD_GUI != {}) do return false
		drawers_leave()
		return true
	}
	ctrl := mod & sdl.KMOD_CTRL != {}
	shift := mod & sdl.KMOD_SHIFT != {}
	#partial switch sc {
	case .ESCAPE:
		drawers_leave()
	case .LEFT:
		step_drawer(-1)
	case .RIGHT:
		step_drawer(1)
	case .UP:
		step_tile(-1)
	case .DOWN:
		step_tile(1)
	case .TAB:
		step_tile(-1 if shift else 1)
	case .RETURN, .KP_ENTER:
		if d.selected >= 0 do launch(d.selected)
	case .BACKSPACE:
		// drop the last character (and the rest of a multi-byte one)
		for len(d.query) > 0 {
			c := pop(&d.query)
			if c & 0xC0 != 0x80 do break
		}
		search()
	case:
		if ctrl {
			if sc == .U {
				clear(&d.query)
				search()
			}
		} else if key >= 0x20 && key < 0x7f && len(d.query) < 40 {
			c := u8(key)
			append(&d.query, c + 32 if c >= 'A' && c <= 'Z' else c)
			search()
		}
	}
	return true
}

// Text for the search from a scripted test (`type:`, while a drawer is open): \n is Enter,
// \t Tab, \e Escape. False if no drawer is open.
drawers_type :: proc(text: string) -> bool {
	if drawers.view < 0 do return false
	for c in transmute([]u8)text {
		switch c {
		case '\n': drawers_key(.RETURN, 0, {}, true)
		case '\t': drawers_key(.TAB, 0, {}, true)
		case 0x1b: drawers_key(.ESCAPE, 0, {}, true)
		case: drawers_key(.UNKNOWN, sdl.Keycode(c), {}, true)
		}
	}
	return true
}

// Scores every tile against the query; the best match anywhere is selected and its drawer
// opened. An empty query matches everything.
@(private = "file")
search :: proc() {
	d := &drawers
	q := string(d.query[:])
	best, best_score := -1, 0
	d.matches = 0
	for &t, i in d.tiles {
		t.score = 1 if q == "" else app_match(&d.apps[t.app], q)
		if t.score > 0 do d.matches += 1
		if t.score > best_score do best, best_score = i, t.score
	}
	if q == "" || d.view < 0 do return
	d.selected = best
	if best >= 0 && d.tiles[best].drawer != d.view do open_view(d.tiles[best].drawer, SLIDE_TIME)
}

// The first tile (by name) of drawer i that matches the search, or -1.
@(private = "file")
first_tile :: proc(i: int) -> int {
	g := &drawers.groups[i]
	for t in g.first ..< g.first + g.count do if drawers.tiles[t].score > 0 do return t
	return -1
}

@(private = "file")
step_drawer :: proc(dir: int) {
	d := &drawers
	at := 0
	for di, k in NAV_ORDER do if di == d.view do at = k
	for _ in 0 ..< DRAWER_COUNT {
		at = (at + dir + DRAWER_COUNT) % DRAWER_COUNT
		if d.groups[NAV_ORDER[at]].count > 0 {
			next := NAV_ORDER[at]
			best, best_score := -1, 0
			g := &d.groups[next]
			for t in g.first ..< g.first + g.count do if d.tiles[t].score > best_score do best, best_score = t, d.tiles[t].score
			open_view(next, SLIDE_TIME)
			d.selected = best
			return
		}
	}
}

// Up/Down: the previous/next tile (by name) in the open drawer, among those that match.
@(private = "file")
step_tile :: proc(dir: int) {
	d := &drawers
	g := &d.groups[d.view]
	if g.count == 0 do return
	k := d.selected - g.first if d.selected >= g.first && d.selected < g.first + g.count else (-1 if dir > 0 else 0)
	for _ in 0 ..< g.count {
		k = (k + dir + g.count) % g.count
		if d.tiles[g.first + k].score > 0 {
			d.selected = g.first + k
			return
		}
	}
}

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

@(private = "file")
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
@(private = "file")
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
@(private = "file")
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
