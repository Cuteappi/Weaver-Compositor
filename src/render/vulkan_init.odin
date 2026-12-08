// Starting Vulkan: the instance (and the validation layer), the window surface (nested),
// the GPU and its queue, the device with the features and extensions WC uses; and tearing
// it all down again (renderer_shutdown).
package render

import "wc:base"
import "core:dynlib"
import "core:log"
import "core:os"
import "core:strings"
import "core:sys/posix"
import sdl "vendor:sdl3"
import vk "vendor:vulkan"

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
