// Vulkan renderer core: instance, device selection, swapchain, frames in flight,
// deferred destruction and screenshots.
package render

import "wc:base"

import "base:runtime"
import "core:dynlib"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:thread"
import sdl "vendor:sdl3"
import stbi "vendor:stb/image"
import vk "vendor:vulkan"

MAX_FRAMES  :: 2
MSAA_DEFAULT :: 2 // samples per pixel for the 3D scene; WC_MSAA=1|2|4|8 overrides
DEPTH_FORMAT :: vk.Format.D32_SFLOAT
COLOR_FORMAT :: vk.Format.B8G8R8A8_SRGB

Image :: struct {
	image:     vk.Image,
	mem:       vk.DeviceMemory,
	plane_mem: [3]vk.DeviceMemory, // memory planes 1..3 of a disjoint client image
	view:      vk.ImageView,
	width:     u32,
	height:    u32,
	format:    vk.Format,
}

Deletion :: union {
	Buffer,
	Image,
	vk.DescriptorSet,
}

Pending_Deletion :: struct {
	resource:   Deletion,
	after:      u64, // free once the GPU timeline reaches this value
}

Pending_Upload :: struct {
	tex:        Texture_Handle,
	offset:     int,
	row_pixels: u32,
	width:      u32,
	height:     u32,
}

Frame :: struct {
	cmd_pool:        vk.CommandPool,
	cmd:             vk.CommandBuffer,
	image_available: vk.Semaphore,
	fence:           vk.Fence,
	staging:         Buffer,
	staging_used:    int,
	uploads:         [dynamic]Pending_Upload,
	ubo:             Buffer,
	frame_set:       vk.DescriptorSet,
}

Renderer :: struct {
	vulkan_lib:       dynlib.Library, // libvulkan, opened by load_vulkan_library
	window:           ^sdl.Window,
	instance:         vk.Instance,
	messenger:        vk.DebugUtilsMessengerEXT,
	surface:          vk.SurfaceKHR,
	phys:             vk.PhysicalDevice,
	device:           vk.Device,
	queue:            vk.Queue,
	queue_family:     u32,
	device_name:      string,
	render_node:      [2]i64, // DRM major/minor, for dmabuf feedback later
	primary_node:     [2]i64, // the same GPU's /dev/dri/cardN (KMS), 0 if it has none
	kms:              bool,   // driving a display ourselves (kms.odin), no window or swapchain
	mem_props:        vk.PhysicalDeviceMemoryProperties,
	max_anisotropy:   f32,

	swapchain:        vk.SwapchainKHR,
	swap_extent:      vk.Extent2D,
	swap_images:      [dynamic]vk.Image,
	swap_views:       [dynamic]vk.ImageView,
	render_finished:  [dynamic]vk.Semaphore,
	swapchain_dirty:  bool,
	targets:          Targets,

	frames:           [MAX_FRAMES]Frame,
	// GPU progress: every submit signals `timeline` with an increasing value.
	timeline:         vk.Semaphore,
	submitted:        u64, // value signalled by the most recent submit
	deletions:        [dynamic]Pending_Deletion,
	frame_slot:       int,
	frame_number:     u64,
	image_index:      u32,

	desc_pool:        vk.DescriptorPool,
	frame_set_layout: vk.DescriptorSetLayout,
	tex_set_layout:   vk.DescriptorSetLayout,
	pipeline_layout:  vk.PipelineLayout,
	mesh_pipeline:    vk.Pipeline,
	scene_1x:         [3]vk.Pipeline, // mesh, additive, screen without MSAA (docked: the screen fills the view)
	no_msaa:          bool,           // this frame: draw the scene without MSAA
	depth_pipeline:   vk.Pipeline, // the depth pre-pass: depth only, no fragment shader
	additive_pipeline: vk.Pipeline,
	refl_pipeline:     vk.Pipeline, // reflection pass: a third of the resolution, no MSAA
	refl_additive_pipeline: vk.Pipeline,
	overlay_pipeline: vk.Pipeline,
	bloom_down_pipeline: vk.Pipeline,
	bloom_up_pipeline:   vk.Pipeline,
	post_pipeline:    vk.Pipeline,
	resolve_pipeline: vk.Pipeline, // tonemap-aware MSAA resolve (shaders/resolve.slang)
	fxaa_pipeline:    vk.Pipeline, // FXAA on the finished scene (shaders/fxaa.slang)
	screen_pipeline:  vk.Pipeline, // the workspaces' screens in the scene (Blend.Screen)
	msaa:             vk.SampleCountFlag, // scene samples per pixel (._1: no MSAA)
	fxaa:             bool,               // WC_AA=off turns FXAA off
	post_set_layout:  vk.DescriptorSetLayout,
	post_layout:      vk.PipelineLayout,
	samplers:         [3]vk.Sampler, // 0 = linear/anisotropic, 1 = nearest (1:1 focus pose), 2 = linear, repeating (noise)
	noise:            Image,         // the value-noise lattice, 3D (noise_texture_create)

	textures:         [dynamic]Texture,
	texture_free:     [dynamic]u32,
	white:            Texture_Handle,

	screenshot_path:  string,
	screenshot_capture: bool, // hand the next frame's pixels to shot_captured (screenshot.odin)
	screenshot_threads: [dynamic]^thread.Thread,
}

r: Renderer

// Anti-aliasing settings: the most MSAA samples the GPU allows up to WC_MSAA (default 2:
// 4x cost about 4 ms a frame in the booth for little visible gain over 2x with FXAA),
// and FXAA unless WC_AA=off.
@(private = "file")
choose_antialiasing :: proc(limits: vk.PhysicalDeviceLimits) {
	want := MSAA_DEFAULT
	if v, ok := strconv.parse_int(os.get_env("WC_MSAA", context.temp_allocator)); ok do want = v
	allowed := limits.framebufferColorSampleCounts & limits.framebufferDepthSampleCounts
	r.msaa = ._1
	for s in ([]vk.SampleCountFlag{._8, ._4, ._2}) {
		if int(1 << u32(s)) <= want && s in allowed {
			r.msaa = s
			break
		}
	}
	aa := os.get_env("WC_AA", context.temp_allocator)
	r.fxaa = aa != "off" && aa != "none"
	log.infof("anti-aliasing: %dx MSAA (tonemap-aware resolve), FXAA %s", 1 << u32(r.msaa), "on" if r.fxaa else "off")
}

vk_check :: proc(res: vk.Result, what: string, loc := #caller_location) {
	if res != .SUCCESS {
		log.panicf("%s failed: %v", what, res, location = loc)
	}
}

// ---------------------------------------------------------------------------- init

@(private = "file")
debug_callback :: proc "system" (
	severity: vk.DebugUtilsMessageSeverityFlagsEXT,
	types: vk.DebugUtilsMessageTypeFlagsEXT,
	data: ^vk.DebugUtilsMessengerCallbackDataEXT,
	user: rawptr,
) -> b32 {
	context = base.g_context
	if .ERROR in severity {
		log.errorf("[vulkan] %s", data.pMessage)
	} else if .WARNING in severity {
		log.warnf("[vulkan] %s", data.pMessage)
	}
	return false
}

// Opens the Vulkan loader ourselves (rather than through SDL) and hands its one exported
// entry point, vkGetInstanceProcAddr, to the vendor:vulkan bindings.
@(private = "file")
load_vulkan_library :: proc() -> bool {
	for name in ([]string{"libvulkan.so.1", "libvulkan.so"}) {
		lib, ok := dynlib.load_library(name)
		if !ok do continue
		if gipa, found := dynlib.symbol_address(lib, "vkGetInstanceProcAddr"); found {
			r.vulkan_lib = lib
			vk.load_proc_addresses_global(gipa)
			return true
		}
		dynlib.unload_library(lib)
	}
	return false
}

Native_Window :: struct {
	wayland:    bool,
	display:    rawptr, // wl_display* or X11 Display*
	surface:    rawptr, // wl_surface*
	x11_window: u64,
}

// The host window's native handles, from SDL's window properties.
@(private = "file")
native_window :: proc(window: ^sdl.Window) -> Native_Window {
	props := sdl.GetWindowProperties(window)
	if d := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_DISPLAY_POINTER, nil); d != nil {
		return {wayland = true, display = d, surface = sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_SURFACE_POINTER, nil)}
	}
	if d := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil); d != nil {
		return {display = d, x11_window = u64(sdl.GetNumberProperty(props, sdl.PROP_WINDOW_X11_WINDOW_NUMBER, 0))}
	}
	log.panic("host window is neither Wayland nor X11")
}

@(private = "file")
has_layer :: proc(name: string) -> bool {
	count: u32
	vk.EnumerateInstanceLayerProperties(&count, nil)
	layers := make([]vk.LayerProperties, count, context.temp_allocator)
	vk.EnumerateInstanceLayerProperties(&count, raw_data(layers))
	for &l in layers {
		if string(cstring(&l.layerName[0])) == name do return true
	}
	return false
}

device_has_extension :: proc(phys: vk.PhysicalDevice, name: string) -> bool {
	count: u32
	vk.EnumerateDeviceExtensionProperties(phys, nil, &count, nil)
	exts := make([]vk.ExtensionProperties, count, context.temp_allocator)
	vk.EnumerateDeviceExtensionProperties(phys, nil, &count, raw_data(exts))
	for &e in exts {
		if string(cstring(&e.extensionName[0])) == name do return true
	}
	return false
}

// The render GPU follows the same convention as the user's Hyprland setup:
// WC_DRM_DEVICES (or AQ_DRM_DEVICES) is a colon-separated list of DRM nodes and the
// first entry is the GPU we render on.
@(private = "file")
preferred_drm_device :: proc() -> (major, minor: i64, path: string, ok: bool) {
	list := os.get_env("WC_DRM_DEVICES", context.temp_allocator)
	if list == "" do list = os.get_env("AQ_DRM_DEVICES", context.temp_allocator)
	if list == "" do return
	first := strings.split(list, ":", context.temp_allocator)[0]
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(first, context.temp_allocator), &st) != .OK {
		log.warnf("cannot stat DRM device %s", first)
		return
	}
	dev := u64(st.st_rdev)
	major = i64(((dev >> 8) & 0xfff) | ((dev >> 32) & ~u64(0xfff)))
	minor = i64((dev & 0xff) | ((dev >> 12) & ~u64(0xff)))
	return major, minor, first, true
}

@(private = "file")
pick_physical_device :: proc() {
	count: u32
	vk.EnumeratePhysicalDevices(r.instance, &count, nil)
	devices := make([]vk.PhysicalDevice, count, context.temp_allocator)
	vk.EnumeratePhysicalDevices(r.instance, &count, raw_data(devices))

	want_major, want_minor, want_path, want := preferred_drm_device()

	best: vk.PhysicalDevice
	best_score := -1
	best_family: u32
	for phys in devices {
		props: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(phys, &props)
		if props.apiVersion < vk.API_VERSION_1_3 do continue
		if !r.kms && !device_has_extension(phys, vk.KHR_SWAPCHAIN_EXTENSION_NAME) do continue

		family, found := find_queue_family(phys)
		if !found do continue

		score := 1
		if props.deviceType == .DISCRETE_GPU do score += 10
		if want && device_has_extension(phys, vk.EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME) {
			drm := vk.PhysicalDeviceDrmPropertiesEXT{sType = .PHYSICAL_DEVICE_DRM_PROPERTIES_EXT}
			p2 := vk.PhysicalDeviceProperties2{sType = .PHYSICAL_DEVICE_PROPERTIES_2, pNext = &drm}
			vk.GetPhysicalDeviceProperties2(phys, &p2)
			if (drm.hasPrimary && drm.primaryMajor == want_major && drm.primaryMinor == want_minor) ||
			   (drm.hasRender && drm.renderMajor == want_major && drm.renderMinor == want_minor) {
				score += 1000
			}
		}
		if score > best_score {
			best, best_score, best_family = phys, score, family
		}
	}
	if best == nil do log.panic("no Vulkan 1.3 GPU with graphics+present support")

	r.phys = best
	r.queue_family = best_family
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(best, &props)
	r.device_name = strings.clone(string(cstring(&props.deviceName[0])))
	r.max_anisotropy = props.limits.maxSamplerAnisotropy
	choose_antialiasing(props.limits)
	vk.GetPhysicalDeviceMemoryProperties(best, &r.mem_props)

	if device_has_extension(best, vk.EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME) {
		drm := vk.PhysicalDeviceDrmPropertiesEXT{sType = .PHYSICAL_DEVICE_DRM_PROPERTIES_EXT}
		p2 := vk.PhysicalDeviceProperties2{sType = .PHYSICAL_DEVICE_PROPERTIES_2, pNext = &drm}
		vk.GetPhysicalDeviceProperties2(best, &p2)
		r.render_node = {drm.renderMajor, drm.renderMinor}
		if drm.hasPrimary do r.primary_node = {drm.primaryMajor, drm.primaryMinor}
	}
	if want && best_score < 1000 {
		log.warnf("no Vulkan device matches %s; using %s", want_path, r.device_name)
	}
	log.infof("render GPU: %s (render node %d:%d)", r.device_name, r.render_node[0], r.render_node[1])
}

@(private = "file")
find_queue_family :: proc(phys: vk.PhysicalDevice) -> (u32, bool) {
	count: u32
	vk.GetPhysicalDeviceQueueFamilyProperties(phys, &count, nil)
	families := make([]vk.QueueFamilyProperties, count, context.temp_allocator)
	vk.GetPhysicalDeviceQueueFamilyProperties(phys, &count, raw_data(families))
	for f, i in families {
		if .GRAPHICS not_in f.queueFlags do continue
		if r.kms do return u32(i), true // no window to present to: KMS shows our images
		present: b32
		vk.GetPhysicalDeviceSurfaceSupportKHR(phys, u32(i), r.surface, &present)
		if present do return u32(i), true
	}
	return 0, false
}

// window == nil: no host compositor; we drive the display ourselves (KMS, kms.odin).
renderer_init :: proc(window: ^sdl.Window) -> bool {
	r.window = window
	r.kms = window == nil
	if !load_vulkan_library() do log.panic("Vulkan is not installed (libvulkan.so.1 not found)")

	// Instance. The window system surface is created by us from the host window's native
	// handles (Wayland or X11), so only the matching surface extension is needed.
	native: Native_Window
	extensions := make([dynamic]cstring, context.temp_allocator)
	if !r.kms {
		native = native_window(window)
		append(&extensions, vk.KHR_SURFACE_EXTENSION_NAME)
		append(&extensions, vk.KHR_WAYLAND_SURFACE_EXTENSION_NAME if native.wayland else vk.KHR_XLIB_SURFACE_EXTENSION_NAME)
	}
	append(&extensions, vk.KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXTENSION_NAME)

	layers := make([dynamic]cstring, context.temp_allocator)
	validation := ODIN_DEBUG && os.get_env("WC_NO_VALIDATION", context.temp_allocator) == ""
	if validation {
		if has_layer("VK_LAYER_KHRONOS_validation") {
			append(&layers, "VK_LAYER_KHRONOS_validation")
			append(&extensions, vk.EXT_DEBUG_UTILS_EXTENSION_NAME)
		} else {
			log.warn("validation layer not installed (pacman -S vulkan-validation-layers)")
			validation = false
		}
	}

	app := vk.ApplicationInfo {
		sType            = .APPLICATION_INFO,
		pApplicationName = "wc",
		pEngineName      = "wc",
		apiVersion       = vk.API_VERSION_1_3,
	}
	vk_check(vk.CreateInstance(&vk.InstanceCreateInfo {
		sType                   = .INSTANCE_CREATE_INFO,
		pApplicationInfo        = &app,
		enabledExtensionCount   = u32(len(extensions)),
		ppEnabledExtensionNames = raw_data(extensions),
		enabledLayerCount       = u32(len(layers)),
		ppEnabledLayerNames     = raw_data(layers),
	}, nil, &r.instance), "vkCreateInstance")
	vk.load_proc_addresses_instance(r.instance)

	if validation {
		vk_check(vk.CreateDebugUtilsMessengerEXT(r.instance, &vk.DebugUtilsMessengerCreateInfoEXT {
			sType           = .DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
			messageSeverity = {.WARNING, .ERROR},
			messageType     = {.GENERAL, .VALIDATION, .PERFORMANCE},
			pfnUserCallback = debug_callback,
		}, nil, &r.messenger), "debug messenger")
	}

	if r.kms {
		// no surface
	} else if native.wayland {
		vk_check(vk.CreateWaylandSurfaceKHR(r.instance, &vk.WaylandSurfaceCreateInfoKHR {
			sType   = .WAYLAND_SURFACE_CREATE_INFO_KHR,
			display = (^vk.wl_display)(native.display),
			surface = (^vk.wl_surface)(native.surface),
		}, nil, &r.surface), "vkCreateWaylandSurfaceKHR")
	} else {
		vk_check(vk.CreateXlibSurfaceKHR(r.instance, &vk.XlibSurfaceCreateInfoKHR {
			sType  = .XLIB_SURFACE_CREATE_INFO_KHR,
			dpy    = (^vk.XlibDisplay)(native.display),
			window = vk.XlibWindow(native.x11_window),
		}, nil, &r.surface), "vkCreateXlibSurfaceKHR")
	}

	pick_physical_device()

	// Device
	priority := f32(1)
	queue_info := vk.DeviceQueueCreateInfo {
		sType            = .DEVICE_QUEUE_CREATE_INFO,
		queueFamilyIndex = r.queue_family,
		queueCount       = 1,
		pQueuePriorities = &priority,
	}
	f13 := vk.PhysicalDeviceVulkan13Features {
		sType            = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
		dynamicRendering = true,
		synchronization2 = true,
	}
	f11 := vk.PhysicalDeviceVulkan11Features {
		sType = .PHYSICAL_DEVICE_VULKAN_1_1_FEATURES,
		pNext = &f13,
	}
	dmabuf_device_features(&f11) // YUV video buffers need sampler Y'CbCr conversion
	f12 := vk.PhysicalDeviceVulkan12Features {
		sType             = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
		pNext             = &f11,
		timelineSemaphore = true,
	}
	features := vk.PhysicalDeviceFeatures2 {
		sType    = .PHYSICAL_DEVICE_FEATURES_2,
		pNext    = &f12,
		features = {samplerAnisotropy = true},
	}
	// WC_PROFILE also counts fragment shader runs (gpu_profile.odin): a measure of shading work
	// that, unlike timings, other programs on the GPU can't skew
	{
		have: vk.PhysicalDeviceFeatures
		vk.GetPhysicalDeviceFeatures(r.phys, &have)
		if have.pipelineStatisticsQuery && os.get_env("WC_PROFILE", context.temp_allocator) == "1" do features.features.pipelineStatisticsQuery = true
	}
	dev_exts := make([dynamic]cstring, context.temp_allocator)
	if !r.kms do append(&dev_exts, vk.KHR_SWAPCHAIN_EXTENSION_NAME)
	dmabuf_device_extensions(&dev_exts) // GPU clients: dma-buf import + sync_file fences
	vk_check(vk.CreateDevice(r.phys, &vk.DeviceCreateInfo {
		sType                   = .DEVICE_CREATE_INFO,
		pNext                   = &features,
		queueCreateInfoCount    = 1,
		pQueueCreateInfos       = &queue_info,
		enabledExtensionCount   = u32(len(dev_exts)),
		ppEnabledExtensionNames = raw_data(dev_exts),
	}, nil, &r.device), "vkCreateDevice")
	vk.load_proc_addresses_device(r.device)
	vk.GetDeviceQueue(r.device, r.queue_family, 0, &r.queue)
	dmabuf_init()

	timeline_info := vk.SemaphoreTypeCreateInfo{sType = .SEMAPHORE_TYPE_CREATE_INFO, semaphoreType = .TIMELINE}
	vk_check(vk.CreateSemaphore(r.device, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO, pNext = &timeline_info}, nil, &r.timeline), "timeline semaphore")

	if r.kms {
		// Our images go straight to the display: they are shared with it as dma-bufs.
		if !dmabuf.supported || !dmabuf.sync_fd {
			log.error("running on a VT needs dma-buf export and sync_file fences, which this GPU's Vulkan driver lacks")
			return false
		}
		// (a render GPU with no display engine of its own still works: frames are copied
		// to whichever GPU the monitor is wired to, kms.odin)
		render_card := i64(r.primary_node[1]) if r.primary_node != {} else -1
		if !kms_open(render_card) do return false
		kms_fill_swapchain()
	} else {
		create_swapchain()
	}

	for &f in r.frames {
		vk_check(vk.CreateCommandPool(r.device, &vk.CommandPoolCreateInfo {
			sType            = .COMMAND_POOL_CREATE_INFO,
			flags            = {.RESET_COMMAND_BUFFER},
			queueFamilyIndex = r.queue_family,
		}, nil, &f.cmd_pool), "command pool")
		vk_check(vk.AllocateCommandBuffers(r.device, &vk.CommandBufferAllocateInfo {
			sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
			commandPool        = f.cmd_pool,
			level              = .PRIMARY,
			commandBufferCount = 1,
		}, &f.cmd), "command buffer")
		vk_check(vk.CreateSemaphore(r.device, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO}, nil, &f.image_available), "semaphore")
		vk_check(vk.CreateFence(r.device, &vk.FenceCreateInfo{sType = .FENCE_CREATE_INFO, flags = {.SIGNALED}}, nil, &f.fence), "fence")
		f.ubo = buffer_create(size_of(Frame_Uniforms), {.UNIFORM_BUFFER}, host_visible = true)
	}

	pipelines_init()
	targets_create(r.swap_extent)
	frame_begin() // opens frame slot 0 so uploads can be staged before the first frame
	r.white = texture_create(1, 1, opaque = true)
	white_px := [1]u32{0xffffffff}
	texture_upload(r.white, raw_data(white_px[:]), 4, 1, 1)
	gpu_profile_init()
	return true
}

renderer_shutdown :: proc() {
	vk.DeviceWaitIdle(r.device)
	gpu_profile_shutdown()
	screenshots_join()
	vk.DeviceWaitIdle(r.device)
	for &f in r.frames {
		buffer_destroy(f.staging)
		buffer_destroy(f.ubo)
		vk.DestroyFence(r.device, f.fence, nil)
		vk.DestroySemaphore(r.device, f.image_available, nil)
		vk.DestroyCommandPool(r.device, f.cmd_pool, nil)
	}
	process_deletions(max(u64))
	if hooks.scene_teardown != nil do hooks.scene_teardown() // the shell frees its GPU things
	process_deletions(max(u64)) // what the scene released (e.g. closing-window pictures)
	for &t in r.textures {
		if t.alive do image_destroy(t.image)
	}
	vk.DestroySemaphore(r.device, r.timeline, nil)
	dmabuf_shutdown()
	if r.kms {
		clear(&r.swap_images) // the scanout buffers' own views: kms_shutdown frees them
		clear(&r.swap_views)
		kms_shutdown()
	}
	destroy_swapchain() // frees the render targets' descriptor sets: before the pool goes
	pipelines_shutdown()
	if !r.kms do vk.DestroySwapchainKHR(r.device, r.swapchain, nil) // (not loaded without the extension)
	vk.DestroyDevice(r.device, nil)
	if !r.kms do vk.DestroySurfaceKHR(r.instance, r.surface, nil)
	if r.messenger != 0 do vk.DestroyDebugUtilsMessengerEXT(r.instance, r.messenger, nil)
	vk.DestroyInstance(r.instance, nil)
	dynlib.unload_library(r.vulkan_lib)
}

// ---------------------------------------------------------------------------- memory

find_memory_type :: proc(type_bits: u32, props: vk.MemoryPropertyFlags) -> u32 {
	for i in 0 ..< r.mem_props.memoryTypeCount {
		if type_bits & (1 << i) != 0 && r.mem_props.memoryTypes[i].propertyFlags >= props {
			return i
		}
	}
	log.panicf("no memory type for bits %x props %v", type_bits, props)
}

buffer_create :: proc(size: int, usage: vk.BufferUsageFlags, host_visible: bool, loc := #caller_location) -> Buffer {
	b, ok := buffer_try_create(size, usage, host_visible)
	if !ok do log.panicf("cannot create a %d byte buffer", size, location = loc)
	return b
}

buffer_try_create :: proc(size: int, usage: vk.BufferUsageFlags, host_visible: bool) -> (b: Buffer, ok: bool) {
	b = Buffer{size = size}
	if vk.CreateBuffer(r.device, &vk.BufferCreateInfo {
		sType       = .BUFFER_CREATE_INFO,
		size        = vk.DeviceSize(size),
		usage       = usage,
		sharingMode = .EXCLUSIVE,
	}, nil, &b.buf) != .SUCCESS {
		return {}, false
	}
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(r.device, b.buf, &req)
	props: vk.MemoryPropertyFlags = {.HOST_VISIBLE, .HOST_COHERENT} if host_visible else {.DEVICE_LOCAL}
	if res := vk.AllocateMemory(r.device, &vk.MemoryAllocateInfo {
		sType           = .MEMORY_ALLOCATE_INFO,
		allocationSize  = req.size,
		memoryTypeIndex = find_memory_type(req.memoryTypeBits, props),
	}, nil, &b.mem); res != .SUCCESS {
		log.warnf("vkAllocateMemory(%d bytes): %v", size, res)
		vk.DestroyBuffer(r.device, b.buf, nil)
		return {}, false
	}
	vk.BindBufferMemory(r.device, b.buf, b.mem, 0)
	if host_visible {
		ptr: rawptr
		vk.MapMemory(r.device, b.mem, 0, vk.DeviceSize(size), {}, &ptr)
		b.mapped = cast([^]u8)ptr
	}
	return b, true
}

buffer_destroy :: proc(b: Buffer) {
	if b.buf == 0 do return
	vk.DestroyBuffer(r.device, b.buf, nil)
	vk.FreeMemory(r.device, b.mem, nil)
}

image_create :: proc(w, h: u32, format: vk.Format, usage: vk.ImageUsageFlags, aspect: vk.ImageAspectFlags,
	samples := vk.SampleCountFlags{._1}, swizzle_alpha_one := false, loc := #caller_location) -> Image {
	img, ok := image_try_create(w, h, format, usage, aspect, samples, swizzle_alpha_one)
	if !ok do log.panicf("cannot create a %dx%d %v image", w, h, format, location = loc)
	return img
}

// Like image_create, but out of memory is not fatal: images whose size a client chooses
// use this, and the client's buffer is refused instead.
image_try_create :: proc(w, h: u32, format: vk.Format, usage: vk.ImageUsageFlags, aspect: vk.ImageAspectFlags,
	samples := vk.SampleCountFlags{._1}, swizzle_alpha_one := false) -> (img: Image, ok: bool) {
	img = Image{width = w, height = h, format = format}
	if vk.CreateImage(r.device, &vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		imageType     = .D2,
		format        = format,
		extent        = {w, h, 1},
		mipLevels     = 1,
		arrayLayers   = 1,
		samples       = samples,
		tiling        = .OPTIMAL,
		usage         = usage,
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}, nil, &img.image) != .SUCCESS {
		return {}, false
	}
	req: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(r.device, img.image, &req)
	if vk.AllocateMemory(r.device, &vk.MemoryAllocateInfo {
		sType           = .MEMORY_ALLOCATE_INFO,
		allocationSize  = req.size,
		memoryTypeIndex = find_memory_type(req.memoryTypeBits, {.DEVICE_LOCAL}),
	}, nil, &img.mem) != .SUCCESS {
		vk.DestroyImage(r.device, img.image, nil)
		return {}, false
	}
	vk.BindImageMemory(r.device, img.image, img.mem, 0)
	components := vk.ComponentMapping{}
	if swizzle_alpha_one do components.a = .ONE // XRGB8888: ignore the undefined X byte
	if vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = img.image,
		viewType         = .D2,
		format           = format,
		components       = components,
		subresourceRange = {aspectMask = aspect, levelCount = 1, layerCount = 1},
	}, nil, &img.view) != .SUCCESS {
		vk.DestroyImage(r.device, img.image, nil)
		vk.FreeMemory(r.device, img.mem, nil)
		return {}, false
	}
	return img, true
}

image_destroy :: proc(img: Image) {
	if img.image == 0 do return
	vk.DestroyImageView(r.device, img.view, nil)
	vk.DestroyImage(r.device, img.image, nil)
	vk.FreeMemory(r.device, img.mem, nil)
	for m in img.plane_mem do if m != 0 do vk.FreeMemory(r.device, m, nil)
}

// Resources the GPU might still be reading are destroyed only once it has finished with
// them.
//
// Every submission signals r.timeline with its own value. A resource retired now can only
// be referenced by work already submitted (value <= r.submitted), so it is safe to free once
// the timeline reaches r.submitted. That holds whenever the release happens, including in
// the middle of a frame (e.g. libwayland destroying a client inside wl_display_flush_clients
// right after we submitted a frame that still samples its textures).
defer_destroy :: proc(d: Deletion) {
	append(&r.deletions, Pending_Deletion{d, r.submitted})
}

// Frees retired resources the GPU is done with. `completed` = max(u64) frees everything
// (only after vkDeviceWaitIdle).
process_deletions :: proc(completed_override: u64 = 0) {
	completed := completed_override
	if completed == 0 {
		vk.GetSemaphoreCounterValue(r.device, r.timeline, &completed)
	}
	i := 0
	for i < len(r.deletions) {
		pd := r.deletions[i]
		if pd.after > completed {
			i += 1
			continue
		}
		switch v in pd.resource {
		case Buffer:           buffer_destroy(v)
		case Image:            image_destroy(v)
		case vk.DescriptorSet:
			set := v
			vk.FreeDescriptorSets(r.device, r.desc_pool, 1, &set)
		}
		unordered_remove(&r.deletions, i)
	}
}

// Reserves space in this frame's staging buffer, growing it if needed. Fails (ok = false)
// when the memory for a bigger buffer is not there.
staging_alloc :: proc(size: int) -> (offset: int, ptr: [^]u8, ok: bool) {
	f := &r.frames[r.frame_slot]
	aligned := (f.staging_used + 15) &~ 15
	if aligned + size > f.staging.size {
		// Grow. The old buffer may hold uploads recorded this frame, so keep it alive
		// until they are copied: retire it and copy its used range into the new one.
		new_size := max(f.staging.size * 2, aligned + size, 16 << 20)
		nb := buffer_try_create(new_size, {.TRANSFER_SRC}, host_visible = true) or_return
		if f.staging.buf != 0 {
			runtime.mem_copy(nb.mapped, f.staging.mapped, f.staging_used)
			defer_destroy(f.staging)
		}
		f.staging = nb
	}
	f.staging_used = aligned + size
	return aligned, f.staging.mapped[aligned:], true
}

// ---------------------------------------------------------------------------- swapchain

@(private = "file")
create_swapchain :: proc() {
	caps: vk.SurfaceCapabilitiesKHR
	vk.GetPhysicalDeviceSurfaceCapabilitiesKHR(r.phys, r.surface, &caps)

	w, h: i32
	sdl.GetWindowSizeInPixels(r.window, &w, &h)
	extent := caps.currentExtent
	if extent.width == max(u32) {
		extent = {u32(w), u32(h)}
	}
	extent.width = clamp(extent.width, caps.minImageExtent.width, caps.maxImageExtent.width)
	extent.height = clamp(extent.height, caps.minImageExtent.height, caps.maxImageExtent.height)
	r.swap_extent = extent

	image_count := caps.minImageCount + 1
	if caps.maxImageCount > 0 do image_count = min(image_count, caps.maxImageCount)

	present_mode := vk.PresentModeKHR.FIFO
	if os.get_env("WC_PRESENT", context.temp_allocator) == "mailbox" do present_mode = .MAILBOX

	old := r.swapchain
	vk_check(vk.CreateSwapchainKHR(r.device, &vk.SwapchainCreateInfoKHR {
		sType            = .SWAPCHAIN_CREATE_INFO_KHR,
		surface          = r.surface,
		minImageCount    = image_count,
		imageFormat      = COLOR_FORMAT,
		imageColorSpace  = .SRGB_NONLINEAR,
		imageExtent      = extent,
		imageArrayLayers = 1,
		imageUsage       = {.COLOR_ATTACHMENT, .TRANSFER_SRC},
		imageSharingMode = .EXCLUSIVE,
		preTransform     = caps.currentTransform,
		compositeAlpha   = {.OPAQUE},
		presentMode      = present_mode,
		clipped          = true,
		oldSwapchain     = old,
	}, nil, &r.swapchain), "vkCreateSwapchainKHR")
	if old != 0 do vk.DestroySwapchainKHR(r.device, old, nil)

	count: u32
	vk.GetSwapchainImagesKHR(r.device, r.swapchain, &count, nil)
	resize(&r.swap_images, int(count))
	vk.GetSwapchainImagesKHR(r.device, r.swapchain, &count, raw_data(r.swap_images))
	for img in r.swap_images {
		view: vk.ImageView
		vk_check(vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			image            = img,
			viewType         = .D2,
			format           = COLOR_FORMAT,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}, nil, &view), "swapchain view")
		append(&r.swap_views, view)
		sem: vk.Semaphore
		vk.CreateSemaphore(r.device, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO}, nil, &sem)
		append(&r.render_finished, sem)
	}

	if r.tex_set_layout != 0 do targets_create(extent) // (first call happens after pipelines_init)
	r.swapchain_dirty = false
}

@(private = "file")
destroy_swapchain :: proc() {
	for v in r.swap_views do vk.DestroyImageView(r.device, v, nil)
	for s in r.render_finished do vk.DestroySemaphore(r.device, s, nil)
	clear(&r.swap_views)
	clear(&r.render_finished)
	clear(&r.swap_images)
	targets_destroy()
}

@(private = "file")
recreate_swapchain :: proc() {
	w, h: i32
	sdl.GetWindowSizeInPixels(r.window, &w, &h)
	if w == 0 || h == 0 do return // minimized
	vk.DeviceWaitIdle(r.device)
	destroy_swapchain()
	create_swapchain()
}

// ---------------------------------------------------------------------------- frame

// Waits until this frame slot's previous submission has finished, then frees what it
// retired. After this, uploads may be staged for the new frame.
frame_begin :: proc() {
	f := &r.frames[r.frame_slot]
	vk_check(vk.WaitForFences(r.device, 1, &f.fence, true, max(u64)), "vkWaitForFences")
	if hooks.capture_finish != nil do hooks.capture_finish(r.frame_slot) // frames a recorder asked for, copied out in this slot
	process_deletions()
	f.staging_used = 0
	clear(&f.uploads)
}

// Acquires a swapchain image, records the frame and presents it.
// Returns false if no image could be presented (minimized / out of date).
frame_render :: proc(scene_ubo: Frame_Uniforms, refl_draws, scene_draws, overlay_draws: []Draw, tubes: []Tube_Pass) -> bool {
	if r.swapchain_dirty do recreate_swapchain()
	f := &r.frames[r.frame_slot]

	if r.kms {
		// KMS: any buffer that is neither on screen nor queued to be (kms.odin)
		if !kms_ready() do return false
		r.image_index = kms_next_buffer()
	} else {
		res := vk.AcquireNextImageKHR(r.device, r.swapchain, max(u64), f.image_available, 0, &r.image_index)
		if res == .ERROR_OUT_OF_DATE_KHR {
			r.swapchain_dirty = true
			return false
		}
		if res != .SUCCESS && res != .SUBOPTIMAL_KHR do vk_check(res, "vkAcquireNextImageKHR")
	}

	vk.ResetFences(r.device, 1, &f.fence)

	ubo := scene_ubo
	runtime.mem_copy(f.ubo.mapped, &ubo, size_of(ubo))

	cmd := f.cmd
	vk.ResetCommandBuffer(cmd, {})
	vk.BeginCommandBuffer(cmd, &vk.CommandBufferBeginInfo{sType = .COMMAND_BUFFER_BEGIN_INFO, flags = {.ONE_TIME_SUBMIT}})

	record_uploads(cmd, f)
	dmabuf_record_conversions(cmd) // video buffers to RGB
	lists := make([dynamic][]Draw, context.temp_allocator)
	append(&lists, refl_draws, scene_draws, overlay_draws)
	for tp in tubes do append(&lists, tp.draws)
	client_images := dmabuf_record_acquire(cmd, ..lists[:])
	record_frame(cmd, f, refl_draws, scene_draws, overlay_draws, tubes)
	dmabuf_record_release(cmd, client_images[:])

	screenshot_buf: Buffer
	if r.screenshot_path != "" || r.screenshot_capture {
		screenshot_buf = record_screenshot(cmd)
	} else if hooks.capture_record != nil && hooks.capture_record(cmd, r.swap_images[r.image_index], .COLOR_ATTACHMENT_OPTIMAL, {.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE}) {
		// a recorder wants this frame (comp_screencopy.odin): it was copied out first
		present_barrier(cmd, r.swap_images[r.image_index], .TRANSFER_SRC_OPTIMAL, {.COPY}, {.TRANSFER_READ})
	} else {
		present_barrier(cmd, r.swap_images[r.image_index], .COLOR_ATTACHMENT_OPTIMAL, {.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE})
	}

	vk.EndCommandBuffer(cmd)

	waits := make([dynamic]vk.SemaphoreSubmitInfo, context.temp_allocator)
	if !r.kms {
		append(&waits, vk.SemaphoreSubmitInfo {
			sType     = .SEMAPHORE_SUBMIT_INFO,
			semaphore = f.image_available,
			stageMask = {.COLOR_ATTACHMENT_OUTPUT},
		})
	}
	r.submitted += 1
	signals := make([dynamic]vk.SemaphoreSubmitInfo, context.temp_allocator)
	append(&signals, vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = r.timeline, value = r.submitted, stageMask = {.ALL_COMMANDS}})
	if r.kms {
		if kms.in_fence do append(&signals, vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = kms.fence_sem, stageMask = {.ALL_COMMANDS}})
	} else {
		append(&signals, vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = r.render_finished[r.image_index], stageMask = {.ALL_COMMANDS}})
	}
	exporting := dmabuf_exports_fence()
	if exporting {
		append(&signals, vk.SemaphoreSubmitInfo{sType = .SEMAPHORE_SUBMIT_INFO, semaphore = dmabuf.export_sem, stageMask = {.ALL_COMMANDS}})
	}
	cmd_info := vk.CommandBufferSubmitInfo{sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = cmd}
	vk_check(vk.QueueSubmit2(r.queue, 1, &vk.SubmitInfo2 {
		sType                    = .SUBMIT_INFO_2,
		waitSemaphoreInfoCount   = u32(len(waits)),
		pWaitSemaphoreInfos      = raw_data(waits),
		commandBufferInfoCount   = 1,
		pCommandBufferInfos      = &cmd_info,
		signalSemaphoreInfoCount = u32(len(signals)),
		pSignalSemaphoreInfos    = raw_data(signals),
	}, f.fence), "vkQueueSubmit2")
	if exporting do dmabuf_after_submit() // the release fence clients get back

	if screenshot_buf.buf != 0 {
		finish_screenshot(screenshot_buf)
	}

	if r.kms {
		// The display waits for the GPU through the fence (IN_FENCE_FD), or, if the driver
		// cannot, we wait here before committing.
		fence_fd: i32 = -1
		if kms.in_fence {
			vk_check(vk.GetSemaphoreFdKHR(r.device, &vk.SemaphoreGetFdInfoKHR {
				sType = .SEMAPHORE_GET_FD_INFO_KHR, semaphore = kms.fence_sem, handleType = {.SYNC_FD},
			}, &fence_fd), "export the frame's fence")
		} else {
			vk.WaitForFences(r.device, 1, &f.fence, true, max(u64))
		}
		kms_present(r.image_index, fence_fd)
		r.frame_slot = (r.frame_slot + 1) % MAX_FRAMES
		r.frame_number += 1
		return true
	}

	present_res := vk.QueuePresentKHR(r.queue, &vk.PresentInfoKHR {
		sType              = .PRESENT_INFO_KHR,
		waitSemaphoreCount = 1,
		pWaitSemaphores    = &r.render_finished[r.image_index],
		swapchainCount     = 1,
		pSwapchains        = &r.swapchain,
		pImageIndices      = &r.image_index,
	})
	if present_res == .ERROR_OUT_OF_DATE_KHR || present_res == .SUBOPTIMAL_KHR {
		r.swapchain_dirty = true
	} else if present_res != .SUCCESS {
		vk_check(present_res, "vkQueuePresentKHR")
	}

	r.frame_slot = (r.frame_slot + 1) % MAX_FRAMES
	r.frame_number += 1
	return true
}

// The finished frame's image, handed to whoever shows it: the host's presentation engine
// (PRESENT_SRC), or, on a VT, the display engine, which reads the dma-buf outside Vulkan
// (released to the foreign queue family, in GENERAL).
present_barrier :: proc(cmd: vk.CommandBuffer, image: vk.Image, from: vk.ImageLayout, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) {
	if !r.kms {
		transition(cmd, image, from, .PRESENT_SRC_KHR, src_stage, src_access, {.BOTTOM_OF_PIPE}, {})
		return
	}
	if kms.path != .Direct {
		// another GPU shows it: copy the frame over (kms.odin)
		kms_record_copy(cmd, from, src_stage, src_access)
		return
	}
	barrier := vk.ImageMemoryBarrier2 {
		sType               = .IMAGE_MEMORY_BARRIER_2,
		srcStageMask        = src_stage,
		srcAccessMask       = src_access,
		dstStageMask        = {.BOTTOM_OF_PIPE},
		oldLayout           = from,
		newLayout           = .GENERAL,
		srcQueueFamilyIndex = r.queue_family,
		dstQueueFamilyIndex = QUEUE_FAMILY_FOREIGN,
		image               = image,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{sType = .DEPENDENCY_INFO, imageMemoryBarrierCount = 1, pImageMemoryBarriers = &barrier})
}

transition :: proc(cmd: vk.CommandBuffer, image: vk.Image, from, to: vk.ImageLayout,
	src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2,
	dst_stage: vk.PipelineStageFlags2, dst_access: vk.AccessFlags2,
	aspect: vk.ImageAspectFlags = {.COLOR}) {
	barrier := vk.ImageMemoryBarrier2 {
		sType               = .IMAGE_MEMORY_BARRIER_2,
		srcStageMask        = src_stage,
		srcAccessMask       = src_access,
		dstStageMask        = dst_stage,
		dstAccessMask       = dst_access,
		oldLayout           = from,
		newLayout           = to,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image               = image,
		subresourceRange    = {aspectMask = aspect, levelCount = 1, layerCount = 1},
	}
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = 1,
		pImageMemoryBarriers    = &barrier,
	})
}

// ---------------------------------------------------------------------------- screenshots

// Requests the pixels of the next presented frame; they go to shot_captured.
screenshot_capture :: proc() {
	r.screenshot_capture = true
}

screenshot_capturing :: proc() -> bool {
	return r.screenshot_capture
}

// Requests a PNG of the next presented frame.
screenshot_request :: proc(path: string) {
	delete(r.screenshot_path)
	r.screenshot_path = strings.clone(path)
}

@(private = "file")
record_screenshot :: proc(cmd: vk.CommandBuffer) -> Buffer {
	w, h := r.swap_extent.width, r.swap_extent.height
	buf, ok := buffer_try_create(int(w * h * 4), {.TRANSFER_DST}, host_visible = true)
	if !ok {
		log.warnf("no memory for a screenshot; skipped")
		present_barrier(cmd, r.swap_images[r.image_index], .COLOR_ATTACHMENT_OPTIMAL, {.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE})
		return {}
	}
	img := r.swap_images[r.image_index]
	transition(cmd, img, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_SRC_OPTIMAL,
		{.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE}, {.COPY}, {.TRANSFER_READ})
	region := vk.BufferImageCopy {
		imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		imageExtent      = {w, h, 1},
	}
	vk.CmdCopyImageToBuffer(cmd, img, .TRANSFER_SRC_OPTIMAL, buf.buf, 1, &region)
	present_barrier(cmd, img, .TRANSFER_SRC_OPTIMAL, {.COPY}, {.TRANSFER_READ})
	// make the copy visible to the CPU, which reads `buf` after the fence wait
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
		sType              = .DEPENDENCY_INFO,
		memoryBarrierCount = 1,
		pMemoryBarriers    = &vk.MemoryBarrier2 {
			sType         = .MEMORY_BARRIER_2,
			srcStageMask  = {.COPY},
			srcAccessMask = {.TRANSFER_WRITE},
			dstStageMask  = {.HOST},
			dstAccessMask = {.HOST_READ},
		},
	})
	return buf
}

Screenshot_Job :: struct {
	path:   cstring,
	pixels: []u8,
	width:  u32,
	height: u32,
}

// The GPU copy finishes with this frame; PNG encoding takes seconds, so it runs on a
// worker thread with its own copy of the pixels and the render loop keeps going.
@(private = "file")
finish_screenshot :: proc(buf: Buffer) {
	f := &r.frames[r.frame_slot]
	vk.WaitForFences(r.device, 1, &f.fence, true, max(u64))
	w, h := r.swap_extent.width, r.swap_extent.height
	if r.screenshot_capture {
		r.screenshot_capture = false
		bgra := make([]u8, w * h * 4)
		copy(bgra, (cast([^]u8)buf.mapped)[:w * h * 4])
		if hooks.frame_captured != nil do hooks.frame_captured(bgra, w, h) // the screenshot tool (freeze, select)
		if r.screenshot_path == "" {
			buffer_destroy(buf)
			return
		}
	}
	job := new(Screenshot_Job)
	job.path = strings.clone_to_cstring(r.screenshot_path)
	job.pixels = make([]u8, w * h * 4)
	job.width, job.height = w, h
	src := (cast([^]u8)buf.mapped)[:w * h * 4]
	for i := 0; i < len(src); i += 4 { // BGRA -> RGBA, opaque
		job.pixels[i], job.pixels[i + 1], job.pixels[i + 2], job.pixels[i + 3] = src[i + 2], src[i + 1], src[i], 255
	}
	buffer_destroy(buf)
	delete(r.screenshot_path)
	r.screenshot_path = ""

	t := thread.create_and_start_with_poly_data(job, proc(job: ^Screenshot_Job) {
		// the logger formats into this thread's own scratch arena: free it on the way out
		defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
		if stbi.write_png(job.path, i32(job.width), i32(job.height), 4, raw_data(job.pixels), i32(job.width * 4)) == 0 {
			log.errorf("failed to write screenshot %s", job.path)
		} else {
			log.infof("screenshot saved to %s", job.path)
		}
		delete(job.pixels)
		delete(job.path)
		free(job)
	}, init_context = context)
	append(&r.screenshot_threads, t)
}

// Waits for pending screenshot writes (called on shutdown).
screenshots_join :: proc() {
	for t in r.screenshot_threads {
		thread.join(t)
		thread.destroy(t)
	}
	clear(&r.screenshot_threads)
}
