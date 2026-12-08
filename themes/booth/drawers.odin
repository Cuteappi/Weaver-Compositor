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

import "core:fmt"
import "core:log"
import "wc:core"
import "core:hash"
import "core:math"
import "core:math/linalg"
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

@(private)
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
@(private)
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
@(private)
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
@(private)
drawer_frame :: proc(i: int, k: f32) -> Mat4 {
	return booth.drawers[i] * linalg.matrix4_translate_f32({0, 0, ease_in_out_cubic(k) * DRAWER_TRAVEL})
}

@(private)
xf :: proc(m: Mat4, p: Vec3) -> Vec3 { return (m * Vec4{p.x, p.y, p.z, 1}).xyz }

// Above the open tray, looking down at 75 degrees: steep enough to see over the drawer
// front to the tiles right behind it, close enough that the tray fills most of the output
// (its width, or its depth plus the front's top edge on a tall output).
@(private)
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

