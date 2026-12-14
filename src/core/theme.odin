// The line between WC and a theme. WC (src/) runs the compositor, the scene and the
// renderer; a theme (themes/<name>/) is the world they live in: the booth's models, its
// props, the TVs' shape, the radio, the gun. Neither imports the other's code: WC hands
// the theme a Host_API (the scene, fonts, and the services it may call), and the theme
// hands back a Theme_API (its entry points). Each side keeps procedure variables with the
// same names as the other side's procedures (themes/booth/host.odin, src/theme_link.odin),
// so calls read as ordinary calls. And because a theme is reached only through these two
// tables, it can be built as a shared library and swapped while WC runs (hot reload).
package core

import "core:sys/posix"
import sdl "vendor:sdl3"

_ :: posix
_ :: sdl

// What WC gives a theme.
Host_API :: struct {
	scene: ^Scene, // WC's scene: the theme places the screens and reads the camera, time, workspaces
	fonts: ^Fonts,
	add_hotspot:          proc(h: Hotspot) -> int,
	app_command:          proc(a: ^App) -> string,
	app_match:            proc(a: ^App, query: string) -> int,
	apps_dirs_stamp:      proc() -> i64,
	apps_free:            proc(apps: ^[dynamic]App),
	apps_icons:           proc(apps: []^App) -> [][]u32,
	apps_icons_free:      proc(),
	apps_load:            proc() -> [dynamic]App,
	beam_mesh:            proc(bottom, top: f32, segments: int) -> Mesh,
	billboard:            proc(pos: Vec3, size: Vec2) -> Mat4,
	box_mesh:             proc() -> Mesh,
	bt_command:           proc(kind: Bt_Command_Kind, mac := ""),
	bt_snapshot:          proc() -> Bt_Snapshot,
	builder_mesh:         proc(b: ^Builder) -> Mesh,
	camera_ray:           proc(x, y: f32) -> Ray,
	camera_settled:       proc() -> bool,
	camera_view_proj:     proc() -> (view, proj: Mat4),
	child_track:          proc(pid: posix.pid_t),
	data_file:            proc(rel: string) -> string,
	desk_size:            proc(s: ^Screen) -> Vec2,
	icon_path:            proc(name: string) -> string,
	input_mod:            proc() -> sdl.Keymod,
	input_scripted:       proc() -> bool,
	local_time_string:    proc(format: cstring) -> string,
	mesh_free_now:        proc(m: ^Mesh),
	mouse_capture:        proc(on: bool),
	osd_show:             proc(text: string),
	scene_go_to:          proc(i: int, duration: f32 = -1),
	scene_look_at:        proc(eye, target: Vec3, duration: f32 = -1),
	scene_looking_at:     proc() -> bool,
	screen_cycle_dot:     proc(s: ^Screen),
	screen_cycle_effect:  proc(s: ^Screen),
	screen_step_dot:      proc(s: ^Screen, step: int, wrap := false),
	screen_surface_draw:  proc(ws: ^Workspace, wi: int) -> Draw,
	screen_surface_model: proc(s: ^Screen) -> Mat4,
	screen_text_area:     proc(s: ^Screen) -> [4]f32,
	screen_uv:            proc(s: ^Screen, ray: Ray) -> (uv: Vec2, ok: bool),
	script_on_prop:       proc(name: string) -> bool,
	script_toast:         proc(text: string, is_error: bool),
	spawn:                proc(cmd: string, name := ""),
	spawn_display:        proc() -> string, // the WAYLAND_DISPLAY apps launch on when nested, else ""
	target_quad:          proc(size: Vec2, x, y, w, h: f32) -> Mat4,
	text_canvas:          proc(font: ^Font, text: string, w, h: i32, max_px: f32) -> []u32,
	texture_create:       proc(w, h: u32, opaque: bool) -> Texture_Handle,
	texture_get:          proc(h: Texture_Handle) -> rawptr,
	texture_release:      proc(h: Texture_Handle),
	texture_upload:       proc(h: Texture_Handle, pixels: rawptr, stride: int, w, ht: u32),
	time_ns:              proc() -> u64,
	toast_state:          proc() -> (msg: string, until: f32, is_error: bool),
	ui_text_texture:      proc(id: string, font: ^Font, text: string, px: f32) -> ^Text_Texture,
	window_app_id:        proc(w: Window) -> string,
	window_title:         proc(w: Window) -> string,
	workspace_create:     proc() -> int,
	workspace_set_layout: proc(ws: ^Workspace, layout: Layout_Kind),
	ws_focused_window:    proc(ws: ^Workspace) -> Window,
	ws_window_count:      proc(ws: ^Workspace) -> int,
}

// What a theme gives WC.
Theme_API :: struct {
	booth:   ^Theme_Shared,   // state WC reads (hover, recoil)
	physics: ^Physics_Shared,
	booth_activate:          proc(i: int),
	booth_build_draws:       proc(draws, refl: ^[dynamic]Draw),
	booth_click:             proc(i: int),
	booth_init:              proc(),
	booth_paint_screen:      proc(ws: ^Workspace, i: int, out: ^[dynamic]Draw),
	booth_pick:              proc(ray: Ray) -> (index: int, t: f32),
	booth_pick_on_screen:    proc(ray: Ray, screen: int) -> int,
	booth_prop_by_name:      proc(name: string) -> int,
	booth_shutdown:          proc(),
	booth_spawn:             proc() -> bool,
	booth_tooltip:           proc() -> (name, action: string, ok: bool),
	booth_turn:              proc(i: int, step: int) -> bool,
	booth_uniforms:          proc(u: ^Frame_Uniforms),
	booth_update:            proc(dt: f32),
	booth_workspace_create:  proc(i: int) -> Workspace,
	bt_leave:                proc(),
	bt_view_active:          proc() -> bool,
	drawers_click_tile:      proc() -> bool,
	drawers_grab_release:    proc() -> bool,
	drawers_key:             proc(sc: sdl.Scancode, key: sdl.Keycode, mod: sdl.Keymod, down: bool) -> bool,
	drawers_launcher_toggle: proc(),
	drawers_right_click:     proc() -> bool,
	drawers_type:            proc(text: string) -> bool,
	gun_animating:           proc() -> bool,
	gun_clear_holes:         proc(ws: int),
	gun_fire_ray:            proc(ray: Ray),
	gun_held:                proc() -> bool,
	gun_look_motion:         proc(dx, dy: f32),
	gun_mouse_button:        proc(button: u8, down: bool) -> bool,
	gun_pick_up:             proc(),
	gun_put_down:            proc(),
	physics_active:          proc() -> bool,
	physics_explode:         proc(center: Vec3, radius: f32, strength: f32),
	physics_grab_begin:      proc(i: int, ray: Ray, t: f32, mouse: [2]f32),
	physics_grab_end:        proc(ray: Maybe(Ray) = nil) -> bool,
	physics_grab_update:     proc(ray: Ray, mouse: [2]f32),
	physics_grabbing:        proc() -> bool,
	physics_pick:            proc(ray: Ray, max_t: f32 = 100) -> (index: int, t: f32),
	physics_update:          proc(dt: f32),
	sound_degauss:           proc(),
	tv_dock_frame:           proc(w, h: f32) -> (left, right, top, bottom: f32),
	tv_lip:                  proc(h: f32) -> f32,
	tv_top_bezel:            proc(h: f32) -> f32,
}
