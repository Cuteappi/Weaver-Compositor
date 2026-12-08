// Driving a display directly: kernel modesetting (KMS) through libdrm, on the GPUs'
// primary nodes (/dev/dri/cardN), opened through the seat (session.odin).
//
// The display pipeline in KMS terms: a *connector* is a port with a monitor on it
// (HDMI-A-1); a *CRTC* scans a picture out to it at a *mode* (resolution and timings); a
// *plane* is a framebuffer the CRTC reads (the primary plane covers the screen); a
// *framebuffer* wraps GPU memory with a size, format and layout (modifier). Atomic
// modesetting sets properties on these objects in one all-or-nothing commit:
//
//   connector.CRTC_ID = crtc       crtc.MODE_ID = <mode blob>, crtc.ACTIVE = 1
//   plane.FB_ID = fb, plane.CRTC_ID = crtc, plane.SRC_* / CRTC_* = the rectangles
//
// Each frame we render into one of three images and commit it to the primary plane as a
// non-blocking page flip. The kernel swaps at the next vblank and sends an event; until
// then no other commit is allowed, so the main loop waits for it (that is our vsync).
// The GPU's "rendering done" fence goes along as the plane's IN_FENCE_FD, so the flip
// waits for the GPU, not the CPU.
//
// One output at a time, and which one follows what is plugged in. On a hybrid laptop
// the ports are split between two GPUs: here the HDMI port is wired to the NVIDIA GPU
// (which renders) and the laptop's own panel (eDP) to the Intel one. So:
//
//   - An external monitor wins whenever one is connected; the laptop panel is switched off
//     while it is. Unplug it and the picture moves back to the panel. (WC_DRM_CONNECTOR
//     pins one.) The kernel announces plugging through udev, and we look again.
//   - Every GPU's card node is opened and kept open, and the ones not in use are blanked.
//     Closing a card would hand it back to the console (the kernel relights it when its
//     last user lets go), so the laptop panel would come back on showing a text login.
//   - When the chosen port is on the GPU that renders, its display engine scans our images
//     out directly (Kms_Path.Direct). When it is on another GPU, that GPU cannot read the
//     render GPU's memory, so each frame is *copied* to it (Link, or Cpu if Link fails).
package render

import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import vk "vendor:vulkan"
import "core:fmt"
import "core:c"
import "core:sys/linux"
import drm "packages:bindings/libdrm"
import li "packages:bindings/libinput"

KMS_BUFFERS :: 3

// How a rendered frame reaches the display.
Kms_Path :: enum {
	// The render GPU's own display engine scans our images out: no copy at all.
	Direct,
	// Another GPU's display engine shows it. Every frame the render GPU copies its image
	// into a linear (untiled) buffer in system memory, exported as a dma-buf, which the
	// display GPU wraps as its framebuffer: one GPU copy over PCIe, no CPU work. (Linear,
	// because two vendors' GPUs share no tiled layout; system memory, because the display
	// GPU cannot reach the other one's video memory.)
	Link,
	// The fallback when the display GPU cannot import that buffer: the render GPU copies
	// the frame into a host buffer, and the CPU copies it into a *dumb buffer* (plain
	// linear memory any KMS driver can allocate and map). Always works; costs a few ms of
	// memcpy per frame.
	Cpu,
}

Kms_Buffer :: struct {
	// what we render into: in Direct also what is scanned out
	image:     vk.Image,
	mem:       vk.DeviceMemory,
	view:      vk.ImageView,
	own:       Image, // Link/Cpu: the render image (image/view above point into it)
	fb:        u32,
	// Link: the linear copy the display GPU reads
	link:      vk.Image,
	link_mem:  vk.DeviceMemory,
	// Cpu: the frame in host memory, and the display GPU's dumb buffer
	stage:     vk.Buffer,
	stage_mem: vk.DeviceMemory,
	stage_map: [^]u8,
	dumb:      u32,
	dumb_map:  [^]u8,
	dumb_size: int,
	pitch:     u32,
}

// A GPU's card node, open for as long as we run (see the top of the file).
Kms_Card :: struct {
	minor: u32,
	fd:    linux.Fd,
}

// The output we would like: a connected port, by its kernel name (sysfs).
Kms_Target :: struct {
	minor:    u32,
	name:     string,
	internal: bool,
}

Kms :: struct {
	fd:            linux.Fd, // the card driving the current output (one of `cards`)
	minor:         u32,
	render_minor:  i64, // the render GPU's card (-1: it has no display engine)
	cards:         [dynamic]Kms_Card,
	path:          Kms_Path,
	have_modifiers: bool,
	connector:     u32,
	crtc:          u32,
	plane:         u32,
	name:          string, // connector name, e.g. HDMI-A-1
	mode:          drm.Mode_Info,
	mode_blob:     u32,
	size:          [2]u32,
	refresh:       f64,
	modifier:      u64,
	buffers:       [KMS_BUFFERS]Kms_Buffer,
	front:         int, // on screen (-1: none yet)
	queued:        int, // committed, waiting for its flip (-1: none)
	need_modeset:  bool,
	active:        bool, // we are DRM master (our VT is in the foreground)
	in_fence:      bool, // the plane takes IN_FENCE_FD
	fence_sem:     vk.Semaphore, // signalled by each frame's submit, exported as a sync_file
	stage_coherent: bool,
	prop_names:    map[u64]string, // (fd << 32 | property id) -> name: ids are per device
	last_flip_ns:  u64,
	commit_ns:     u64,
	dry_run:       bool, // WC_DRM_DRYRUN=1: everything but the commits (tests without DRM master)
	// hotplug
	udev:          ^li.Udev,
	monitor:       ^li.Udev_Monitor,
	rescan:        bool, // look at the ports again (a udev event, or back from another VT)
	recheck_ns:    u64,  // and once more a little later: some drivers update status late
	force_cpu:     bool, // Link failed on this display: rebuild with the Cpu path
	only:          string, // kms_simulate_hotplug: pretend only this port is connected
}

kms: Kms = {fd = -1, front = -1, queued = -1, render_minor = -1}

@(private)
PLANE_ASPECTS := [4]vk.ImageAspectFlags{{.MEMORY_PLANE_0_EXT}, {.MEMORY_PLANE_1_EXT}, {.MEMORY_PLANE_2_EXT}, {.MEMORY_PLANE_3_EXT}}

@(private) DRM_FORMAT_MOD_LINEAR :: 0
// DRM_FORMAT_XRGB8888 ('XR24': B, G, R, X bytes in memory = VK B8G8R8A8) is in render_dmabuf.odin

@(private = "file")
CONNECTOR_TYPES := [?]string{"Unknown", "VGA", "DVI-I", "DVI-D", "DVI-A", "Composite", "SVIDEO", "LVDS", "Component", "DIN", "DP", "HDMI-A", "HDMI-B", "TV", "eDP", "Virtual", "DSI", "DPI", "Writeback", "SPI", "USB"}

// ---------------------------------------------------------------------------- properties

@(private = "file")
prop_name :: proc(fd: linux.Fd, id: u32) -> string {
	key := u64(u32(fd)) << 32 | u64(id)
	if name, ok := kms.prop_names[key]; ok do return name
	p := drm.drmModeGetProperty(c.int(fd), id)
	if p == nil do return ""
	defer drm.drmModeFreeProperty(p)
	name := strings.clone(string(cstring(&p.name[0])))
	kms.prop_names[key] = name
	return name
}

// The id and current value of an object's property called `name` (id 0 if it has none).
@(private)
find_prop_on :: proc(fd: linux.Fd, obj, type: u32, name: string) -> (id: u32, value: u64) {
	props := drm.drmModeObjectGetProperties(c.int(fd), obj, type)
	if props == nil do return
	defer drm.drmModeFreeObjectProperties(props)
	for i in 0 ..< props.count_props {
		if prop_name(fd, props.props[i]) == name do return props.props[i], props.prop_values[i]
	}
	return
}

@(private)
find_prop :: proc(obj, type: u32, name: string) -> (id: u32, value: u64) {
	return find_prop_on(kms.fd, obj, type, name)
}

// The modifiers a plane can scan out XRGB8888 with, from its IN_FORMATS blob. Nil if
// the plane does not say (then only an implicit, linear layout is safe).
@(private)
plane_modifiers :: proc(plane: u32) -> []u64 {
	_, blob_id := find_prop(plane, drm.OBJECT_PLANE, "IN_FORMATS")
	if blob_id == 0 do return nil
	blob := drm.drmModeGetPropertyBlob(c.int(kms.fd), u32(blob_id))
	if blob == nil do return nil
	defer drm.drmModeFreePropertyBlob(blob)
	out := make([dynamic]u64, context.temp_allocator)
	iter: drm.Format_Modifier_Iterator
	for drm.drmModeFormatModifierBlobIterNext(blob, &iter) {
		if iter.fmt == DRM_FORMAT_XRGB8888 do append(&out, iter.mod)
	}
	return out[:] if len(out) > 0 else nil
}

@(private)
mode_refresh :: proc(m: drm.Mode_Info) -> f64 {
	if m.htotal == 0 || m.vtotal == 0 do return f64(m.vrefresh)
	r := f64(m.clock) * 1000 / (f64(m.htotal) * f64(m.vtotal))
	if m.flags & drm.MODE_FLAG_INTERLACE != 0 do r *= 2
	if m.flags & drm.MODE_FLAG_DBLSCAN != 0 do r /= 2
	return r
}

@(private)
connector_name :: proc(conn: ^drm.Mode_Connector) -> string {
	type_name := CONNECTOR_TYPES[conn.connector_type] if int(conn.connector_type) < len(CONNECTOR_TYPES) else "Unknown"
	return fmt.tprintf("%s-%d", type_name, conn.connector_type_id)
}

// A laptop's own panel, rather than a monitor plugged into a port.
@(private = "file")
is_internal :: proc(name: string) -> bool {
	return strings.has_prefix(name, "eDP") || strings.has_prefix(name, "LVDS") || strings.has_prefix(name, "DSI")
}

// ---------------------------------------------------------------------------- choosing the output

// Every GPU card node in sysfs (/sys/class/drm/cardN), opened through the seat and set
// up for atomic modesetting. Kept open (see the top of the file).
@(private)
open_cards :: proc() {
	dir, err := os.open("/sys/class/drm")
	if err != nil do return
	defer os.close(dir)
	entries, _ := os.read_dir(dir, -1, context.temp_allocator)
	for e in entries {
		if !strings.has_prefix(e.name, "card") || strings.contains_rune(e.name, '-') do continue
		minor, ok := strconv.parse_uint(e.name[4:])
		if !ok do continue
		if _, open := card_fd(u32(minor)); open do continue
		path := fmt.tprintf("/dev/dri/card%d", minor)
		fd, opened := session_open_device(path)
		if !opened {
			log.warnf("KMS: cannot open %s", path)
			continue
		}
		cfd := c.int(fd)
		if drm.drmSetClientCap(cfd, drm.CLIENT_CAP_UNIVERSAL_PLANES, 1) != 0 || drm.drmSetClientCap(cfd, drm.CLIENT_CAP_ATOMIC, 1) != 0 {
			log.warnf("KMS: %s has no atomic modesetting (for NVIDIA: nvidia-drm.modeset=1); not using it", path)
			session_close_device(fd)
			continue
		}
		append(&kms.cards, Kms_Card{u32(minor), fd})
		log.infof("KMS: %s open%s", path, " (the render GPU)" if i64(minor) == kms.render_minor else "")
	}
}

@(private)
card_fd :: proc(minor: u32) -> (linux.Fd, bool) {
	for card in kms.cards do if card.minor == minor do return card.fd, true
	return -1, false
}

// The port to use: a connected one, external monitors first (the laptop panel only when
// nothing else is plugged in), then the render GPU's own ports (no copy), then by name.
// WC_DRM_CONNECTOR=NAME picks one outright.
//
// Asked of the drivers themselves (drmModeGetConnector), not read from sysfs
// (/sys/class/drm/card0-HDMI-A-1/status): that file is only what the driver last found,
// and some drivers (NVIDIA's) only announce "something changed" on a hotplug and look at
// the port again when the DRM master asks. Which we are, on every card.
@(private)
pick_target :: proc() -> (best: Kms_Target, ok: bool) {
	want := os.get_env("WC_DRM_CONNECTOR", context.temp_allocator)
	best_score := -1
	for card in kms.cards {
		cfd := c.int(card.fd)
		res := drm.drmModeGetResources(cfd)
		if res == nil do continue
		defer drm.drmModeFreeResources(res)
		for ci in 0 ..< res.count_connectors {
			conn := drm.drmModeGetConnector(cfd, res.connectors[ci]) // (probes the port)
			if conn == nil do continue
			defer drm.drmModeFreeConnector(conn)
			name := connector_name(conn)
			if strings.has_prefix(name, "Writeback") do continue
			if conn.connection != .Connected || conn.count_modes == 0 do continue
			if kms.only != "" && name != kms.only do continue
			internal := is_internal(name)
			score := 0
			if !internal do score += 100
			if i64(card.minor) == kms.render_minor do score += 10
			if want != "" && want == name do score += 1000
			if score > best_score {
				best_score = score
				best = {card.minor, strings.clone(name, context.temp_allocator), internal}
				ok = true
			}
		}
	}
	return
}

