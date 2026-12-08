// Builds WC (Weaver Compositor). The build is an Odin program too, so the project needs
// nothing but the Odin compiler, Slang's compiler and a C compiler (for Box3D):
//
//   odin run build_wc.odin -file                debug build -> build/wc (bounds checks, debug info)
//   odin run build_wc.odin -file -- release     optimized build
//   odin run build_wc.odin -file -- asan        debug build with AddressSanitizer
//   odin run build_wc.odin -file -- test        unit tests
//   odin run build_wc.odin -file -- theme       only the theme library: a running WC reloads it
//
// (Not "build.odin": `odin run` names its temporary executable after the file, and ./build
// is the output directory.)
//
// Steps, each skipped when its output is newer than its inputs:
//   1. the Wayland protocol scanner (tools/scanner)
//   2. protocol XML -> Odin bindings (packages/wl/gen_*.odin)
//   3. Slang shaders -> SPIR-V (build/shaders/*.spv, embedded into the binary with #load)
//   4. Box3D, the physics engine Odin ships as C sources -> build/libbox3d.a
//   5. the compositor itself
package build

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

WL_PROTOCOLS :: "/usr/share/wayland-protocols"

// <protocol XML> -> packages/wl/gen_<name>.odin
PROTOCOLS := [?][2]string {
	{"/usr/share/wayland/wayland.xml", "wayland"},
	{WL_PROTOCOLS + "/stable/xdg-shell/xdg-shell.xml", "xdg_shell"},
	{WL_PROTOCOLS + "/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", "xdg_decoration"},
	{WL_PROTOCOLS + "/unstable/primary-selection/primary-selection-unstable-v1.xml", "primary_selection"},
	{"protocols/wlr-layer-shell-unstable-v1.xml", "layer_shell"},
	{WL_PROTOCOLS + "/stable/viewporter/viewporter.xml", "viewporter"},
	{WL_PROTOCOLS + "/staging/fractional-scale/fractional-scale-v1.xml", "fractional_scale"},
	{WL_PROTOCOLS + "/stable/tablet/tablet-v2.xml", "tablet"},
	{WL_PROTOCOLS + "/staging/cursor-shape/cursor-shape-v1.xml", "cursor_shape"},
	{WL_PROTOCOLS + "/staging/xdg-activation/xdg-activation-v1.xml", "xdg_activation"},
	{WL_PROTOCOLS + "/stable/linux-dmabuf/linux-dmabuf-v1.xml", "linux_dmabuf"},
	{WL_PROTOCOLS + "/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml", "drm_syncobj"},
	{"protocols/wlr-screencopy-unstable-v1.xml", "screencopy"},
	{WL_PROTOCOLS + "/unstable/xdg-output/xdg-output-unstable-v1.xml", "xdg_output"},
	{WL_PROTOCOLS + "/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml", "foreign_toplevel_list"},
	{WL_PROTOCOLS + "/staging/ext-image-capture-source/ext-image-capture-source-v1.xml", "image_capture_source"},
	{WL_PROTOCOLS + "/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml", "image_copy_capture"},
}

// One SPIR-V file per entry point: shaders/<module>.slang, entry, stage, build/shaders/<out>.spv
Shader :: struct {
	module, entry, stage, out: string,
}

SHADERS := [?]Shader {
	{"mesh", "vs_main", "vertex", "mesh.vert"},
	{"mesh", "fs_main", "fragment", "mesh.frag"},
	{"fullscreen", "vs_main", "vertex", "fullscreen.vert"},
	{"bloom", "fs_main", "fragment", "bloom.frag"},
	{"post", "fs_main", "fragment", "post.frag"},
	{"yuv", "fs_main", "fragment", "yuv.frag"},
	{"resolve", "fs_main", "fragment", "resolve.frag"},
	{"fxaa", "fs_main", "fragment", "fxaa.frag"},
}

main :: proc() {
	context.allocator = context.temp_allocator // a short-lived program: never free anything
	mode := os.args[1] if len(os.args) > 1 else "debug"
	switch mode {
	case "debug", "release", "asan", "test", "theme":
	case:
		fail("unknown mode %q (debug, release, asan, test or theme)", mode)
	}

	// Everything below is relative to the project root: the directory of this file.
	if err := os.set_working_directory(filepath.dir(#file)); err != nil do fail("cd to the project root: %v", err)
	os.make_directory_all("build/shaders")

	// 1. Protocol scanner (rebuilt only when its source changes).
	if !up_to_date("build/scanner", "tools/scanner/main.odin") {
		step("scanner")
		run("odin", "build", "tools/scanner", "-out:build/scanner", "-o:speed")
	}

	// 2. Protocol bindings.
	for p in PROTOCOLS {
		out := fmt.tprintf("packages/wl/gen_%s.odin", p[1])
		if !up_to_date(out, p[0], "build/scanner") {
			step("protocol %s", p[1])
			run("build/scanner", p[0], out)
		}
	}

	// 3. Shaders. They import each other, so any changed .slang rebuilds them all.
	slangc := find_slangc()
	// (and the theme's materials: mesh.slang imports themes/booth/shaders/booth.slang)
	slang_files := concat(list_files("shaders", ".slang"), list_files("themes/booth/shaders", ".slang"))
	for s in SHADERS {
		dst := fmt.tprintf("build/shaders/%s.spv", s.out)
		if !up_to_date(dst, ..slang_files) {
			step("shader %s (%s.slang:%s)", s.out, s.module, s.entry)
			run(slangc, fmt.tprintf("shaders/%s.slang", s.module), "-I", "shaders", "-I", "themes/booth/shaders", "-target", "spirv", "-profile", "spirv_1_5",
				"-entry", s.entry, "-stage", s.stage, "-matrix-layout-column-major", "-O2", "-o", dst)
		}
	}

	// 4. Box3D: Odin ships its C sources with vendor:box3d; compile them into
	//    build/libbox3d.a once, every file in parallel (packages/bindings/box3d/ holds the bindings).
	if !os.exists("build/libbox3d.a") {
		step("box3d")
		b3 := strings.trim_space(capture("odin", "root"))
		b3 = join(b3, "vendor", "box3d", "src")
		os.make_directory_all("build/box3d")
		objects: [dynamic]string
		procs: [dynamic]os.Process
		for c in list_files(join(b3, "src"), ".c") {
			obj := fmt.tprintf("build/box3d/%s.o", strings.trim_suffix(filepath.base(c), ".c"))
			append(&objects, obj)
			append(&procs, start("cc", "-c", "-O2", "-std=c17", "-fPIC", fmt.tprintf("-I%s/include", b3), c, "-o", obj))
		}
		ok := true
		for p in procs do ok &= wait(p)
		if !ok do fail("box3d did not compile")
		run(..concat({"ar", "rcs", "build/libbox3d.a"}, objects[:]))
		os.remove_all("build/box3d")
	}

	// 5. The compositor and its theme. Odin has no build cache: every `odin build` compiles
	// the whole program, bindings and all, so a compile whose inputs have not changed since its
	// output was built (with the same arguments) is skipped. Release builds compile each
	// package as its own LLVM module, in parallel (-use-separate-modules): about 2 s instead
	// of 15 for WC, for a little less inlining across packages.
	common := []string{"-collection:wc=src", "-collection:packages=packages", "-collection:themes=themes", "-vet-unused", "-vet-shadowing", "-strict-style"}
	optimize := []string{"-o:speed", "-use-separate-modules"} if mode == "release" else []string{"-debug"}
	if mode == "asan" do optimize = []string{"-debug", "-sanitize:address"}
	packages := list_files_recursive("packages", ".odin")
	// The theme: a shared library WC loads at startup and reloads when it changes
	// (src/theme_link.odin), so `-- theme` rebuilds only it, under a running WC.
	if mode != "test" {
		os.make_directory_all("build/themes")
		theme_inputs := concat(concat(list_files_recursive("themes/booth", ".odin"), list_files_recursive("src/core", ".odin")), packages)
		theme_inputs = concat(theme_inputs, {"build/libbox3d.a"})
		compile("build/themes/booth.so", theme_inputs, concat(concat({"odin", "build", "themes/booth", "-build-mode:shared", "-out:build/themes/booth.so"}, optimize), common))
	}
	if mode == "theme" {
		step("ok -> build/themes/booth.so")
		return
	}
	switch mode {
	case "debug", "asan", "release":
		wc_inputs := concat(concat(list_files_recursive("src", ".odin"), packages), list_files("build/shaders", ".spv"))
		compile("build/wc", wc_inputs, concat(concat({"odin", "build", "src", "-out:build/wc"}, optimize), common))
	case "test":
		cols := []string{"-collection:wc=src", "-collection:packages=packages", "-collection:themes=themes", "-debug"}
		os.set_env("WC_THEME", "build/themes/booth.so") // (the test binary is not next to it)
		run(..concat({"odin", "test", "src"}, cols))
		run(..concat({"odin", "test", "themes/booth"}, cols)) // the theme's own tests (audio)
	}
	if mode != "test" do step("ok -> build/wc")
}

// ---------------------------------------------------------------------------- helpers

step :: proc(format: string, args: ..any) {
	fmt.printfln("[build] %s", fmt.tprintf(format, ..args))
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprintfln("[build] %s", fmt.tprintf(format, ..args))
	os.exit(1)
}

join :: proc(parts: ..string) -> string {
	s, _ := filepath.join(parts)
	return s
}

concat :: proc(a, b: []string) -> []string {
	out := make([dynamic]string, 0, len(a) + len(b))
	append(&out, ..a)
	append(&out, ..b)
	return out[:]
}

// Whether `output` exists and is newer than every input.
up_to_date :: proc(output: string, inputs: ..string) -> bool {
	out, err := os.modification_time_by_path(output)
	if err != nil do return false
	for input in inputs {
		t, ierr := os.modification_time_by_path(input)
		if ierr != nil do fail("missing input %s", input)
		if time.diff(out, t) > 0 do return false
	}
	return true
}

// Runs a compile (`args`) unless `output` is newer than every input and was built with the
// same arguments (kept in output + ".args", so debug and release do not pass for each other).
compile :: proc(output: string, inputs: []string, args: []string) {
	stamp := fmt.tprintf("%s.args", output)
	joined := strings.join(args, " ")
	if prev, err := os.read_entire_file_from_path(stamp, context.temp_allocator); err == nil && string(prev) == joined && up_to_date(output, ..inputs) {
		return
	}
	step("odin %s", output)
	run(..args)
	_ = os.write_entire_file(stamp, transmute([]u8)joined)
}

// The files under `dir` (recursively) ending in `ext`, as paths.
list_files_recursive :: proc(dir, ext: string) -> []string {
	out: [dynamic]string
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil do return out[:]
	for fi in infos {
		path := join(dir, fi.name)
		if fi.type == .Directory {
			append(&out, ..list_files_recursive(path, ext))
		} else if strings.has_suffix(fi.name, ext) {
			append(&out, path)
		}
	}
	return out[:]
}

// The files in `dir` ending in `ext`, as paths.
list_files :: proc(dir, ext: string) -> []string {
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil do fail("cannot list %s: %v", dir, err)
	out: [dynamic]string
	for fi in infos do if strings.has_suffix(fi.name, ext) do append(&out, join(dir, fi.name))
	return out[:]
}

// Slang's compiler: $SLANGC, `slangc` on PATH, or ~/.local/opt/slang (it is not packaged
// on Arch; releases: https://github.com/shader-slang/slang/releases).
find_slangc :: proc() -> string {
	if s := os.get_env("SLANGC", context.allocator); s != "" do return s
	for dir in strings.split(os.get_env("PATH", context.allocator), ":") {
		p := join(dir, "slangc")
		if os.exists(p) do return p
	}
	p := join(os.get_env("HOME", context.allocator), ".local/opt/slang/bin/slangc")
	if os.exists(p) do return p
	fail("slangc not found: install Slang (https://github.com/shader-slang/slang/releases) or set SLANGC")
}

// Starts a command with our stdin/stdout/stderr; the executable is looked up on PATH.
start :: proc(cmd: ..string) -> os.Process {
	p, err := os.process_start({command = cmd, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if err != nil do fail("cannot run %s: %v", cmd[0], err)
	return p
}

wait :: proc(p: os.Process) -> bool {
	state, err := os.process_wait(p)
	return err == nil && state.exited && state.success && state.exit_code == 0
}

// Runs a command to completion; a failure stops the build with its exit status.
run :: proc(cmd: ..string) {
	p := start(..cmd)
	state, err := os.process_wait(p)
	if err != nil do fail("%s: %v", cmd[0], err)
	if !state.success || state.exit_code != 0 {
		os.exit(state.exit_code if state.exit_code != 0 else 1)
	}
}

// Runs a command and returns what it printed.
capture :: proc(cmd: ..string) -> string {
	state, out, _, err := os.process_exec({command = cmd}, context.allocator)
	if err != nil || !state.success do fail("%s failed", cmd[0])
	return string(out)
}
