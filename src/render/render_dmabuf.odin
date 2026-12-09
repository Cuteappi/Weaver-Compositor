// GPU clients: their buffers are dma-bufs (GPU memory shared through an fd). We import
// each one as a Vulkan image and sample it directly, with no copy. Two orderings matter:
//
//   client renders  ──fence──▶  we sample     a commit is applied only once its buffer's
//                                             fence has signalled (comp_state.odin), so
//                                             frames never wait for a client
//   we sample       ──fence──▶  client reuses every submit also signals an exportable
//                                             semaphore; its sync_file goes to the
//                                             client's release point
//
// The image also changes owner each frame: it belongs to the "foreign" queue family (the
// client's GPU work) except while one of our command buffers samples it.
package render

import "core:log"
import "core:sys/linux"
import vk "vendor:vulkan"

// Odin's vendor:vulkan defines this as 2 (the generator dropped the `~` of `(~2U)`).
QUEUE_FAMILY_FOREIGN :: ~u32(2)

// DRM fourcc codes: the four characters, little-endian.
DRM_FORMAT_ARGB8888      :: 0x34325241 // 'AR24', B G R A bytes in memory
DRM_FORMAT_XRGB8888      :: 0x34325258 // 'XR24'
DRM_FORMAT_ABGR8888      :: 0x34324241 // 'AB24', R G B A
DRM_FORMAT_XBGR8888      :: 0x34324258 // 'XB24'
DRM_FORMAT_ARGB2101010   :: 0x30335241 // 'AR30', 10 bits per colour (HDR-capable apps, mpv)
DRM_FORMAT_XRGB2101010   :: 0x30335258 // 'XR30'
DRM_FORMAT_ABGR2101010   :: 0x30334241 // 'AB30'
DRM_FORMAT_XBGR2101010   :: 0x30334258 // 'XB30'
DRM_FORMAT_ABGR16161616F :: 0x48344241 // 'AB4H', half floats
DRM_FORMAT_XBGR16161616F :: 0x48344258 // 'XB4H'
DRM_FORMAT_ABGR16161616  :: 0x38344241 // 'AB48', 16-bit integers
DRM_FORMAT_XBGR16161616  :: 0x38344258 // 'XB48'
DRM_FORMAT_RGB565        :: 0x36314752 // 'RG16'
DRM_FORMAT_NV12          :: 0x3231564E // 'NV12', video: Y plane + interleaved UV plane, 4:2:0
DRM_FORMAT_NV21          :: 0x3132564E // 'NV21', the same with VU
DRM_FORMAT_P010          :: 0x30313050 // 'P010', NV12 with 10 bits in 16
DRM_FORMAT_YUV420        :: 0x32315559 // 'YU12', Y, U and V planes, 4:2:0
DRM_FORMAT_YVU420        :: 0x32315659 // 'YV12', Y, V and U planes
DRM_FORMAT_MOD_INVALID   :: 0x00ff_ffff_ffff_ffff

// How a DRM format is sampled.
Format_Desc :: struct {
	fourcc:       u32,
	format:       vk.Format,
	opaque:       bool, // X formats: the alpha bits are undefined, so alpha reads as 1
	decode_srgb:  bool, // no *_SRGB Vulkan format: the shader linearizes (Texture.decode_srgb)
	yuv:          bool, // converted to RGB by a pass of its own (see dmabuf_record_conversions)
	swap_chroma:  bool, // NV21: Cr comes before Cb in the chroma plane
	swap_planes:  bool, // YV12: the V plane comes before the U plane
}

@(private = "file")
FORMATS := [?]Format_Desc {
	{fourcc = DRM_FORMAT_ARGB8888, format = .B8G8R8A8_SRGB},
	{fourcc = DRM_FORMAT_XRGB8888, format = .B8G8R8A8_SRGB, opaque = true},
	{fourcc = DRM_FORMAT_ABGR8888, format = .R8G8B8A8_SRGB},
	{fourcc = DRM_FORMAT_XBGR8888, format = .R8G8B8A8_SRGB, opaque = true},
	{fourcc = DRM_FORMAT_ARGB2101010, format = .A2R10G10B10_UNORM_PACK32, decode_srgb = true},
	{fourcc = DRM_FORMAT_XRGB2101010, format = .A2R10G10B10_UNORM_PACK32, decode_srgb = true, opaque = true},
	{fourcc = DRM_FORMAT_ABGR2101010, format = .A2B10G10R10_UNORM_PACK32, decode_srgb = true},
	{fourcc = DRM_FORMAT_XBGR2101010, format = .A2B10G10R10_UNORM_PACK32, decode_srgb = true, opaque = true},
	{fourcc = DRM_FORMAT_ABGR16161616F, format = .R16G16B16A16_SFLOAT, decode_srgb = true},
	{fourcc = DRM_FORMAT_XBGR16161616F, format = .R16G16B16A16_SFLOAT, decode_srgb = true, opaque = true},
	{fourcc = DRM_FORMAT_ABGR16161616, format = .R16G16B16A16_UNORM, decode_srgb = true},
	{fourcc = DRM_FORMAT_XBGR16161616, format = .R16G16B16A16_UNORM, decode_srgb = true, opaque = true},
	{fourcc = DRM_FORMAT_RGB565, format = .R5G6B5_UNORM_PACK16, decode_srgb = true, opaque = true},
	{fourcc = DRM_FORMAT_NV12, format = .G8_B8R8_2PLANE_420_UNORM, yuv = true, opaque = true},
	{fourcc = DRM_FORMAT_NV21, format = .G8_B8R8_2PLANE_420_UNORM, yuv = true, opaque = true, swap_chroma = true},
	{fourcc = DRM_FORMAT_P010, format = .G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16, yuv = true, opaque = true},
	{fourcc = DRM_FORMAT_YUV420, format = .G8_B8_R8_3PLANE_420_UNORM, yuv = true, opaque = true},
	{fourcc = DRM_FORMAT_YVU420, format = .G8_B8_R8_3PLANE_420_UNORM, yuv = true, opaque = true, swap_planes = true},
}

format_desc :: proc(fourcc: u32) -> (Format_Desc, bool) {
	for d in FORMATS do if d.fourcc == fourcc do return d, true
	return {}, false
}

Dmabuf_Plane :: struct {
	fd:     i32,
	offset: u32,
	stride: u32,
}

Dmabuf_Attribs :: struct {
	width, height: i32,
	format:        u32,
	modifier:      u64,
	n_planes:      int,
	planes:        [4]Dmabuf_Plane,
}

// A (format, modifier) pair we can import.
Dmabuf_Format :: struct {
	fourcc:   u32,
	modifier: u64,
	planes:   u32, // memory planes: colour planes, plus metadata planes some modifiers add
	max_size: [2]u32,
	features: vk.FormatFeatureFlags,
	disjoint: bool, // planes may live in different dma-bufs
}

// A YUV buffer: the client's multi-planar image, sampled through a Y'CbCr conversion into
// the RGB image of the texture that holds it.
Yuv_Source :: struct {
	image: Image,
	set:   vk.DescriptorSet,
	conv:  int, // index into dmabuf.conversions
}

// One Y'CbCr conversion and everything built on it. The sampler is immutable (baked into
// the set layout), so each kind of video buffer gets its own pipeline.
@(private = "file")
Yuv_Conversion :: struct {
	format:     vk.Format,
	swap:       bool,
	model:      vk.SamplerYcbcrModelConversion,
	midpoint:   bool, // chroma sample position (else cosited)
	linear:     bool, // chroma filter
	conv:       vk.SamplerYcbcrConversion,
	sampler:    vk.Sampler,
	set_layout: vk.DescriptorSetLayout,
	layout:     vk.PipelineLayout,
	pipeline:   vk.Pipeline,
}

MAX_YUV :: 1024 // video buffers alive at once (descriptor pool sizing)

Dmabuf_State :: struct {
	supported:    bool, // dma-buf import works on this device
	ycbcr:        bool, // sampler Y'CbCr conversion is enabled (YUV video buffers)
	sync_fd:      bool, // semaphores can import/export sync_file fds
	formats:      [dynamic]Dmabuf_Format,
	conversions:  [dynamic]Yuv_Conversion,
	dirty_yuv:    [dynamic]Texture_Handle, // video buffers with new content to convert
	export_sem:   vk.Semaphore, // signalled by every submit, exported as a sync_file
	last_done_fd: i32,          // sync_file of the latest submit, -1 if none
	live:         int,          // imported textures alive (fences are exported only then)
	capture_mods: [dynamic]u64, // XRGB8888 modifiers a recorder's buffer may have: WC copies frames into it
}

dmabuf: Dmabuf_State = {last_done_fd = -1}

@(private = "file")
YUV_FRAG := #load("../../build/shaders/yuv.frag.spv")

@(private = "file")
DMABUF_EXTENSIONS := []cstring {
	vk.KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
	vk.EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
	vk.EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME,
	vk.EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
	vk.KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
}

// Appends the extensions dma-buf import needs, if the device has all of them.
dmabuf_device_extensions :: proc(exts: ^[dynamic]cstring) {
	for e in DMABUF_EXTENSIONS {
		if !device_has_extension(r.phys, string(e)) {
			log.warnf("GPU lacks %s: GPU clients fall back to shared memory", e)
			return
		}
	}
	append(exts, ..DMABUF_EXTENSIONS)
	dmabuf.supported = true
}

// Enables sampler Y'CbCr conversion (core since Vulkan 1.1) when the GPU has it.
dmabuf_device_features :: proc(f11: ^vk.PhysicalDeviceVulkan11Features) {
	have := vk.PhysicalDeviceVulkan11Features{sType = .PHYSICAL_DEVICE_VULKAN_1_1_FEATURES}
	q := vk.PhysicalDeviceFeatures2{sType = .PHYSICAL_DEVICE_FEATURES_2, pNext = &have}
	vk.GetPhysicalDeviceFeatures2(r.phys, &q)
	f11.samplerYcbcrConversion = have.samplerYcbcrConversion
	dmabuf.ycbcr = bool(have.samplerYcbcrConversion)
}

// After device creation: the (format, modifier) pairs we can import and sample.
dmabuf_init :: proc() {
	if !dmabuf.supported do return
	if !drm_open(r.render_node[1]) {
		dmabuf.supported = false
		return
	}
	for d in FORMATS {
		if d.yuv && !dmabuf.ycbcr do continue
		list := vk.DrmFormatModifierPropertiesListEXT{sType = .DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT}
		props := vk.FormatProperties2{sType = .FORMAT_PROPERTIES_2, pNext = &list}
		vk.GetPhysicalDeviceFormatProperties2(r.phys, d.format, &props)
		mods := make([]vk.DrmFormatModifierPropertiesEXT, list.drmFormatModifierCount, context.temp_allocator)
		list.pDrmFormatModifierProperties = raw_data(mods)
		vk.GetPhysicalDeviceFormatProperties2(r.phys, d.format, &props)
		for m in mods {
			feats := m.drmFormatModifierTilingFeatures
			if .SAMPLED_IMAGE not_in feats do continue
			if d.yuv && .MIDPOINT_CHROMA_SAMPLES not_in feats && .COSITED_CHROMA_SAMPLES not_in feats do continue
			size, ok := dmabuf_importable(d.format, m.drmFormatModifier, false)
			if !ok do continue
			disjoint := m.drmFormatModifierPlaneCount > 1 && .DISJOINT in feats
			if disjoint do _, disjoint = dmabuf_importable(d.format, m.drmFormatModifier, true)
			append(&dmabuf.formats, Dmabuf_Format{d.fourcc, m.drmFormatModifier, m.drmFormatModifierPlaneCount, size, feats, disjoint})
		}
	}
	if len(dmabuf.formats) == 0 {
		log.warn("no importable dma-buf formats: GPU clients fall back to shared memory")
		dmabuf.supported = false
		return
	}

	// sync_file interop: hand clients a fence for "done reading your buffer"
	info := vk.PhysicalDeviceExternalSemaphoreInfo{sType = .PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO, handleType = {.SYNC_FD}}
	props := vk.ExternalSemaphoreProperties{sType = .EXTERNAL_SEMAPHORE_PROPERTIES}
	vk.GetPhysicalDeviceExternalSemaphoreProperties(r.phys, &info, &props)
	dmabuf.sync_fd = props.externalSemaphoreFeatures >= {.IMPORTABLE, .EXPORTABLE}
	if dmabuf.sync_fd {
		export := vk.ExportSemaphoreCreateInfo{sType = .EXPORT_SEMAPHORE_CREATE_INFO, handleTypes = {.SYNC_FD}}
		vk_check(vk.CreateSemaphore(r.device, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO, pNext = &export}, nil, &dmabuf.export_sem), "export semaphore")
	} else {
		log.warn("GPU cannot export sync_file fences: no explicit sync for GPU clients")
	}
	capture_modifiers_init()
	fourccs := make(map[u32]bool, context.temp_allocator)
	for f in dmabuf.formats do fourccs[f.fourcc] = true
	log.infof("dma-buf: %d formats, %d format/modifier pairs (YUV video: %v), sync_file fences: %v", len(fourccs), len(dmabuf.formats), dmabuf.ycbcr, dmabuf.sync_fd)
}

@(private = "file")
dmabuf_importable :: proc(format: vk.Format, modifier: u64, disjoint: bool, usage: vk.ImageUsageFlags = {.SAMPLED}) -> (max_size: [2]u32, ok: bool) {
	mod_info := vk.PhysicalDeviceImageDrmFormatModifierInfoEXT {
		sType             = .PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
		drmFormatModifier = modifier,
		sharingMode       = .EXCLUSIVE,
	}
	ext_info := vk.PhysicalDeviceExternalImageFormatInfo {
		sType      = .PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
		pNext      = &mod_info,
		handleType = {.DMA_BUF_EXT},
	}
	info := vk.PhysicalDeviceImageFormatInfo2 {
		sType  = .PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
		pNext  = &ext_info,
		format = format,
		type   = .D2,
		tiling = .DRM_FORMAT_MODIFIER_EXT,
		usage  = usage,
		flags  = {.DISJOINT} if disjoint else {},
	}
	ext_props := vk.ExternalImageFormatProperties{sType = .EXTERNAL_IMAGE_FORMAT_PROPERTIES}
	props := vk.ImageFormatProperties2{sType = .IMAGE_FORMAT_PROPERTIES_2, pNext = &ext_props}
	if vk.GetPhysicalDeviceImageFormatProperties2(r.phys, &info, &props) != .SUCCESS do return
	if .IMPORTABLE not_in ext_props.externalMemoryProperties.externalMemoryFeatures do return
	e := props.imageFormatProperties.maxExtent
	return {e.width, e.height}, true
}

dmabuf_find_format :: proc(fourcc: u32, modifier: u64) -> ^Dmabuf_Format {
	for &f in dmabuf.formats {
		if f.fourcc == fourcc && f.modifier == modifier do return &f
	}
	return nil
}

dmabuf_shutdown :: proc() {
	for c in dmabuf.conversions {
		vk.DestroyPipeline(r.device, c.pipeline, nil)
		vk.DestroyPipelineLayout(r.device, c.layout, nil)
		vk.DestroyDescriptorSetLayout(r.device, c.set_layout, nil)
		vk.DestroySampler(r.device, c.sampler, nil)
		vk.DestroySamplerYcbcrConversion(r.device, c.conv, nil)
	}
	delete(dmabuf.conversions)
	delete(dmabuf.capture_mods)
	if capture_pool != 0 do vk.DestroyCommandPool(r.device, capture_pool, nil)
	delete(capture_cmds)
	capture_pool, capture_cmds = 0, nil
	delete(dmabuf.dirty_yuv)
	if dmabuf.export_sem != 0 do vk.DestroySemaphore(r.device, dmabuf.export_sem, nil)
	if dmabuf.last_done_fd >= 0 do linux.close(linux.Fd(dmabuf.last_done_fd))
	delete(dmabuf.formats)
	drm_close()
}

// Do the planes live in more than one dma-buf? (Separate fds for the same buffer are
// common; what counts is the underlying file.)
@(private = "file")
planes_disjoint :: proc(planes: []Dmabuf_Plane) -> bool {
	first: linux.Stat
	if linux.fstat(linux.Fd(planes[0].fd), &first) != .NONE do return true
	for p in planes[1:] {
		st: linux.Stat
		if linux.fstat(linux.Fd(p.fd), &st) != .NONE || st.ino != first.ino || st.dev != first.dev do return true
	}
	return false
}

// Imports the client's memory behind `img`: one allocation for the whole image, or one
// per memory plane when the planes are separate dma-bufs. Vulkan owns an imported fd,
// so it gets duplicates.
@(private = "file")
bind_client_memory :: proc(img: ^Image, planes: []Dmabuf_Plane, disjoint: bool) -> bool {
	import_plane :: proc(img: vk.Image, fd: i32, plane: int, disjoint: bool) -> (mem: vk.DeviceMemory, ok: bool) {
		fd_props := vk.MemoryFdPropertiesKHR{sType = .MEMORY_FD_PROPERTIES_KHR}
		if res := vk.GetMemoryFdPropertiesKHR(r.device, {.DMA_BUF_EXT}, fd, &fd_props); res != .SUCCESS {
			log.debugf("dma-buf plane %d: vkGetMemoryFdPropertiesKHR: %v", plane, res)
			return
		}
		plane_info := vk.ImagePlaneMemoryRequirementsInfo {
			sType       = .IMAGE_PLANE_MEMORY_REQUIREMENTS_INFO,
			planeAspect = PLANE_ASPECTS[plane],
		}
		req_info := vk.ImageMemoryRequirementsInfo2{sType = .IMAGE_MEMORY_REQUIREMENTS_INFO_2, image = img}
		if disjoint do req_info.pNext = &plane_info
		reqs := vk.MemoryRequirements2{sType = .MEMORY_REQUIREMENTS_2}
		vk.GetImageMemoryRequirements2(r.device, &req_info, &reqs)
		bits := reqs.memoryRequirements.memoryTypeBits & fd_props.memoryTypeBits
		if bits == 0 {
			log.debugf("dma-buf plane %d: no common memory type (image %x, fd %x)", plane, reqs.memoryRequirements.memoryTypeBits, fd_props.memoryTypeBits)
			return
		}
		mem_type: u32
		for bits & (1 << mem_type) == 0 do mem_type += 1
		dup, derr := dup_cloexec(linux.Fd(fd))
		if derr != .NONE do return
		import_info := vk.ImportMemoryFdInfoKHR{sType = .IMPORT_MEMORY_FD_INFO_KHR, handleType = {.DMA_BUF_EXT}, fd = i32(dup)}
		// a dedicated allocation is not allowed for a disjoint image's planes
		dedicated := vk.MemoryDedicatedAllocateInfo{sType = .MEMORY_DEDICATED_ALLOCATE_INFO, pNext = &import_info, image = img}
		alloc := vk.MemoryAllocateInfo {
			sType           = .MEMORY_ALLOCATE_INFO,
			pNext           = &import_info if disjoint else &dedicated,
			allocationSize  = reqs.memoryRequirements.size,
			memoryTypeIndex = mem_type,
		}
		if res := vk.AllocateMemory(r.device, &alloc, nil, &mem); res != .SUCCESS {
			size, _ := linux.lseek(linux.Fd(fd), 0, .END)
			log.debugf("dma-buf plane %d: import of %d bytes (dma-buf has %d): %v", plane, reqs.memoryRequirements.size, size, res)
			linux.close(dup) // a failed import leaves the fd with us
			return
		}
		return mem, true
	}

	if !disjoint {
		mem := import_plane(img.image, planes[0].fd, 0, false) or_return
		img.mem = mem
		return vk.BindImageMemory(r.device, img.image, mem, 0) == .SUCCESS
	}
	binds: [4]vk.BindImageMemoryInfo
	plane_binds: [4]vk.BindImagePlaneMemoryInfo
	for p, i in planes {
		mem, ok := import_plane(img.image, p.fd, i, true)
		if !ok do return false // what was imported is freed with the image
		if i == 0 do img.mem = mem
		else do img.plane_mem[i - 1] = mem
		plane_binds[i] = {sType = .BIND_IMAGE_PLANE_MEMORY_INFO, planeAspect = PLANE_ASPECTS[i]}
		binds[i] = {sType = .BIND_IMAGE_MEMORY_INFO, pNext = &plane_binds[i], image = img.image, memory = mem}
	}
	return vk.BindImageMemory2(r.device, u32(len(planes)), &binds[0]) == .SUCCESS
}

@(private = "file")
PLANE_ASPECTS := [4]vk.ImageAspectFlags{{.MEMORY_PLANE_0_EXT}, {.MEMORY_PLANE_1_EXT}, {.MEMORY_PLANE_2_EXT}, {.MEMORY_PLANE_3_EXT}}

// Imports a dma-buf as a sampled texture. The fds stay the caller's.
texture_import_dmabuf :: proc(a: Dmabuf_Attribs) -> (Texture_Handle, bool) {
	fail :: proc(a: Dmabuf_Attribs, why: string, loc := #caller_location) -> (Texture_Handle, bool) {
		log.debugf("dma-buf %dx%d format %x modifier %x (%d planes) not imported: %s", a.width, a.height, a.format, a.modifier, a.n_planes, why, location = loc)
		return {}, false
	}
	d, known := format_desc(a.format)
	if !known do return fail(a, "unknown format")
	f := dmabuf_find_format(a.format, a.modifier)
	if f == nil do return fail(a, "format/modifier pair not supported")
	if u32(a.width) > f.max_size.x || u32(a.height) > f.max_size.y do return fail(a, "too large")
	n := a.n_planes
	if n != int(f.planes) do return fail(a, "wrong number of planes for the modifier")
	if d.yuv && (a.width % 2 != 0 || a.height % 2 != 0) do return fail(a, "4:2:0 needs even sizes")
	planes := a.planes
	if d.swap_planes do planes[1], planes[2] = planes[2], planes[1]
	disjoint := n > 1 && planes_disjoint(planes[:n])
	if disjoint && !f.disjoint do return fail(a, "planes in separate dma-bufs, which this modifier cannot do")

	layouts: [4]vk.SubresourceLayout
	for i in 0 ..< n do layouts[i] = {offset = vk.DeviceSize(planes[i].offset), rowPitch = vk.DeviceSize(planes[i].stride)}
	mod_info := vk.ImageDrmFormatModifierExplicitCreateInfoEXT {
		sType                       = .IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
		drmFormatModifier           = a.modifier,
		drmFormatModifierPlaneCount = u32(n),
		pPlaneLayouts               = &layouts[0],
	}
	ext_info := vk.ExternalMemoryImageCreateInfo{sType = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO, pNext = &mod_info, handleTypes = {.DMA_BUF_EXT}}
	img: Image
	img.width, img.height, img.format = u32(a.width), u32(a.height), d.format
	if vk.CreateImage(r.device, &vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		pNext         = &ext_info,
		flags         = {.DISJOINT} if disjoint else {},
		imageType     = .D2,
		format        = d.format,
		extent        = {u32(a.width), u32(a.height), 1},
		mipLevels     = 1,
		arrayLayers   = 1,
		samples       = {._1},
		tiling        = .DRM_FORMAT_MODIFIER_EXT,
		usage         = {.SAMPLED},
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED, // required for external memory; see dmabuf_record_acquire
	}, nil, &img.image) != .SUCCESS {
		return fail(a, "vkCreateImage failed")
	}
	if !bind_client_memory(&img, planes[:n], disjoint) {
		image_destroy(img)
		return fail(a, "importing the memory failed")
	}
	if d.yuv do return import_yuv(img, d, f^)

	components := vk.ComponentMapping{a = .ONE} if d.opaque else {}
	if vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = img.image,
		viewType         = .D2,
		format           = d.format,
		components       = components,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}, nil, &img.view) != .SUCCESS {
		image_destroy(img)
		return {}, false
	}
	h := texture_from_image(img, d.opaque) // destroys img on failure
	t := texture_get(h)
	if t == nil do return {}, false
	t.client_buf = true
	t.initialized = true
	t.decode_srgb = d.decode_srgb
	dmabuf.live += 1
	return h, true
}

// A video buffer: a view through its Y'CbCr conversion, and an RGB image of our own that
// dmabuf_record_conversions fills whenever the client commits the buffer.
@(private = "file")
import_yuv :: proc(img: Image, d: Format_Desc, f: Dmabuf_Format) -> (Texture_Handle, bool) {
	img := img
	// Without the color-representation protocol the matrix is a guess: BT.709 for HD,
	// BT.601 below, limited range (what video decoders produce).
	model: vk.SamplerYcbcrModelConversion = .YCBCR_709 if img.height >= 720 else .YCBCR_601
	ci := yuv_conversion(d, f, model)
	if ci < 0 {
		image_destroy(img)
		return {}, false
	}
	c := &dmabuf.conversions[ci]
	conv_info := vk.SamplerYcbcrConversionInfo{sType = .SAMPLER_YCBCR_CONVERSION_INFO, conversion = c.conv}
	if vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		pNext            = &conv_info,
		image            = img.image,
		viewType         = .D2,
		format           = d.format,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}, nil, &img.view) != .SUCCESS {
		image_destroy(img)
		return {}, false
	}
	set: vk.DescriptorSet
	if vk.AllocateDescriptorSets(r.device, &vk.DescriptorSetAllocateInfo {
		sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
		descriptorPool     = r.desc_pool,
		descriptorSetCount = 1,
		pSetLayouts        = &c.set_layout,
	}, &set) != .SUCCESS {
		log.warn("out of video buffer descriptors")
		image_destroy(img)
		return {}, false
	}
	info := vk.DescriptorImageInfo{imageView = img.view, imageLayout = .SHADER_READ_ONLY_OPTIMAL}
	vk.UpdateDescriptorSets(r.device, 1, &vk.WriteDescriptorSet {
		sType           = .WRITE_DESCRIPTOR_SET,
		dstSet          = set,
		descriptorCount = 1,
		descriptorType  = .COMBINED_IMAGE_SAMPLER,
		pImageInfo      = &info,
	}, 0, nil)

	out, ok := image_try_create(img.width, img.height, .R8G8B8A8_SRGB, {.SAMPLED, .COLOR_ATTACHMENT}, {.COLOR})
	if !ok {
		vk.FreeDescriptorSets(r.device, r.desc_pool, 1, &set)
		image_destroy(img)
		return {}, false
	}
	h := texture_from_image(out, true)
	t := texture_get(h)
	if t == nil {
		vk.FreeDescriptorSets(r.device, r.desc_pool, 1, &set)
		image_destroy(img)
		return {}, false
	}
	t.yuv = new(Yuv_Source)
	t.yuv^ = {image = img, set = set, conv = ci}
	dmabuf.live += 1
	append(&dmabuf.dirty_yuv, h)
	return h, true
}

// The conversion (and pipeline) for a kind of video buffer, made on first use; -1 if the
// GPU cannot do it.
@(private = "file")
yuv_conversion :: proc(d: Format_Desc, f: Dmabuf_Format, model: vk.SamplerYcbcrModelConversion) -> int {
	midpoint := .MIDPOINT_CHROMA_SAMPLES in f.features
	linear := .SAMPLED_IMAGE_YCBCR_CONVERSION_LINEAR_FILTER in f.features
	for c, i in dmabuf.conversions {
		if c.format == d.format && c.swap == d.swap_chroma && c.model == model && c.midpoint == midpoint && c.linear == linear do return i
	}
	c := Yuv_Conversion{format = d.format, swap = d.swap_chroma, model = model, midpoint = midpoint, linear = linear}
	offset: vk.ChromaLocation = .MIDPOINT if midpoint else .COSITED_EVEN
	filter: vk.Filter = .LINEAR if linear else .NEAREST
	if vk.CreateSamplerYcbcrConversion(r.device, &vk.SamplerYcbcrConversionCreateInfo {
		sType         = .SAMPLER_YCBCR_CONVERSION_CREATE_INFO,
		format        = d.format,
		ycbcrModel    = model,
		ycbcrRange    = .ITU_NARROW,
		// the conversion reads Cr from R and Cb from B; NV21 stores them the other way round
		components    = {r = .B, b = .R} if d.swap_chroma else {},
		xChromaOffset = offset,
		yChromaOffset = offset,
		chromaFilter  = filter,
	}, nil, &c.conv) != .SUCCESS {
		return -1
	}
	conv_info := vk.SamplerYcbcrConversionInfo{sType = .SAMPLER_YCBCR_CONVERSION_INFO, conversion = c.conv}
	vk_check(vk.CreateSampler(r.device, &vk.SamplerCreateInfo {
		sType        = .SAMPLER_CREATE_INFO,
		pNext        = &conv_info,
		magFilter    = filter,
		minFilter    = filter,
		mipmapMode   = .NEAREST,
		addressModeU = .CLAMP_TO_EDGE,
		addressModeV = .CLAMP_TO_EDGE,
		addressModeW = .CLAMP_TO_EDGE,
	}, nil, &c.sampler), "video sampler")
	binding := vk.DescriptorSetLayoutBinding {
		binding            = 0,
		descriptorType     = .COMBINED_IMAGE_SAMPLER,
		descriptorCount    = 1,
		stageFlags         = {.FRAGMENT},
		pImmutableSamplers = &c.sampler,
	}
	vk_check(vk.CreateDescriptorSetLayout(r.device, &vk.DescriptorSetLayoutCreateInfo {
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		bindingCount = 1,
		pBindings    = &binding,
	}, nil, &c.set_layout), "video set layout")
	vk_check(vk.CreatePipelineLayout(r.device, &vk.PipelineLayoutCreateInfo {
		sType          = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount = 1,
		pSetLayouts    = &c.set_layout,
	}, nil, &c.layout), "video pipeline layout")
	c.pipeline = pipeline_create({vert = FULLSCREEN_VERT, frag = YUV_FRAG, color_format = .R8G8B8A8_SRGB, samples = ._1, layout = c.layout})
	append(&dmabuf.conversions, c)
	log.infof("video conversion %v %v (%s chroma, %s filter)", d.format, model, "midpoint" if midpoint else "cosited", "linear" if linear else "nearest")
	return len(dmabuf.conversions) - 1
}

// The client committed new content into a buffer: a video buffer needs converting again.
dmabuf_texture_changed :: proc(h: Texture_Handle) {
	t := texture_get(h)
	if t == nil || t.yuv == nil do return
	for x in dmabuf.dirty_yuv do if x == h do return
	append(&dmabuf.dirty_yuv, h)
}

yuv_source_release :: proc(t: ^Texture) {
	defer_destroy(t.yuv.image)
	defer_destroy(t.yuv.set)
	free(t.yuv)
	t.yuv = nil
	dmabuf.live -= 1
}

// Converts the video buffers that changed into their RGB images, at the start of a frame.
// Each client image is taken from the foreign queue family for the pass and given back.
@(private)
dmabuf_record_conversions :: proc(cmd: vk.CommandBuffer) {
	defer clear(&dmabuf.dirty_yuv)
	for h in dmabuf.dirty_yuv {
		t := texture_get(h)
		if t == nil || t.yuv == nil do continue
		y := t.yuv
		c := &dmabuf.conversions[y.conv]
		before := [2]vk.ImageMemoryBarrier2 {
			{
				sType               = .IMAGE_MEMORY_BARRIER_2,
				dstStageMask        = {.FRAGMENT_SHADER},
				dstAccessMask       = {.SHADER_SAMPLED_READ},
				oldLayout           = .GENERAL,
				newLayout           = .SHADER_READ_ONLY_OPTIMAL,
				srcQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
				dstQueueFamilyIndex = r.queue_family,
				image               = y.image.image,
				subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			},
			{
				// earlier frames may still sample the previous picture
				sType            = .IMAGE_MEMORY_BARRIER_2,
				srcStageMask     = {.FRAGMENT_SHADER},
				dstStageMask     = {.COLOR_ATTACHMENT_OUTPUT},
				dstAccessMask    = {.COLOR_ATTACHMENT_WRITE},
				oldLayout        = .UNDEFINED,
				newLayout        = .COLOR_ATTACHMENT_OPTIMAL,
				image            = t.image.image,
				subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			},
		}
		vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 2, pImageMemoryBarriers = &before[0]})

		attachment := vk.RenderingAttachmentInfo {
			sType       = .RENDERING_ATTACHMENT_INFO,
			imageView   = t.image.view,
			imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp      = .DONT_CARE,
			storeOp     = .STORE,
		}
		e := vk.Extent2D{t.image.width, t.image.height}
		vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
			sType = .RENDERING_INFO, renderArea = {extent = e}, layerCount = 1,
			colorAttachmentCount = 1, pColorAttachments = &attachment,
		})
		set_viewport(cmd, e)
		vk.CmdBindPipeline(cmd, .GRAPHICS, c.pipeline)
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, c.layout, 0, 1, &y.set, 0, nil)
		vk.CmdDraw(cmd, 3, 1, 0, 0)
		vk.CmdEndRendering(cmd)

		after := [2]vk.ImageMemoryBarrier2 {
			{
				sType               = .IMAGE_MEMORY_BARRIER_2,
				srcStageMask        = {.FRAGMENT_SHADER},
				srcAccessMask       = {.SHADER_SAMPLED_READ},
				oldLayout           = .SHADER_READ_ONLY_OPTIMAL,
				newLayout           = .GENERAL,
				srcQueueFamilyIndex = r.queue_family,
				dstQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
				image               = y.image.image,
				subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			},
			{
				sType            = .IMAGE_MEMORY_BARRIER_2,
				srcStageMask     = {.COLOR_ATTACHMENT_OUTPUT},
				srcAccessMask    = {.COLOR_ATTACHMENT_WRITE},
				dstStageMask     = {.FRAGMENT_SHADER},
				dstAccessMask    = {.SHADER_SAMPLED_READ},
				oldLayout        = .COLOR_ATTACHMENT_OPTIMAL,
				newLayout        = .SHADER_READ_ONLY_OPTIMAL,
				image            = t.image.image,
				subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			},
		}
		vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 2, pImageMemoryBarriers = &after[0]})
		t.initialized = true
	}
}

// A sync_file that signals when every frame submitted so far is done (caller owns it),
// or -1 if no frame is in flight.
renderer_done_fence :: proc() -> i32 {
	if dmabuf.last_done_fd < 0 do return -1
	fd, err := dup_cloexec(linux.Fd(dmabuf.last_done_fd))
	return i32(fd) if err == .NONE else -1
}

@(private)
dmabuf_exports_fence :: proc() -> bool {
	return dmabuf.sync_fd && dmabuf.live > 0
}

// After the submit that signalled export_sem: keep its sync_file as "the latest frame".
@(private)
dmabuf_after_submit :: proc() {
	if !dmabuf_exports_fence() do return
	fd: i32 = -1
	if vk.GetSemaphoreFdKHR(r.device, &vk.SemaphoreGetFdInfoKHR {
		sType      = .SEMAPHORE_GET_FD_INFO_KHR,
		semaphore  = dmabuf.export_sem,
		handleType = {.SYNC_FD},
	}, &fd) != .SUCCESS {
		fd = -1
	}
	if dmabuf.last_done_fd >= 0 do linux.close(linux.Fd(dmabuf.last_done_fd))
	dmabuf.last_done_fd = fd
}

// The client's images used this frame, each once.
@(private = "file")
foreign_in :: proc(draws: []Draw, out: ^[dynamic]^Texture) {
	for d in draws {
		t := texture_get(d.texture)
		if t == nil || !t.client_buf do continue
		found := false
		for x in out do if x == t { found = true; break }
		if !found do append(out, t)
	}
}

// Takes the client images this frame samples from the foreign queue family, and gives them
// back at the end. The client's pixels are kept: an acquire from the foreign queue family
// in GENERAL (the layout shared images live in outside our command buffers) preserves
// contents, unlike a transition from UNDEFINED.
@(private)
dmabuf_record_acquire :: proc(cmd: vk.CommandBuffer, lists: ..[]Draw) -> [dynamic]^Texture {
	used := make([dynamic]^Texture, context.temp_allocator)
	for l in lists do foreign_in(l, &used)
	if len(used) == 0 do return used
	barriers := make([]vk.ImageMemoryBarrier2, len(used), context.temp_allocator)
	for t, i in used {
		barriers[i] = {
			sType               = .IMAGE_MEMORY_BARRIER_2,
			dstStageMask        = {.FRAGMENT_SHADER},
			dstAccessMask       = {.SHADER_SAMPLED_READ},
			oldLayout           = .GENERAL,
			newLayout           = .SHADER_READ_ONLY_OPTIMAL,
			srcQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
			dstQueueFamilyIndex = r.queue_family,
			image               = t.image.image,
			subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = u32(len(barriers)),
		pImageMemoryBarriers    = raw_data(barriers),
	})
	return used
}

@(private)
dmabuf_record_release :: proc(cmd: vk.CommandBuffer, used: []^Texture) {
	if len(used) == 0 do return
	barriers := make([]vk.ImageMemoryBarrier2, len(used), context.temp_allocator)
	for t, i in used {
		barriers[i] = {
			sType               = .IMAGE_MEMORY_BARRIER_2,
			srcStageMask        = {.FRAGMENT_SHADER},
			srcAccessMask       = {.SHADER_SAMPLED_READ},
			oldLayout           = .SHADER_READ_ONLY_OPTIMAL,
			newLayout           = .GENERAL,
			srcQueueFamilyIndex = r.queue_family,
			dstQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
			image               = t.image.image,
			subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = u32(len(barriers)),
		pImageMemoryBarriers    = raw_data(barriers),
	})
}

// GPU timeline: the last value the GPU finished, and the last value submitted.
renderer_progress :: proc() -> (completed, submitted: u64) {
	vk.GetSemaphoreCounterValue(r.device, r.timeline, &completed)
	return completed, r.submitted
}

// ---------------------------------------------------------------------------- capture into dma-bufs
// A recorder (the screen-cast portal) can bring buffers in GPU memory for the frames it
// wants (wayland/comp_image_copy.odin). WC copies each frame into one on the GPU, and it
// goes on to the recorder (PipeWire, OBS, its encoder) without ever touching the CPU. The
// buffers are XRGB8888 with one of the modifiers below: those WC can both copy into and,
// since the buffer is an ordinary wl_buffer too, import for sampling.

@(private = "file")
capture_modifiers_init :: proc() {
	list := vk.DrmFormatModifierPropertiesListEXT{sType = .DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT}
	props := vk.FormatProperties2{sType = .FORMAT_PROPERTIES_2, pNext = &list}
	vk.GetPhysicalDeviceFormatProperties2(r.phys, .B8G8R8A8_SRGB, &props)
	mods := make([]vk.DrmFormatModifierPropertiesEXT, list.drmFormatModifierCount, context.temp_allocator)
	list.pDrmFormatModifierProperties = raw_data(mods)
	vk.GetPhysicalDeviceFormatProperties2(r.phys, .B8G8R8A8_SRGB, &props)
	for m in mods {
		if .TRANSFER_DST not_in m.drmFormatModifierTilingFeatures || m.drmFormatModifierPlaneCount != 1 do continue
		if dmabuf_find_format(DRM_FORMAT_XRGB8888, m.drmFormatModifier) == nil do continue
		if _, ok := dmabuf_importable(.B8G8R8A8_SRGB, m.drmFormatModifier, false, {.TRANSFER_DST}); !ok do continue
		append(&dmabuf.capture_mods, m.drmFormatModifier)
	}
	log.infof("dma-buf capture: %d XRGB8888 modifiers recorders can use", len(dmabuf.capture_mods))
}

// The modifiers a recorder's dma-buf may have (none: recorders get shared memory only).
dmabuf_capture_modifiers :: proc() -> []u64 {
	return dmabuf.capture_mods[:]
}

// Imports a recorder's XRGB8888 dma-buf as an image to copy frames into. The fds stay the
// caller's.
image_import_dmabuf_target :: proc(a: Dmabuf_Attribs) -> (img: Image, ok: bool) {
	if a.format != DRM_FORMAT_XRGB8888 || a.n_planes != 1 do return
	found := false
	for m in dmabuf.capture_mods do if m == a.modifier do found = true
	if !found do return
	layout := vk.SubresourceLayout{offset = vk.DeviceSize(a.planes[0].offset), rowPitch = vk.DeviceSize(a.planes[0].stride)}
	mod_info := vk.ImageDrmFormatModifierExplicitCreateInfoEXT {
		sType                       = .IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
		drmFormatModifier           = a.modifier,
		drmFormatModifierPlaneCount = 1,
		pPlaneLayouts               = &layout,
	}
	ext_info := vk.ExternalMemoryImageCreateInfo{sType = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO, pNext = &mod_info, handleTypes = {.DMA_BUF_EXT}}
	img.width, img.height, img.format = u32(a.width), u32(a.height), .B8G8R8A8_SRGB
	if vk.CreateImage(r.device, &vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		pNext         = &ext_info,
		imageType     = .D2,
		format        = .B8G8R8A8_SRGB,
		extent        = {u32(a.width), u32(a.height), 1},
		mipLevels     = 1,
		arrayLayers   = 1,
		samples       = {._1},
		tiling        = .DRM_FORMAT_MODIFIER_EXT,
		usage         = {.TRANSFER_DST},
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}, nil, &img.image) != .SUCCESS {
		return {}, false
	}
	planes := a.planes
	if !bind_client_memory(&img, planes[:1], false) {
		image_destroy(img)
		return {}, false
	}
	return img, true
}

// Records a copy of `src` (in TRANSFER_SRC_OPTIMAL) into a recorder's dma-buf image `dst`,
// `size` pixels from the top left. The image comes from the recorder's side (the foreign
// queue family) and goes back to it; its old contents are not needed (UNDEFINED).
dmabuf_record_capture :: proc(cmd: vk.CommandBuffer, src, dst: vk.Image, size: [2]u32) {
	sub := vk.ImageSubresourceRange{aspectMask = {.COLOR}, levelCount = 1, layerCount = 1}
	acquire := vk.ImageMemoryBarrier2 {
		sType = .IMAGE_MEMORY_BARRIER_2,
		srcStageMask = {.TOP_OF_PIPE}, dstStageMask = {.COPY}, dstAccessMask = {.TRANSFER_WRITE},
		oldLayout = .UNDEFINED, newLayout = .TRANSFER_DST_OPTIMAL,
		srcQueueFamilyIndex = QUEUE_FAMILY_FOREIGN, dstQueueFamilyIndex = r.queue_family,
		image = dst, subresourceRange = sub,
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 1, pImageMemoryBarriers = &acquire})
	layers := vk.ImageSubresourceLayers{aspectMask = {.COLOR}, layerCount = 1}
	region := vk.ImageCopy{srcSubresource = layers, dstSubresource = layers, extent = {size.x, size.y, 1}}
	vk.CmdCopyImage(cmd, src, .TRANSFER_SRC_OPTIMAL, dst, .TRANSFER_DST_OPTIMAL, 1, &region)
	release := vk.ImageMemoryBarrier2 {
		sType = .IMAGE_MEMORY_BARRIER_2,
		srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE}, dstStageMask = {.BOTTOM_OF_PIPE},
		oldLayout = .TRANSFER_DST_OPTIMAL, newLayout = .GENERAL,
		srcQueueFamilyIndex = r.queue_family, dstQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
		image = dst, subresourceRange = sub,
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 1, pImageMemoryBarriers = &release})
}

// A copy into a recorder's dma-buf made at once, between frames, from a picture WC keeps
// on the GPU (the newest frame): a submission of its own, so a recorder asking for a
// frame is not kept waiting for the next one to be drawn.
@(private = "file")
Capture_Submit :: struct {
	cmd:     vk.CommandBuffer,
	done_at: u64,
}

@(private = "file")
capture_pool: vk.CommandPool

@(private = "file")
capture_cmds: [dynamic]Capture_Submit

// Copies `src` (in TRANSFER_SRC_OPTIMAL, written by earlier submissions) into `dst` now.
// Returns the GPU timeline value at which the copy is done. Only between frames, never
// while one is being recorded.
dmabuf_submit_capture :: proc(src, dst: vk.Image, size: [2]u32) -> (done_at: u64, ok: bool) {
	if capture_pool == 0 {
		info := vk.CommandPoolCreateInfo{sType = .COMMAND_POOL_CREATE_INFO, flags = {.RESET_COMMAND_BUFFER}, queueFamilyIndex = r.queue_family}
		if vk.CreateCommandPool(r.device, &info, nil, &capture_pool) != .SUCCESS do return
	}
	completed, _ := renderer_progress()
	c: ^Capture_Submit
	for &x in capture_cmds do if x.done_at <= completed { c = &x; break }
	if c == nil {
		cmd: vk.CommandBuffer
		info := vk.CommandBufferAllocateInfo{sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = capture_pool, level = .PRIMARY, commandBufferCount = 1}
		if vk.AllocateCommandBuffers(r.device, &info, &cmd) != .SUCCESS do return
		append(&capture_cmds, Capture_Submit{cmd = cmd})
		c = &capture_cmds[len(capture_cmds) - 1]
	}
	vk.ResetCommandBuffer(c.cmd, {})
	vk.BeginCommandBuffer(c.cmd, &vk.CommandBufferBeginInfo{sType = .COMMAND_BUFFER_BEGIN_INFO, flags = {.ONE_TIME_SUBMIT}})
	// the frame that wrote `src` was submitted earlier on this queue: wait for its writes
	vk.CmdPipelineBarrier2(c.cmd, &vk.DependencyInfo {
		sType = .DEPENDENCY_INFO, memoryBarrierCount = 1,
		pMemoryBarriers = &vk.MemoryBarrier2 {
			sType = .MEMORY_BARRIER_2, srcStageMask = {.ALL_COMMANDS}, srcAccessMask = {.MEMORY_WRITE},
			dstStageMask = {.COPY}, dstAccessMask = {.TRANSFER_READ},
		},
	})
	dmabuf_record_capture(c.cmd, src, dst, size)
	vk.EndCommandBuffer(c.cmd)
	r.submitted += 1
	c.done_at = r.submitted
	cmd_info := vk.CommandBufferSubmitInfo{sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = c.cmd}
	signal := vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = r.timeline, value = r.submitted, stageMask = {.ALL_COMMANDS}}
	submit := vk.SubmitInfo2 {
		sType = .SUBMIT_INFO_2, commandBufferInfoCount = 1, pCommandBufferInfos = &cmd_info,
		signalSemaphoreInfoCount = 1, pSignalSemaphoreInfos = &signal,
	}
	if vk.QueueSubmit2(r.queue, 1, &submit, 0) != .SUCCESS {
		log.warn("capture: submitting a copy failed")
		return
	}
	return c.done_at, true
}
