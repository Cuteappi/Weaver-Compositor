// Scene editor: select the booth's monitors, drag them around, save the layout.
//
//   MOD+Shift+E     toggle edit mode (the pointer goes to the editor, not to windows)
//   left drag       move the selected monitor in the camera plane
//   shift + drag    move it towards / away from the camera
//   right drag      orbit the camera, wheel zooms
//   MOD+S           save the layout to ~/.config/wc/layout-booth.json, loaded on start
package wc

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math/linalg"
import "core:os"

Editor :: struct {
	active:     bool,
	selected:   int, // hotspot index, -1 = none
	dragging:   bool,
	depth_drag: bool,
	drag_plane: Vec3, // point on the drag plane
	drag_grab:  Vec3, // offset from the hotspot to where the ray hit
	last_mouse: Vec2,
}

editor: Editor

// What gets saved: per-workspace and clock offsets from their procedural default spots.
Layout :: struct {
	workspaces: [][3]f32,
	clock:      [3]f32,
}

layout_path :: proc() -> string {
	return fmt.tprintf("%s/.config/wc/layout-booth.json", os.get_env("HOME", context.temp_allocator))
}

editor_toggle :: proc() {
	editor.active = !editor.active
	editor.selected = -1
	editor.dragging = false
	if editor.active {
		seat_pointer_motion({}, {}) // clients lose the pointer while editing
		script_toast("Edit mode", false)
	} else {
		script_toast("Edit mode off", false)
	}
}

// What can be edited: the workspaces' monitors (the radio clock is part of the booth).
@(private = "file")
editable :: proc(hotspot: int) -> bool {
	for ws in scene.workspaces do if ws.hotspot == hotspot do return true
	return false
}

@(private = "file")
hotspot_name :: proc(hotspot: int) -> string {
	if hotspot == scene.clock_hotspot do return "CLOCK"
	for ws in scene.workspaces do if ws.hotspot == hotspot do return ws.name
	return "?"
}

// Moves an editable object (and the workspace's screen with it) by `delta`.
move_hotspot_group :: proc(hotspot: int, delta: Vec3) {
	scene.hotspots[hotspot].home += delta
	for &ws, i in scene.workspaces {
		if ws.hotspot != hotspot do continue
		ws.screen.pos += delta
		ws.offset += delta
		if i == scene.current && !scene.camera.flying do scene.camera.eye += delta
	}
	if hotspot == scene.clock_hotspot do scene.clock_offset += delta
}

editor_mouse_down :: proc(button: u8, shift: bool) -> bool {
	if !editor.active do return false
	if button == 3 {
		input.orbit_drag = true
		return true
	}
	if button != 1 do return true
	ray := camera_ray(input.mouse.x, input.mouse.y)
	hit := scene_pick_hotspot(ray, max(f32))
	if hit < 0 || !editable(hit) {
		editor.selected = -1
		return true
	}
	editor.selected = hit
	editor.dragging = true
	editor.depth_drag = shift
	editor.last_mouse = input.mouse
	hotspot := &scene.hotspots[hit]
	fwd := linalg.normalize(scene.camera.target - scene.camera.eye)
	if t, ok := ray_plane(ray, hotspot.home, fwd); ok {
		editor.drag_grab = ray.origin + ray.dir * t - hotspot.home
	}
	return true
}

editor_mouse_up :: proc(button: u8) -> bool {
	if !editor.active do return false
	if button == 3 do input.orbit_drag = false
	if button == 1 do editor.dragging = false
	return true
}

editor_mouse_motion :: proc() {
	if !editor.dragging || editor.selected < 0 do return
	hotspot := &scene.hotspots[editor.selected]
	cam := &scene.camera
	fwd := linalg.normalize(cam.target - cam.eye)
	if editor.depth_drag {
		// Vertical mouse motion pushes the monitor away from / towards the camera.
		dy := input.mouse.y - editor.last_mouse.y
		dist := linalg.length(hotspot.home - cam.eye)
		move_hotspot_group(editor.selected, fwd * (-dy * dist * 0.004))
	} else {
		ray := camera_ray(input.mouse.x, input.mouse.y)
		if t, ok := ray_plane(ray, hotspot.home, fwd); ok {
			target := ray.origin + ray.dir * t - editor.drag_grab
			move_hotspot_group(editor.selected, target - hotspot.home)
		}
	}
	editor.last_mouse = input.mouse
}

editor_update :: proc() {
	if !editor.active do return
	ray := camera_ray(input.mouse.x, input.mouse.y)
	hover := scene_pick_hotspot(ray, max(f32))
	scene.hover_hotspot = hover if hover >= 0 && editable(hover) else -1
	if editor.selected >= 0 do scene.hotspots[editor.selected].hover = 1

}

editor_selection_name :: proc() -> string {
	return hotspot_name(editor.selected) if editor.selected >= 0 else ""
}

layout_save :: proc() {
	layout := Layout{clock = scene.clock_offset}
	offsets := make([][3]f32, len(scene.workspaces), context.temp_allocator)
	for ws, i in scene.workspaces do offsets[i] = ws.offset
	layout.workspaces = offsets
	data, err := json.marshal(layout, {pretty = true}, context.temp_allocator)
	if err != nil do return
	dir := fmt.tprintf("%s/.config/wc", os.get_env("HOME", context.temp_allocator))
	os.make_directory_all(dir)
	if werr := os.write_entire_file(layout_path(), data); werr != nil {
		script_report_error(fmt.tprintf("could not save layout: %v", werr))
		return
	}
	log.infof("layout saved to %s", layout_path())
	script_toast(fmt.tprintf("Layout saved to %s", layout_path()), false)
}

// Loaded once at startup; offsets for workspaces that do not exist yet are applied when
// they are created.
layout_load :: proc() {
	data, err := os.read_entire_file(layout_path(), context.temp_allocator)
	if err != nil do return
	layout: Layout
	if json.unmarshal(data, &layout) != nil {
		log.warnf("ignoring malformed %s", layout_path())
		return
	}
	scene.saved_offsets = make([][3]f32, len(layout.workspaces))
	copy(scene.saved_offsets, layout.workspaces)
	if layout.clock != {} && scene.clock_hotspot >= 0 do move_hotspot_group(scene.clock_hotspot, layout.clock)
	for &ws, i in scene.workspaces {
		if i < len(layout.workspaces) do move_hotspot_group(ws.hotspot, layout.workspaces[i])
	}
	log.infof("layout loaded from %s", layout_path())
}
