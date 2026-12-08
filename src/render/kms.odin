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

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import vk "vendor:vulkan"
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

@(private = "file")
PLANE_ASPECTS := [4]vk.ImageAspectFlags{{.MEMORY_PLANE_0_EXT}, {.MEMORY_PLANE_1_EXT}, {.MEMORY_PLANE_2_EXT}, {.MEMORY_PLANE_3_EXT}}

@(private = "file") DRM_FORMAT_MOD_LINEAR :: 0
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
@(private = "file")
find_prop_on :: proc(fd: linux.Fd, obj, type: u32, name: string) -> (id: u32, value: u64) {
	props := drm.drmModeObjectGetProperties(c.int(fd), obj, type)
	if props == nil do return
	defer drm.drmModeFreeObjectProperties(props)
	for i in 0 ..< props.count_props {
		if prop_name(fd, props.props[i]) == name do return props.props[i], props.prop_values[i]
	}
	return
}

@(private = "file")
find_prop :: proc(obj, type: u32, name: string) -> (id: u32, value: u64) {
	return find_prop_on(kms.fd, obj, type, name)
}

// The modifiers a plane can scan out XRGB8888 with, from its IN_FORMATS blob. Nil if
// the plane does not say (then only an implicit, linear layout is safe).
@(private = "file")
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

@(private = "file")
mode_refresh :: proc(m: drm.Mode_Info) -> f64 {
	if m.htotal == 0 || m.vtotal == 0 do return f64(m.vrefresh)
	r := f64(m.clock) * 1000 / (f64(m.htotal) * f64(m.vtotal))
	if m.flags & drm.MODE_FLAG_INTERLACE != 0 do r *= 2
	if m.flags & drm.MODE_FLAG_DBLSCAN != 0 do r /= 2
	return r
}

@(private = "file")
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
@(private = "file")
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

@(private = "file")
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
@(private = "file")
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

// ---------------------------------------------------------------------------- setup

// Opens every GPU's card node, picks the output (pick_target) and sets it up. `render_minor`
// is the render GPU's card (-1 if it has no display engine). Returns false (with a log line
// saying why) if there is nothing to show a picture on.
kms_open :: proc(render_minor: i64) -> bool {
	kms.dry_run = os.get_env("WC_DRM_DRYRUN", context.temp_allocator) == "1"
	if kms.dry_run do log.warn("WC_DRM_DRYRUN=1: rendering into the scanout buffers, but never showing them")
	kms.render_minor = render_minor
	kms.active = true
	open_cards()
	if len(kms.cards) == 0 {
		log.error("KMS: no GPU card node could be opened")
		return false
	}
	hotplug_init()
	t, ok := pick_target()
	if !ok {
		log.error("KMS: no monitor is connected to any GPU")
		return false
	}
	return output_open(t)
}

// Watches the kernel's device events for the "drm" subsystem: a monitor plugged in or out
// is a "change" event on its card (HOTPLUG=1). We do not read the details, we just look at
// the ports again (kms_update_output).
@(private = "file")
hotplug_init :: proc() {
	kms.udev = li.udev_new()
	if kms.udev == nil do return
	kms.monitor = li.udev_monitor_new_from_netlink(kms.udev, "udev")
	if kms.monitor == nil do return
	li.udev_monitor_filter_add_match_subsystem_devtype(kms.monitor, "drm", nil)
	if li.udev_monitor_enable_receiving(kms.monitor) != 0 {
		log.warn("KMS: cannot watch for monitors being plugged in (udev); the output is fixed")
		li.udev_monitor_unref(kms.monitor)
		kms.monitor = nil
	}
}

// The fd to poll for hotplug events (-1: none).
kms_hotplug_fd :: proc() -> linux.Fd {
	return linux.Fd(li.udev_monitor_get_fd(kms.monitor)) if kms.monitor != nil else -1
}

// Sets up the output on port `t`: its card, the mode, a CRTC and primary plane, and the
// buffers for the path frames take to it.
@(private = "file")
output_open :: proc(t: Kms_Target) -> bool {
	fd, ok := card_fd(t.minor)
	if !ok do return false
	kms.fd, kms.minor = fd, t.minor
	cfd := c.int(fd)
	path := fmt.tprintf("/dev/dri/card%d", t.minor)
	cap: u64
	kms.have_modifiers = drm.drmGetCap(cfd, drm.CAP_ADDFB2_MODIFIERS, &cap) == 0 && cap != 0

	res := drm.drmModeGetResources(cfd)
	if res == nil do return kms_fail("drmModeGetResources")
	defer drm.drmModeFreeResources(res)

	found := false
	for ci in 0 ..< res.count_connectors {
		conn := drm.drmModeGetConnector(cfd, res.connectors[ci])
		if conn == nil do continue
		defer drm.drmModeFreeConnector(conn)
		name := connector_name(conn)
		connected := conn.connection == .Connected && conn.count_modes > 0
		log.debugf("connector %s on %s: %s, %d modes", name, path, "connected" if connected else "not connected", conn.count_modes)
		if found || !connected || name != t.name do continue

		mode := pick_mode(conn.modes[:conn.count_modes])
		crtc, plane := pick_crtc_plane(conn, res)
		if crtc == 0 || plane == 0 {
			log.warnf("no free CRTC/plane for %s", name)
			continue
		}
		kms.connector, kms.crtc, kms.plane = conn.connector_id, crtc, plane
		kms.name = strings.clone(name)
		kms.mode = mode
		kms.size = {u32(mode.hdisplay), u32(mode.vdisplay)}
		kms.refresh = mode_refresh(mode)
		found = true
	}
	if !found {
		log.errorf("KMS: %s on %s has no usable mode", t.name, path)
		return false
	}

	if drm.drmModeCreatePropertyBlob(cfd, &kms.mode, size_of(drm.Mode_Info), &kms.mode_blob) != 0 do return kms_fail("drmModeCreatePropertyBlob")
	fence_id, _ := find_prop(kms.plane, drm.OBJECT_PLANE, "IN_FENCE_FD")
	kms.in_fence = fence_id != 0 && os.get_env("WC_DRM_NO_FENCE", context.temp_allocator) == ""

	mods := plane_modifiers(kms.plane) if kms.have_modifiers else nil
	direct := i64(t.minor) == kms.render_minor
	copy := os.get_env("WC_DRM_COPY", context.temp_allocator) // link | cpu: force a copy path (testing)
	switch {
	case direct && copy == "":
		kms.path = .Direct
		if !scanout_create(mods) do return false
	case kms.force_cpu || copy == "cpu":
		kms.path = .Cpu
		if !cpu_create() do return false
	case:
		kms.path = .Link
		if !link_create(mods) {
			log.warn("KMS: the display GPU cannot read the render GPU's buffers; copying frames on the CPU instead")
			buffers_destroy()
			kms.path = .Cpu
			if !cpu_create() do return false
		}
	}
	if kms.path == .Cpu do kms.in_fence = false // the CPU copies after waiting for the frame

	export := vk.ExportSemaphoreCreateInfo{sType = .EXPORT_SEMAPHORE_CREATE_INFO, handleTypes = {.SYNC_FD}}
	vk_check(vk.CreateSemaphore(r.device, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO, pNext = &export}, nil, &kms.fence_sem), "scanout fence semaphore")

	log.infof("KMS: %s %dx%d @ %.2f Hz on %s (%v; CRTC %d, plane %d, %d scanout modifiers, in-fence %v)",
		kms.name, kms.size.x, kms.size.y, kms.refresh, path, kms.path, kms.crtc, kms.plane, len(mods), kms.in_fence)
	kms.front, kms.queued = -1, -1
	kms.need_modeset = true
	return true

	pick_mode :: proc(modes: []drm.Mode_Info) -> drm.Mode_Info {
		// the monitor's preferred resolution, at the fastest refresh it offers for it
		// (EDIDs usually prefer 60 Hz even on a 144 Hz monitor); no interlaced modes
		best := modes[0]
		for m in modes do if m.type & drm.MODE_TYPE_PREFERRED != 0 { best = m; break }
		for m in modes {
			if m.hdisplay == best.hdisplay && m.vdisplay == best.vdisplay && m.flags & drm.MODE_FLAG_INTERLACE == 0 && mode_refresh(m) > mode_refresh(best) + 0.5 {
				best = m
			}
		}
		// WC_DRM_MODE=WxH or WxH@HZ
		if want := os.get_env("WC_DRM_MODE", context.temp_allocator); want != "" {
			hz := 0.0
			if at := strings.index_byte(want, '@'); at >= 0 {
				hz = strconv.parse_f64(want[at + 1:]) or_else 0
				want = want[:at]
			}
			if x := strings.index_byte(want, 'x'); x >= 0 {
				w := strconv.parse_int(want[:x]) or_else 0
				h := strconv.parse_int(want[x + 1:]) or_else 0
				matched := false
				for m in modes {
					if int(m.hdisplay) != w || int(m.vdisplay) != h do continue
					if !matched || (hz > 0 && abs(mode_refresh(m) - hz) < abs(mode_refresh(best) - hz)) ||
					   (hz == 0 && mode_refresh(m) > mode_refresh(best)) {
						best, matched = m, true
					}
				}
				if !matched do log.warnf("WC_DRM_MODE=%s: no such mode; using the default", want)
			}
		}
		return best
	}
	pick_crtc_plane :: proc(conn: ^drm.Mode_Connector, res: ^drm.Mode_Res) -> (crtc, plane: u32) {
		cfd := c.int(kms.fd)
		possible, current: u32
		for ei in 0 ..< conn.count_encoders {
			e := drm.drmModeGetEncoder(cfd, conn.encoders[ei])
			if e == nil do continue
			possible |= e.possible_crtcs
			if e.encoder_id == conn.encoder_id do current = e.crtc_id
			drm.drmModeFreeEncoder(e)
		}
		crtcs := res.crtcs[:res.count_crtcs]
		index := -1
		for id, i in crtcs do if id == current && possible & (1 << u32(i)) != 0 do index = i
		if index < 0 do for _, i in crtcs do if possible & (1 << u32(i)) != 0 { index = i; break }
		if index < 0 do return 0, 0
		crtc = crtcs[index]

		pres := drm.drmModeGetPlaneResources(cfd)
		if pres == nil do return 0, 0
		defer drm.drmModeFreePlaneResources(pres)
		for pid in pres.planes[:pres.count_planes] {
			p := drm.drmModeGetPlane(cfd, pid)
			if p == nil do continue
			defer drm.drmModeFreePlane(p)
			if p.possible_crtcs & (1 << u32(index)) == 0 do continue
			if _, type := find_prop(pid, drm.OBJECT_PLANE, "type"); type != drm.PLANE_TYPE_PRIMARY do continue
			if plane == 0 || p.crtc_id == crtc do plane = pid
		}
		return crtc, plane
	}
}

@(private = "file")
kms_fail :: proc(what: string) -> bool {
	log.errorf("KMS: %s failed", what)
	return false
}

// The DRM format modifiers the render GPU can make B8G8R8A8 images with, export as
// dma-bufs and use for `usage`, that the plane can scan out (`kms_mods`; nil: linear only).
@(private = "file")
export_modifiers :: proc(kms_mods: []u64, usage: vk.ImageUsageFlags, format_list: ^vk.ImageFormatListCreateInfo) -> (candidates: []u64, vk_mods: []vk.DrmFormatModifierPropertiesEXT) {
	list := vk.DrmFormatModifierPropertiesListEXT{sType = .DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT}
	props := vk.FormatProperties2{sType = .FORMAT_PROPERTIES_2, pNext = &list}
	vk.GetPhysicalDeviceFormatProperties2(r.phys, .B8G8R8A8_UNORM, &props)
	vk_mods = make([]vk.DrmFormatModifierPropertiesEXT, list.drmFormatModifierCount, context.temp_allocator)
	list.pDrmFormatModifierProperties = raw_data(vk_mods)
	vk.GetPhysicalDeviceFormatProperties2(r.phys, .B8G8R8A8_UNORM, &props)
	out := make([dynamic]u64, context.temp_allocator)
	for m in vk_mods {
		if .COLOR_ATTACHMENT in usage && .COLOR_ATTACHMENT not_in m.drmFormatModifierTilingFeatures do continue
		if .TRANSFER_DST in usage && .TRANSFER_DST not_in m.drmFormatModifierTilingFeatures do continue
		if kms_mods != nil && !slice.contains(kms_mods, m.drmFormatModifier) do continue
		if kms_mods == nil && m.drmFormatModifier != DRM_FORMAT_MOD_LINEAR do continue
		mod_info := vk.PhysicalDeviceImageDrmFormatModifierInfoEXT {
			sType = .PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT, pNext = format_list,
			drmFormatModifier = m.drmFormatModifier, sharingMode = .EXCLUSIVE,
		}
		ext_info := vk.PhysicalDeviceExternalImageFormatInfo{sType = .PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO, pNext = &mod_info, handleType = {.DMA_BUF_EXT}}
		info := vk.PhysicalDeviceImageFormatInfo2 {
			sType = .PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2, pNext = &ext_info,
			format = .B8G8R8A8_UNORM, type = .D2, tiling = .DRM_FORMAT_MODIFIER_EXT, usage = usage,
			flags = {.MUTABLE_FORMAT} if format_list != nil else {},
		}
		ext_props := vk.ExternalImageFormatProperties{sType = .EXTERNAL_IMAGE_FORMAT_PROPERTIES}
		img_props := vk.ImageFormatProperties2{sType = .IMAGE_FORMAT_PROPERTIES_2, pNext = &ext_props}
		if vk.GetPhysicalDeviceImageFormatProperties2(r.phys, &info, &img_props) != .SUCCESS do continue
		if .EXPORTABLE not_in ext_props.externalMemoryProperties.externalMemoryFeatures do continue
		e := img_props.imageFormatProperties.maxExtent
		if e.width < kms.size.x || e.height < kms.size.y do continue
		append(&out, m.drmFormatModifier)
	}
	return out[:], vk_mods
}

// An exportable image with one of `candidates` as its layout, its memory (system memory
// first if `host_memory`), and a KMS framebuffer for it on the output's card.
@(private = "file")
exported_image :: proc(candidates: []u64, vk_mods: []vk.DrmFormatModifierPropertiesEXT, usage: vk.ImageUsageFlags,
	format_list: ^vk.ImageFormatListCreateInfo, host_memory: bool, first: bool) -> (image: vk.Image, mem: vk.DeviceMemory, fb: u32, ok: bool) {
	mod_list := vk.ImageDrmFormatModifierListCreateInfoEXT {
		sType = .IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT, pNext = format_list,
		drmFormatModifierCount = u32(len(candidates)), pDrmFormatModifiers = raw_data(candidates),
	}
	ext := vk.ExternalMemoryImageCreateInfo{sType = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO, pNext = &mod_list, handleTypes = {.DMA_BUF_EXT}}
	image_info := vk.ImageCreateInfo {
		sType = .IMAGE_CREATE_INFO, pNext = &ext, flags = {.MUTABLE_FORMAT} if format_list != nil else {}, imageType = .D2,
		format = .B8G8R8A8_UNORM, extent = {kms.size.x, kms.size.y, 1}, mipLevels = 1, arrayLayers = 1,
		samples = {._1}, tiling = .DRM_FORMAT_MODIFIER_EXT, usage = usage, sharingMode = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}
	if vk.CreateImage(r.device, &image_info, nil, &image) != .SUCCESS {
		kms_fail("scanout image")
		return
	}

	req: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(r.device, image, &req)
	type: u32
	found := false
	if host_memory {
		// system memory (host visible, not in the GPU's own VRAM): another device can read it
		type, found = memory_type(req.memoryTypeBits, {.HOST_VISIBLE}, {.DEVICE_LOCAL})
		if !found do type, found = memory_type(req.memoryTypeBits, {.HOST_VISIBLE}, {})
	}
	if !found do type, found = memory_type(req.memoryTypeBits, {.DEVICE_LOCAL}, {})
	if !found do type, found = memory_type(req.memoryTypeBits, {}, {})
	export := vk.ExportMemoryAllocateInfo{sType = .EXPORT_MEMORY_ALLOCATE_INFO, handleTypes = {.DMA_BUF_EXT}}
	dedicated := vk.MemoryDedicatedAllocateInfo{sType = .MEMORY_DEDICATED_ALLOCATE_INFO, pNext = &export, image = image}
	alloc_info := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, pNext = &dedicated, allocationSize = req.size, memoryTypeIndex = type}
	if vk.AllocateMemory(r.device, &alloc_info, nil, &mem) != .SUCCESS {
		kms_fail("scanout memory")
		return
	}
	vk_check(vk.BindImageMemory(r.device, image, mem, 0), "bind scanout memory")

	mod_props := vk.ImageDrmFormatModifierPropertiesEXT{sType = .IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT}
	vk_check(vk.GetImageDrmFormatModifierPropertiesEXT(r.device, image, &mod_props), "scanout modifier")
	kms.modifier = mod_props.drmFormatModifier
	planes := 1
	for m in vk_mods do if m.drmFormatModifier == kms.modifier do planes = int(m.drmFormatModifierPlaneCount)

	// the memory as a dma-buf, imported by the display driver as a GEM handle
	dmabuf_fd: i32 = -1
	if vk.GetMemoryFdKHR(r.device, &vk.MemoryGetFdInfoKHR{sType = .MEMORY_GET_FD_INFO_KHR, memory = mem, handleType = {.DMA_BUF_EXT}}, &dmabuf_fd) != .SUCCESS {
		kms_fail("export scanout memory")
		return
	}
	handle: u32
	rc := drm.drmPrimeFDToHandle(c.int(kms.fd), c.int(dmabuf_fd), &handle)
	linux.close(linux.Fd(dmabuf_fd))
	if rc != 0 {
		log.errorf("KMS: the display cannot import the GPU's buffer (%v)", linux.Errno(-rc))
		return
	}
	handles, pitches, offsets: [4]u32
	modifiers: [4]u64
	for p in 0 ..< planes {
		layout: vk.SubresourceLayout
		vk.GetImageSubresourceLayout(r.device, image, &vk.ImageSubresource{aspectMask = PLANE_ASPECTS[p]}, &layout)
		handles[p], pitches[p], offsets[p] = handle, u32(layout.rowPitch), u32(layout.offset)
		if kms.have_modifiers do modifiers[p] = kms.modifier
	}
	rc = drm.drmModeAddFB2WithModifiers(c.int(kms.fd), kms.size.x, kms.size.y, DRM_FORMAT_XRGB8888,
		&handles, &pitches, &offsets, &modifiers, &fb, drm.MODE_FB_MODIFIERS if kms.have_modifiers else 0)
	drm.drmCloseBufferHandle(c.int(kms.fd), handle) // the framebuffer keeps the buffer
	if rc != 0 {
		log.errorf("KMS: drmModeAddFB2WithModifiers failed (%v) for modifier %#x", linux.Errno(-rc), kms.modifier)
		return
	}
	if first do log.infof("KMS: scanout buffers use modifier %#x (%d plane%s, pitch %d)", kms.modifier, planes, "" if planes == 1 else "s", pitches[0])
	return image, mem, fb, true
}

// A memory type with all of `want` and none of `avoid`.
@(private = "file")
memory_type :: proc(bits: u32, want, avoid: vk.MemoryPropertyFlags) -> (u32, bool) {
	for i in 0 ..< r.mem_props.memoryTypeCount {
		f := r.mem_props.memoryTypes[i].propertyFlags
		if bits & (1 << i) != 0 && f >= want && f & avoid == {} do return i, true
	}
	return 0, false
}

// Direct: three images the render GPU draws into and its own display engine scans out,
// with a layout (DRM format modifier) both understand. Rendered as sRGB through a second
// view format.
@(private = "file")
scanout_create :: proc(kms_mods: []u64) -> bool {
	view_formats := [2]vk.Format{.B8G8R8A8_UNORM, COLOR_FORMAT}
	format_list := vk.ImageFormatListCreateInfo{sType = .IMAGE_FORMAT_LIST_CREATE_INFO, viewFormatCount = 2, pViewFormats = &view_formats[0]}
	usage := vk.ImageUsageFlags{.COLOR_ATTACHMENT, .TRANSFER_SRC}
	candidates, vk_mods := export_modifiers(kms_mods, usage, &format_list)
	if len(candidates) == 0 {
		log.error("KMS: the GPU cannot render into any layout this display can scan out")
		return false
	}
	if os.get_env("WC_DRM_LINEAR", context.temp_allocator) != "" && slice.contains(candidates, DRM_FORMAT_MOD_LINEAR) {
		candidates = []u64{DRM_FORMAT_MOD_LINEAR}
	}
	for &b, i in kms.buffers {
		ok: bool
		b.image, b.mem, b.fb, ok = exported_image(candidates, vk_mods, usage, &format_list, false, i == 0)
		if !ok do return false
		vk_check(vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
			sType = .IMAGE_VIEW_CREATE_INFO, image = b.image, viewType = .D2, format = COLOR_FORMAT,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}, nil, &b.view), "scanout view")
	}
	return true
}

// The render images of the copy paths: ordinary images on the render GPU.
@(private = "file")
render_images_create :: proc() {
	for &b in kms.buffers {
		b.own = image_create(kms.size.x, kms.size.y, COLOR_FORMAT, {.COLOR_ATTACHMENT, .TRANSFER_SRC}, {.COLOR})
		b.image, b.view = b.own.image, b.own.view
	}
}

// Link: render images, and for each a linear copy in system memory that the display GPU
// imports (see Kms_Path).
@(private = "file")
link_create :: proc(kms_mods: []u64) -> bool {
	usage := vk.ImageUsageFlags{.TRANSFER_DST}
	candidates, vk_mods := export_modifiers(kms_mods, usage, nil)
	if !slice.contains(candidates, DRM_FORMAT_MOD_LINEAR) {
		log.warn("KMS: the render GPU cannot export a linear image this display can scan out")
		return false
	}
	render_images_create()
	for &b, i in kms.buffers {
		ok: bool
		b.link, b.link_mem, b.fb, ok = exported_image([]u64{DRM_FORMAT_MOD_LINEAR}, vk_mods, usage, nil, true, i == 0)
		if !ok do return false
	}
	return true
}

// Cpu: render images, a host buffer for each frame, and dumb buffers on the display GPU.
@(private = "file")
cpu_create :: proc() -> bool {
	render_images_create()
	w, h := kms.size.x, kms.size.y
	cfd := c.int(kms.fd)
	for &b in kms.buffers {
		// the host copy: cached memory, so the CPU reads it at full speed
		vk_check(vk.CreateBuffer(r.device, &vk.BufferCreateInfo {
			sType = .BUFFER_CREATE_INFO, size = vk.DeviceSize(w * h * 4), usage = {.TRANSFER_DST}, sharingMode = .EXCLUSIVE,
		}, nil, &b.stage), "frame copy buffer")
		req: vk.MemoryRequirements
		vk.GetBufferMemoryRequirements(r.device, b.stage, &req)
		type, found := memory_type(req.memoryTypeBits, {.HOST_VISIBLE, .HOST_CACHED}, {})
		if !found do type, found = memory_type(req.memoryTypeBits, {.HOST_VISIBLE, .HOST_COHERENT}, {})
		if !found do return kms_fail("host memory for the frame copy")
		kms.stage_coherent = .HOST_COHERENT in r.mem_props.memoryTypes[type].propertyFlags
		if vk.AllocateMemory(r.device, &vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = req.size, memoryTypeIndex = type}, nil, &b.stage_mem) != .SUCCESS {
			return kms_fail("frame copy memory")
		}
		vk.BindBufferMemory(r.device, b.stage, b.stage_mem, 0)
		ptr: rawptr
		vk.MapMemory(r.device, b.stage_mem, 0, vk.DeviceSize(vk.WHOLE_SIZE), {}, &ptr)
		b.stage_map = cast([^]u8)ptr

		// the dumb buffer, mapped, and its framebuffer
		create := drm.Mode_Create_Dumb{width = w, height = h, bpp = 32}
		if drm.drmIoctl(cfd, drm.IOCTL_MODE_CREATE_DUMB, &create) != 0 do return kms_fail("DRM_IOCTL_MODE_CREATE_DUMB")
		b.dumb, b.pitch, b.dumb_size = create.handle, create.pitch, int(create.size)
		mapping := drm.Mode_Map_Dumb{handle = b.dumb}
		if drm.drmIoctl(cfd, drm.IOCTL_MODE_MAP_DUMB, &mapping) != 0 do return kms_fail("DRM_IOCTL_MODE_MAP_DUMB")
		mp, err := linux.mmap(0, uint(b.dumb_size), {.READ, .WRITE}, {.SHARED}, kms.fd, i64(mapping.offset))
		if err != .NONE do return kms_fail("mmap of the dumb buffer")
		b.dumb_map = cast([^]u8)mp
		handles, pitches, offsets: [4]u32
		modifiers: [4]u64
		handles[0], pitches[0] = b.dumb, b.pitch
		if drm.drmModeAddFB2WithModifiers(cfd, w, h, DRM_FORMAT_XRGB8888, &handles, &pitches, &offsets, &modifiers, &b.fb, 0) != 0 {
			return kms_fail("drmModeAddFB2 (dumb buffer)")
		}
	}
	log.infof("KMS: frames are copied by the CPU into dumb buffers (pitch %d)", kms.buffers[0].pitch)
	return true
}

// Frees the output's buffers and framebuffers (not the card: it stays open).
@(private = "file")
buffers_destroy :: proc() {
	cfd := c.int(kms.fd)
	for &b in kms.buffers {
		if b.fb != 0 do drm.drmModeRmFB(cfd, b.fb)
		if b.own.image != 0 {
			image_destroy(b.own)
		} else {
			if b.view != 0 do vk.DestroyImageView(r.device, b.view, nil)
			if b.image != 0 do vk.DestroyImage(r.device, b.image, nil)
			if b.mem != 0 do vk.FreeMemory(r.device, b.mem, nil)
		}
		if b.link != 0 do vk.DestroyImage(r.device, b.link, nil)
		if b.link_mem != 0 do vk.FreeMemory(r.device, b.link_mem, nil)
		if b.stage != 0 do vk.DestroyBuffer(r.device, b.stage, nil)
		if b.stage_mem != 0 do vk.FreeMemory(r.device, b.stage_mem, nil)
		if b.dumb_map != nil do linux.munmap(b.dumb_map, uint(b.dumb_size))
		if b.dumb != 0 {
			destroy := drm.Mode_Destroy_Dumb{handle = b.dumb}
			drm.drmIoctl(cfd, drm.IOCTL_MODE_DESTROY_DUMB, &destroy)
		}
		b = {}
	}
}

// Lets go of the current output: switches it off (`turn_off`) and frees its buffers.
@(private = "file")
output_close :: proc(turn_off: bool) {
	if kms.fd < 0 do return
	if turn_off && kms.active && !kms.dry_run do blank_card(kms.fd)
	buffers_destroy()
	if kms.fence_sem != 0 do vk.DestroySemaphore(r.device, kms.fence_sem, nil)
	if kms.mode_blob != 0 do drm.drmModeDestroyPropertyBlob(c.int(kms.fd), kms.mode_blob)
	delete(kms.name)
	kms.name, kms.fence_sem, kms.mode_blob = "", 0, 0
	kms.connector, kms.crtc, kms.plane = 0, 0, 0
	kms.front, kms.queued = -1, -1
	kms.fd = -1
}

// Switches everything on a card off: every port, CRTC and plane. (Our way of turning the
// laptop panel off while a monitor is plugged in.)
@(private = "file")
blank_card :: proc(fd: linux.Fd) {
	cfd := c.int(fd)
	req := drm.drmModeAtomicAlloc()
	defer drm.drmModeAtomicFree(req)
	set :: proc(req: ^drm.Atomic_Req, obj, prop: u32, value: u64) {
		if prop != 0 do drm.drmModeAtomicAddProperty(req, obj, prop, value)
	}
	res := drm.drmModeGetResources(cfd)
	if res == nil do return
	defer drm.drmModeFreeResources(res)
	n := 0
	for conn in res.connectors[:res.count_connectors] {
		if id, v := find_prop_on(fd, conn, drm.OBJECT_CONNECTOR, "CRTC_ID"); v != 0 { set(req, conn, id, 0); n += 1 }
	}
	for crtc in res.crtcs[:res.count_crtcs] {
		if id, v := find_prop_on(fd, crtc, drm.OBJECT_CRTC, "ACTIVE"); v != 0 {
			set(req, crtc, id, 0)
			mode_id, _ := find_prop_on(fd, crtc, drm.OBJECT_CRTC, "MODE_ID")
			set(req, crtc, mode_id, 0)
			n += 1
		}
	}
	if pres := drm.drmModeGetPlaneResources(cfd); pres != nil {
		defer drm.drmModeFreePlaneResources(pres)
		for pid in pres.planes[:pres.count_planes] {
			if crtc_id, on := find_prop_on(fd, pid, drm.OBJECT_PLANE, "CRTC_ID"); on != 0 {
				fb_id, _ := find_prop_on(fd, pid, drm.OBJECT_PLANE, "FB_ID")
				set(req, pid, fb_id, 0)
				set(req, pid, crtc_id, 0)
				n += 1
			}
		}
	}
	if n == 0 do return // already dark
	if rc := drm.drmModeAtomicCommit(cfd, req, drm.MODE_ATOMIC_ALLOW_MODESET, nil); rc != 0 {
		log.warnf("KMS: could not switch off the outputs of a GPU (%v)", linux.Errno(-rc))
	}
}

// Every card but the one we show on goes dark.
@(private = "file")
blank_others :: proc() {
	for card in kms.cards do if card.fd != kms.fd do blank_card(card.fd)
}

kms_shutdown :: proc() {
	output_close(false)
	for card in kms.cards do session_close_device(card.fd) // (a card going back to the console relights it)
	delete(kms.cards)
	for _, name in kms.prop_names do delete(name)
	delete(kms.prop_names)
	delete(kms.only)
	if kms.monitor != nil do li.udev_monitor_unref(kms.monitor)
	if kms.udev != nil do li.udev_unref(kms.udev)
	kms = {fd = -1, front = -1, queued = -1, render_minor = -1}
}

// ---------------------------------------------------------------------------- hotplug

// Looks at the ports again when something was plugged in or out (or we are back from
// another VT) and moves the picture if a better output is there, or the current one is
// gone. Returns true if the output's size changed: the renderer's targets are already
// rebuilt, the caller tells the scene and clients.
kms_update_output :: proc() -> bool {
	if kms.recheck_ns != 0 && time_ns() >= kms.recheck_ns {
		kms.recheck_ns = 0
		kms.rescan = true
	}
	if !kms.rescan || !kms.active do return false
	kms.rescan = false
	reopen := kms.force_cpu && kms.path == .Link
	open_cards() // (a GPU that appeared: an eGPU)
	t, ok := pick_target()
	if !ok {
		log.warn("KMS: no monitor connected anywhere; keeping the current output")
		return false
	}
	if !reopen && kms.fd >= 0 && t.minor == kms.minor && t.name == kms.name do return false

	log.infof("KMS: moving the picture from %s to %s (card%d)", kms.name if kms.name != "" else "nothing", t.name, t.minor)
	old := kms.size
	vk.DeviceWaitIdle(r.device) // nothing may still be drawing into the old buffers
	output_close(true)
	if !output_open(t) {
		log.error("KMS: the new output could not be set up; trying again shortly")
		output_close(false)
		kms.recheck_ns = time_ns() + 2_000_000_000
		return false
	}
	kms_fill_swapchain()
	if kms.size == old do return false
	targets_destroy()
	targets_create(r.swap_extent)
	return true
}

// For scripted checks (--at T output:NAME): from now on only port `name` counts as
// connected ("" : all of them again), and the ports are looked at as after a hotplug.
kms_simulate_hotplug :: proc(name: string) {
	delete(kms.only)
	kms.only = strings.clone(name)
	kms.rescan = true
	log.infof("KMS: simulated hotplug: %s", name if name != "" else "every port as it is")
}

// ---------------------------------------------------------------------------- frames

// The renderer's swapchain stand-ins: images to render into (see frame_render).
kms_fill_swapchain :: proc() {
	clear(&r.swap_images)
	clear(&r.swap_views)
	for b in kms.buffers {
		append(&r.swap_images, b.image)
		append(&r.swap_views, b.view)
	}
	r.swap_extent = {kms.size.x, kms.size.y}
}

// Can a frame be shown now? Not while a flip is on its way (one commit at a time) or
// while another session owns the display.
kms_ready :: proc() -> bool {
	return kms.active && kms.fd >= 0 && kms.queued < 0
}

// A buffer that is neither on screen nor waiting to be.
kms_next_buffer :: proc() -> u32 {
	for i in 0 ..< KMS_BUFFERS {
		if i != kms.front && i != kms.queued do return u32(i)
	}
	return 0
}

// The copy paths' last step of a frame, recorded after it is drawn into the render image
// (left in layout `from`): copy it to where the display GPU reads it.
kms_record_copy :: proc(cmd: vk.CommandBuffer, from: vk.ImageLayout, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) {
	b := &kms.buffers[r.image_index]
	if from != .TRANSFER_SRC_OPTIMAL {
		transition(cmd, b.image, from, .TRANSFER_SRC_OPTIMAL, src_stage, src_access, {.COPY}, {.TRANSFER_READ})
	}
	w, h := kms.size.x, kms.size.y
	switch kms.path {
	case .Direct:
	case .Link:
		// (the formats differ only in sRGB-ness: the bytes are copied as they are)
		transition(cmd, b.link, .UNDEFINED, .TRANSFER_DST_OPTIMAL, {.COPY}, {}, {.COPY}, {.TRANSFER_WRITE})
		region := vk.ImageCopy {
			srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			extent         = {w, h, 1},
		}
		vk.CmdCopyImage(cmd, b.image, .TRANSFER_SRC_OPTIMAL, b.link, .TRANSFER_DST_OPTIMAL, 1, &region)
		// hand it to the display GPU (the "foreign" queue family)
		barrier := vk.ImageMemoryBarrier2 {
			sType = .IMAGE_MEMORY_BARRIER_2, srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE},
			dstStageMask = {.BOTTOM_OF_PIPE}, oldLayout = .TRANSFER_DST_OPTIMAL, newLayout = .GENERAL,
			srcQueueFamilyIndex = r.queue_family, dstQueueFamilyIndex = QUEUE_FAMILY_FOREIGN, image = b.link,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 1, pImageMemoryBarriers = &barrier})
	case .Cpu:
		region := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {w, h, 1}}
		vk.CmdCopyImageToBuffer(cmd, b.image, .TRANSFER_SRC_OPTIMAL, b.stage, 1, &region)
		vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
			sType = .DEPENDENCY_INFO, memoryBarrierCount = 1,
			pMemoryBarriers = &vk.MemoryBarrier2 {
				sType = .MEMORY_BARRIER_2, srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE},
				dstStageMask = {.HOST}, dstAccessMask = {.HOST_READ},
			},
		})
	}
}

// A full modeset also switches off whatever else is lit on this GPU: other connectors,
// CRTCs and planes (a previous compositor's or the console's leftovers).
@(private = "file")
add_modeset :: proc(req: ^drm.Atomic_Req) {
	cfd := c.int(kms.fd)
	set :: proc(req: ^drm.Atomic_Req, obj, prop: u32, value: u64) {
		if prop != 0 do drm.drmModeAtomicAddProperty(req, obj, prop, value)
	}
	res := drm.drmModeGetResources(cfd)
	if res == nil do return
	defer drm.drmModeFreeResources(res)
	for conn in res.connectors[:res.count_connectors] {
		id, v := find_prop(conn, drm.OBJECT_CONNECTOR, "CRTC_ID")
		if conn == kms.connector do set(req, conn, id, u64(kms.crtc))
		else if v != 0 do set(req, conn, id, 0)
	}
	for crtc in res.crtcs[:res.count_crtcs] {
		active_id, active := find_prop(crtc, drm.OBJECT_CRTC, "ACTIVE")
		mode_id, _ := find_prop(crtc, drm.OBJECT_CRTC, "MODE_ID")
		if crtc == kms.crtc {
			set(req, crtc, mode_id, u64(kms.mode_blob))
			set(req, crtc, active_id, 1)
			vrr, _ := find_prop(crtc, drm.OBJECT_CRTC, "VRR_ENABLED")
			set(req, crtc, vrr, 0)
		} else if active != 0 {
			set(req, crtc, active_id, 0)
			set(req, crtc, mode_id, 0)
		}
	}
	pres := drm.drmModeGetPlaneResources(cfd)
	if pres == nil do return
	defer drm.drmModeFreePlaneResources(pres)
	for pid in pres.planes[:pres.count_planes] {
		if pid == kms.plane do continue
		crtc_id, on := find_prop(pid, drm.OBJECT_PLANE, "CRTC_ID")
		fb_id, _ := find_prop(pid, drm.OBJECT_PLANE, "FB_ID")
		if on != 0 {
			set(req, pid, fb_id, 0)
			set(req, pid, crtc_id, 0)
		}
	}
}

// Shows buffer `index`: a page flip at the next vblank (a full modeset the first time and
// after we come back from another VT). `fence_fd` (-1 if none) is signalled when the GPU
// has finished drawing into it. Takes ownership of fence_fd.
kms_present :: proc(index: u32, fence_fd: i32) -> bool {
	defer if fence_fd >= 0 do linux.close(linux.Fd(fence_fd))
	if !kms.active || kms.fd < 0 do return false
	b := &kms.buffers[index]
	if kms.path == .Cpu {
		// the frame is in host memory (frame_render waited for it): into the dumb buffer
		if !kms.stage_coherent {
			vk.InvalidateMappedMemoryRanges(r.device, 1, &vk.MappedMemoryRange{sType = .MAPPED_MEMORY_RANGE, memory = b.stage_mem, size = vk.DeviceSize(vk.WHOLE_SIZE)})
		}
		row := int(kms.size.x * 4)
		if int(b.pitch) == row {
			copy(b.dumb_map[:row * int(kms.size.y)], b.stage_map[:row * int(kms.size.y)])
		} else {
			for y in 0 ..< int(kms.size.y) {
				copy(b.dumb_map[y * int(b.pitch):][:row], b.stage_map[y * row:][:row])
			}
		}
	}
	if kms.dry_run {
		// a pretend flip, "completed" one refresh later by kms_dispatch
		kms.queued, kms.commit_ns, kms.need_modeset = int(index), time_ns(), false
		return true
	}
	req := drm.drmModeAtomicAlloc()
	defer drm.drmModeAtomicFree(req)
	modeset := kms.need_modeset
	if modeset do add_modeset(req)

	set :: proc(req: ^drm.Atomic_Req, name: string, v: u64) {
		id, _ := find_prop(kms.plane, drm.OBJECT_PLANE, name)
		if id != 0 do drm.drmModeAtomicAddProperty(req, kms.plane, id, v)
	}
	w, h := u64(kms.size.x), u64(kms.size.y)
	set(req, "FB_ID", u64(b.fb))
	set(req, "CRTC_ID", u64(kms.crtc))
	set(req, "SRC_X", 0)
	set(req, "SRC_Y", 0)
	set(req, "SRC_W", w << 16)
	set(req, "SRC_H", h << 16)
	set(req, "CRTC_X", 0)
	set(req, "CRTC_Y", 0)
	set(req, "CRTC_W", w)
	set(req, "CRTC_H", h)
	if kms.in_fence && fence_fd >= 0 do set(req, "IN_FENCE_FD", u64(i64(fence_fd)))

	flags := u32(drm.MODE_PAGE_FLIP_EVENT) | (drm.MODE_ATOMIC_ALLOW_MODESET if modeset else drm.MODE_ATOMIC_NONBLOCK)
	rc := drm.drmModeAtomicCommit(c.int(kms.fd), req, flags, rawptr(uintptr(index)))
	if rc == -i32(linux.Errno.EINVAL) && kms.in_fence && fence_fd >= 0 {
		// the driver rejected the fence: fall back to waiting for the GPU on the CPU
		log.warn("KMS: the display rejected IN_FENCE_FD; waiting for frames on the CPU instead")
		kms.in_fence = false
		return false
	}
	if rc != 0 {
		log.errorf("KMS: %s commit failed: %v", "modeset" if modeset else "page flip", linux.Errno(-rc))
		if modeset && kms.path == .Link {
			// the display GPU took the buffers but cannot scan them out: copy on the CPU
			log.warn("KMS: the display GPU cannot scan out the shared buffers; copying frames on the CPU instead")
			kms.force_cpu, kms.rescan = true, true
		} else if modeset {
			kms.active = false // nothing more will work: stop trying every frame
		}
		return false
	}
	if modeset {
		log.infof("KMS: %s lit at %dx%d @ %.0f Hz (%v)", kms.name, kms.size.x, kms.size.y, kms.refresh, kms.path)
		kms.need_modeset = false
		blank_others() // e.g. the laptop panel, while a monitor is plugged in
	}
	kms.queued = int(index)
	return true
}

// Reads page-flip events (the queued buffer is now on screen) and hotplug events.
kms_dispatch :: proc() {
	if kms.monitor != nil {
		pfd := [1]linux.Poll_Fd{{fd = kms_hotplug_fd(), events = {.IN}}}
		if n, _ := linux.poll(pfd[:], 0); n > 0 {
			for {
				dev := li.udev_monitor_receive_device(kms.monitor)
				if dev == nil do break
				log.infof("udev: %s %s: looking at the monitors again", li.udev_device_get_action(dev), li.udev_device_get_sysname(dev))
				li.udev_device_unref(dev)
				kms.rescan = true
				kms.recheck_ns = time_ns() + 1_500_000_000
			}
		}
	}
	if kms.fd < 0 do return
	if kms.dry_run {
		if kms.queued >= 0 && f64(time_ns() - kms.commit_ns) >= 1e9 / max(kms.refresh, 1) {
			kms.front, kms.queued, kms.last_flip_ns = kms.queued, -1, time_ns()
		}
		return
	}
	pfd := [1]linux.Poll_Fd{{fd = kms.fd, events = {.IN}}}
	if n, _ := linux.poll(pfd[:], 0); n <= 0 do return
	ctx := drm.Event_Context {
		version = 3,
		page_flip_handler2 = proc "c" (fd: c.int, sequence, tv_sec, tv_usec, crtc_id: c.uint, user_data: rawptr) {
			index := int(uintptr(user_data))
			if index == kms.queued {
				kms.front = index
				kms.queued = -1
			}
			kms.last_flip_ns = u64(tv_sec) * 1_000_000_000 + u64(tv_usec) * 1000
		},
	}
	drm.drmHandleEvent(c.int(kms.fd), &ctx)
}

kms_pause :: proc() {
	kms.active = false
}

kms_resume :: proc() {
	if len(kms.cards) == 0 do return
	kms.active = true
	kms.need_modeset = true // the other session may have changed anything
	kms.queued = -1         // a flip pending when we left will not be reported
	kms.front = -1
	kms.rescan = true       // and monitors may have come and gone meanwhile
	input.last_activity = time_ns()
}
