// Setting up an output on a card: the connector, mode, CRTC and plane, and the buffers for
// the path frames take to it (Direct scanout, Link or Cpu copies across GPUs).
package render

import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import vk "vendor:vulkan"
import "core:fmt"
import "core:c"
import "core:slice"
import "core:sys/linux"
import drm "packages:bindings/libdrm"
import li "packages:bindings/libinput"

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
@(private)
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
@(private)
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
@(private)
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
