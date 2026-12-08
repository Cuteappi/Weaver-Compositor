// Lua scripting: desktop behaviour lives in a hot-reloaded, sandboxed Lua 5.4 script.
//
// Safety: a script runs inside the compositor, so it must never be able to take the
// desktop down.
//   * Sandbox: only base/table/string/math/utf8; no io, os, package, debug, load, dofile.
//   * Memory cap: a custom allocator refuses to grow past SCRIPT_MEMORY_LIMIT.
//   * CPU budget: a count hook aborts any callback that runs too many instructions
//     (`while true do end` raises an error instead of freezing the frame loop).
//   * Errors never propagate: they are logged and shown on screen, and on a failed reload
//     the previous, working script keeps running.
//
// The API only exposes integer ids (workspace numbers, hotspot ids), never pointers.
package wc

import "wc:core"

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"
import lua "vendor:lua/5.4"
import sdl "vendor:sdl3"

SCRIPT_MEMORY_LIMIT :: 32 << 20
SCRIPT_INSTRUCTION_BUDGET :: 5_000_000 // per callback (a few ms)
SCRIPT_HOOK_INTERVAL :: 10_000

Script_Bind :: struct {
	scancode: sdl.Scancode,
	shift:    bool,
	ref:      c.int, // registry reference to the Lua function
}

Script :: struct {
	L:            ^lua.State,
	path:         string,
	mtime:        i64,
	check_timer:  f32,
	memory:       int,
	instructions: int,
	binds:        [dynamic]Script_Bind,
	toast_msg:    string,
	toast_until:  f32,
	toast_error:  bool,
	over_budget:  bool, // set by the hook; the failing callback gets quarantined
}

script: Script

// ---------------------------------------------------------------------------- VM setup

@(private = "file")
script_alloc :: proc "c" (ud: rawptr, ptr: rawptr, osize, nsize: c.size_t) -> rawptr {
	s := cast(^Script)ud
	old := int(osize) if ptr != nil else 0
	if nsize == 0 {
		libc.free(ptr)
		s.memory -= old
		return nil
	}
	if s.memory - old + int(nsize) > SCRIPT_MEMORY_LIMIT do return nil // Lua raises "not enough memory"
	p := libc.realloc(ptr, nsize)
	if p != nil do s.memory += int(nsize) - old
	return p
}

@(private = "file")
script_hook :: proc "c" (L: ^lua.State, ar: ^lua.Debug) {
	script.instructions += SCRIPT_HOOK_INTERVAL
	if script.instructions > SCRIPT_INSTRUCTION_BUDGET {
		script.instructions = 0
		script.over_budget = true
		lua.L_error(L, "exceeded its CPU budget (infinite loop?)")
	}
}

@(private = "file")
open_lib :: proc(L: ^lua.State, name: cstring, f: lua.CFunction) {
	lua.L_requiref(L, name, f, 1)
	lua.pop(L, 1)
}

@(private = "file")
new_state :: proc() -> ^lua.State {
	L := lua.newstate(script_alloc, &script)
	if L == nil do return nil
	open_lib(L, "_G", lua.open_base)
	open_lib(L, "table", lua.open_table)
	open_lib(L, "string", lua.open_string)
	open_lib(L, "math", lua.open_math)
	open_lib(L, "utf8", lua.open_utf8)
	for name in ([]cstring{"dofile", "loadfile", "load", "require", "collectgarbage"}) {
		lua.pushnil(L)
		lua.setglobal(L, name)
	}
	lua.sethook(L, script_hook, lua.MASKCOUNT, SCRIPT_HOOK_INTERVAL)

	lua.newtable(L)
	for f in API {
		lua.pushcfunction(L, f.fn)
		lua.setfield(L, -2, f.name)
	}
	lua.setglobal(L, "wc")
	// print() goes to the compositor log.
	lua.pushcfunction(L, api_log)
	lua.setglobal(L, "print")
	return L
}

script_default_path :: proc() -> string {
	if p := os.get_env("WC_SCRIPT", context.temp_allocator); p != "" do return strings.clone(p)
	home := os.get_env("HOME", context.temp_allocator)
	user := fmt.tprintf("%s/.config/wc/desktop.lua", home)
	if os.exists(user) do return strings.clone(user)
	// Next to the binary: the source tree (build/wc -> themes/booth/desktop.lua, the theme's script), or an install
	// (/usr/bin/weaver -> /usr/share/weaver/desktop.lua). The binary's real path, since
	// argv[0] is just the name when it was found through PATH.
	for rel in ([]string{"../themes/booth/desktop.lua", "../share/weaver/desktop.lua"}) {
		path := data_file(rel)
		if os.exists(path) do return strings.clone(path)
	}
	return strings.clone("/usr/share/weaver/desktop.lua")
}

// A path relative to the directory the binary is in (temp-allocated): the source tree
// (build/wc -> ../assets/...) or an install (/usr/bin/weaver -> ../share/weaver/...).
// The binary's real path, since argv[0] is just the name when it was found through PATH.
data_file :: proc(rel: string) -> string {
	context.allocator = context.temp_allocator
	exe_dir := filepath.dir(os.args[0])
	buf: [4096]u8
	if n, err := linux.readlink("/proc/self/exe", buf[:]); err == .NONE && n > 0 {
		exe_dir = filepath.dir(string(buf[:n]))
	}
	path, _ := filepath.join({exe_dir, rel}, context.temp_allocator)
	return path
}

script_init :: proc() {
	script.path = script_default_path()
	script_reload()
}

script_shutdown :: proc() {
	if script.L != nil do lua.close(script.L)
	script.L = nil
}

@(private = "file")
file_mtime :: proc(path: string) -> i64 {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return -1
	return info.modification_time._nsec
}

// (Re)loads the script into a fresh VM. On failure the previous VM keeps running.
script_reload :: proc() {
	script.mtime = file_mtime(script.path)
	data, err := os.read_entire_file(script.path, context.temp_allocator)
	if err != nil {
		log.warnf("script: cannot read %s", script.path)
		return
	}
	L := new_state()
	if L == nil do return
	old_binds := script.binds
	script.binds = {}
	prev := script.L
	script.L = L // API calls during the chunk (wc.bind) register against the new VM

	script.instructions = 0
	name := strings.clone_to_cstring(fmt.tprintf("@%s", filepath.base(script.path)), context.temp_allocator)
	ok := lua.L_loadbuffer(L, raw_data(data), len(data), name) == .OK && lua.pcall(L, 0, 0, 0) == 0
	if !ok {
		msg := string(lua.tostring(L, -1))
		script_report_error(msg)
		lua.close(L)
		delete(script.binds)
		script.binds = old_binds
		script.L = prev
		return
	}
	if prev != nil do lua.close(prev)
	delete(old_binds)
	log.infof("script: loaded %s (%d KiB)", script.path, script.memory / 1024)
	script_toast(fmt.tprintf("Script loaded: %s", filepath.base(script.path)), false)
}

script_report_error :: proc(msg: string) {
	log.errorf("script: %s", msg)
	script_toast(msg, true)
}

script_toast :: proc(text: string, is_error: bool) {
	delete(script.toast_msg)
	script.toast_msg = strings.clone(text)
	script.toast_until = scene.time + (6 if is_error else 2.5)
	script.toast_error = is_error
}

// ---------------------------------------------------------------------------- calling into Lua

// Pushes the global function `name`; returns false (and pushes nothing) if it is absent.
@(private = "file")
push_callback :: proc(name: cstring) -> bool {
	L := script.L
	if L == nil do return false
	if lua.getglobal(L, name) != c.int(lua.Type.FUNCTION) {
		lua.pop(L, 1)
		return false
	}
	return true
}

// Calls the function on the stack with `nargs` arguments. Returns false on error.
// A callback that blows its CPU budget is quarantined (removed) until the next reload:
// otherwise an infinite loop in on_update would cost the full budget every frame.
@(private = "file")
protected_call :: proc(nargs, nresults: c.int, name: cstring = nil) -> bool {
	script.instructions = 0
	script.over_budget = false
	if lua.pcall(script.L, nargs, nresults, 0) != 0 {
		msg := string(lua.tostring(script.L, -1))
		if script.over_budget && name != nil {
			lua.pushnil(script.L)
			lua.setglobal(script.L, name)
			script_report_error(fmt.tprintf("%s %s; disabled until the script is reloaded", name, msg))
		} else {
			script_report_error(msg)
		}
		lua.pop(script.L, 1)
		return false
	}
	return true
}

script_update :: proc(dt: f32) {
	script.check_timer -= dt
	if script.check_timer <= 0 {
		script.check_timer = 0.5
		if m := file_mtime(script.path); m != script.mtime && m > 0 do script_reload()
	}
	if push_callback("on_update") {
		lua.pushnumber(script.L, lua.Number(dt))
		protected_call(1, 0, "on_update")
	}
}

// Returns true if the script handled the click (skip the default behaviour).
script_on_click :: proc(hotspot: int) -> bool {
	if !push_callback("on_click") do return false
	lua.pushinteger(script.L, lua.Integer(hotspot + 1))
	if !protected_call(1, 1, "on_click") do return false
	handled := bool(lua.toboolean(script.L, -1))
	lua.pop(script.L, 1)
	return handled
}

// A booth prop was clicked (e.g. "RADIO / TUNING"). Returns true if the script handled it.
script_on_prop :: proc(name: string) -> bool {
	if !push_callback("on_prop") do return false
	lua.pushstring(script.L, strings.clone_to_cstring(name, context.temp_allocator))
	if !protected_call(1, 1, "on_prop") do return false
	handled := bool(lua.toboolean(script.L, -1))
	lua.pop(script.L, 1)
	return handled
}

// Lets the script choose a workspace (1-based, 0 = no preference) for a new window and
// whether it floats: `return 2`, `return 2, true`, `return nil, true`.
script_on_window_open :: proc(app_id, title: string) -> (workspace: int, float: bool) {
	if !push_callback("on_window_open") do return 0, false
	lua.pushstring(script.L, strings.clone_to_cstring(app_id, context.temp_allocator))
	lua.pushstring(script.L, strings.clone_to_cstring(title, context.temp_allocator))
	if !protected_call(2, 2, "on_window_open") do return 0, false
	workspace = int(lua.tointeger(script.L, -2))
	float = bool(lua.toboolean(script.L, -1))
	lua.pop(script.L, 2)
	return
}

script_on_workspace :: proc(n: int) {
	if !push_callback("on_workspace") do return
	lua.pushinteger(script.L, lua.Integer(n))
	protected_call(1, 0, "on_workspace")
}

// Runs a script keybind. Returns true if one matched.
script_keybind :: proc(sc: sdl.Scancode, shift: bool) -> bool {
	for b in script.binds {
		if b.scancode != sc || b.shift != shift do continue
		lua.rawgeti(script.L, lua.REGISTRYINDEX, lua.Integer(b.ref))
		protected_call(0, 0)
		return true
	}
	return false
}

// ---------------------------------------------------------------------------- API

API_Entry :: struct {
	name: cstring,
	fn:   lua.CFunction,
}

@(private = "file")
API := [?]API_Entry {
	{"log", api_log},
	{"time", api_time},
	{"clock", api_clock},
	{"workspace", api_workspace},
	{"workspaces", api_workspaces},
	{"go", api_go},
	{"spawn", api_spawn},
	{"hotspot_of", api_hotspot_of},
	{"clock_hotspot", api_clock_hotspot},
	{"pulse", api_pulse},
	{"veins", api_veins},
	{"effect", api_effect},
	{"dot", api_dot},
	{"lightning", api_lightning},
	{"bind", api_bind},
	{"notify", api_notify},
	{"window_title", api_window_title},
	{"clock_format", api_clock_format},
	{"prop", api_prop},
	{"layout", api_layout},
}

// wc.layout() -> "dwindle" | "master" | "floating" (the current workspace's layout)
// wc.layout("floating" [, n]) sets it, for workspace n (1-based) or the current one.
@(private = "file")
api_layout :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	n := int(lua.L_optinteger(L, 2, lua.Integer(scene.current + 1)))
	if n < 1 || n > len(scene.workspaces) {
		lua.pushnil(L)
		return 1
	}
	ws := &scene.workspaces[n - 1]
	if lua.gettop(L) >= 1 && !lua.isnil(L, 1) {
		name := arg_string(L, 1)
		found := false
		for kind in Layout_Kind {
			if core.LAYOUT_NAMES[kind] == name {
				workspace_set_layout(ws, kind)
				found = true
			}
		}
		if !found do lua.L_error(L, "layout must be \"dwindle\", \"master\" or \"floating\"")
	}
	lua.pushstring(L, strings.clone_to_cstring(core.LAYOUT_NAMES[ws.screen.layout], context.temp_allocator))
	return 1
}

@(private = "file")
arg_string :: proc "contextless" (L: ^lua.State, i: c.int) -> string {
	n: c.size_t
	s := lua.L_checkstring(L, i, &n)
	return string((cast([^]u8)s)[:n])
}

// Valid hotspot id (1-based in Lua) or a Lua error.
@(private = "file")
arg_hotspot :: proc "contextless" (L: ^lua.State, i: c.int) -> ^Hotspot {
	id := int(lua.L_checkinteger(L, i)) - 1
	if id < 0 || id >= len(scene.hotspots) {
		lua.L_error(L, "invalid hotspot id %d", id + 1)
		return nil
	}
	return &scene.hotspots[id]
}

@(private = "file")
api_log :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	parts := make([dynamic]string, context.temp_allocator)
	for i in 1 ..= lua.gettop(L) {
		n: c.size_t
		s := lua.L_tostring(L, i, &n)
		append(&parts, strings.clone(string((cast([^]u8)s)[:n]), context.temp_allocator))
		lua.pop(L, 1)
	}
	log.infof("[lua] %s", strings.join(parts[:], " ", context.temp_allocator))
	return 0
}

@(private = "file")
api_time :: proc "c" (L: ^lua.State) -> c.int {
	lua.pushnumber(L, lua.Number(scene.time))
	return 1
}

@(private = "file")
api_clock :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	lua.pushstring(L, strings.clone_to_cstring(local_time_string("%H:%M:%S"), context.temp_allocator))
	return 1
}

@(private = "file")
api_workspace :: proc "c" (L: ^lua.State) -> c.int {
	lua.pushinteger(L, lua.Integer(scene.current + 1))
	return 1
}

@(private = "file")
api_workspaces :: proc "c" (L: ^lua.State) -> c.int {
	lua.pushinteger(L, lua.Integer(len(scene.workspaces)))
	return 1
}

@(private = "file")
api_go :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	n := int(lua.L_checkinteger(L, 1))
	for n > len(scene.workspaces) && workspace_create() >= 0 {}
	if n >= 0 && n <= len(scene.workspaces) do scene_go_to(n - 1)
	return 0
}

@(private = "file")
api_spawn :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	spawn(arg_string(L, 1))
	return 0
}

@(private = "file")
api_hotspot_of :: proc "c" (L: ^lua.State) -> c.int {
	n := int(lua.L_checkinteger(L, 1))
	if n < 1 || n > len(scene.workspaces) {
		lua.pushnil(L)
	} else {
		lua.pushinteger(L, lua.Integer(scene.workspaces[n - 1].hotspot + 1))
	}
	return 1
}

@(private = "file")
api_clock_hotspot :: proc "c" (L: ^lua.State) -> c.int {
	lua.pushinteger(L, lua.Integer(scene.clock_hotspot + 1))
	return 1
}

@(private = "file")
api_pulse :: proc "c" (L: ^lua.State) -> c.int {
	if hotspot := arg_hotspot(L, 1); hotspot != nil do hotspot.pulse = f32(lua.L_optnumber(L, 2, 1))
	return 0
}

@(private = "file")
api_veins :: proc "c" (L: ^lua.State) -> c.int {
	if hotspot := arg_hotspot(L, 1); hotspot != nil do hotspot.veins = f32(lua.L_checknumber(L, 2))
	return 0
}

// wc.dot(n [, size]): workspace n's CRT pixel size (1..8); returns the size.
@(private = "file")
api_dot :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	n := int(lua.L_checkinteger(L, 1))
	if n < 1 || n > len(scene.workspaces) do return 0
	s := &scene.workspaces[n - 1].screen
	if lua.gettop(L) >= 2 {
		d := clamp(int(lua.L_checkinteger(L, 2)), 1, MAX_DOT)
		if d != s.dot && s.effect == .CRT do screen_degauss(s)
		s.dot = d
	}
	lua.pushinteger(L, lua.Integer(s.dot))
	return 1
}

@(private = "file")
api_effect :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	n := int(lua.L_checkinteger(L, 1))
	name := arg_string(L, 2)
	if n < 1 || n > len(scene.workspaces) do return 0
	effect: Effect
	switch name {
	case "screen":   effect = .Screen
	case "crt":      effect = .CRT
	case:
		lua.L_error(L, "unknown effect (use \"screen\" or \"crt\")")
		return 0
	}
	screen_set_effect(&scene.workspaces[n - 1].screen, effect)
	return 0
}

@(private = "file")
api_lightning :: proc "c" (L: ^lua.State) -> c.int {
	scene.next_lightning = scene.time
	return 0
}

// wc.bind("MOD+G", fn) / wc.bind("MOD+SHIFT+G", fn)
@(private = "file")
api_bind :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	spec := arg_string(L, 1)
	lua.L_checktype(L, 2, c.int(lua.Type.FUNCTION))
	parts := strings.split(spec, "+", context.temp_allocator)
	shift := false
	key := ""
	for p in parts {
		switch strings.to_upper(p, context.temp_allocator) {
		case "MOD":   // implicit: every script bind uses the compositor modifier
		case "SHIFT": shift = true
		case:         key = p
		}
	}
	sc := sdl.GetScancodeFromName(strings.clone_to_cstring(key, context.temp_allocator))
	if sc == .UNKNOWN {
		lua.L_error(L, "unknown key %s", strings.clone_to_cstring(key, context.temp_allocator))
		return 0
	}
	lua.pushvalue(L, 2)
	ref := lua.L_ref(L, lua.REGISTRYINDEX)
	append(&script.binds, Script_Bind{sc, shift, ref})
	return 0
}

@(private = "file")
api_notify :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	script_toast(arg_string(L, 1), false)
	return 0
}

@(private = "file")
api_window_title :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	n := int(lua.L_checkinteger(L, 1))
	if n < 1 || n > len(scene.workspaces) {
		lua.pushnil(L)
		return 1
	}
	lua.pushstring(L, strings.clone_to_cstring(window_title(ws_focused_window(&scene.workspaces[n - 1])), context.temp_allocator))
	return 1
}

// wc.prop("RADIO / TUNING") operates a booth prop as if it were clicked (a name prefix is
// enough: wc.prop("LIGHTS")). Returns false if there is no such prop.
@(private = "file")
api_prop :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	name := arg_string(L, 1)
	i := booth_prop_by_name(name)
	if i >= 0 do booth_activate(i)
	lua.pushboolean(L, b32(i >= 0))
	return 1
}

// wc.clock_format("%I:%M %p") changes the radio clock's strftime format.
@(private = "file")
api_clock_format :: proc "c" (L: ^lua.State) -> c.int {
	context = g_context
	fmt_ := arg_string(L, 1)
	if len(fmt_) == 0 || len(fmt_) > 32 {
		lua.L_error(L, "clock format must be 1-32 characters")
		return 0
	}
	delete(scene.clock_format)
	scene.clock_format = strings.clone(fmt_)
	return 0
}

_ :: runtime
