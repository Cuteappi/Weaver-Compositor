// Vulkan renderer core: instance, device selection, swapchain, frames in flight,
// deferred destruction and screenshots.
package render

import "wc:base"

import "base:runtime"
import "core:dynlib"
import "core:log"
import "core:os"
import "core:strconv"
import "core:thread"
import sdl "vendor:sdl3"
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
	wait_ns:          u64, // time this frame spent blocked on the GPU or the display (perf overlay: CPU = work - this)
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
	overlay_sum_pipeline: vk.Pipeline, // the overlay pass's Blend.Sum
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
@(private)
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

// ---------------------------------------------------------------------------- frame

// Waits until this frame slot's previous submission has finished, then frees what it
// retired. After this, uploads may be staged for the new frame.
frame_begin :: proc() {
	f := &r.frames[r.frame_slot]
	w0 := base.time_ns()
	for {
		res := vk.WaitForFences(r.device, 1, &f.fence, true, 1_000_000 if hooks.wait_dispatch != nil else max(u64))
		if res == .SUCCESS do break
		if res != .TIMEOUT do vk_check(res, "vkWaitForFences")
		hooks.wait_dispatch()
	}
	r.wait_ns += base.time_ns() - w0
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
		w0 := base.time_ns()
		res := vk.AcquireNextImageKHR(r.device, r.swapchain, max(u64), f.image_available, 0, &r.image_index)
		r.wait_ns += base.time_ns() - w0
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
			w0 := base.time_ns()
			vk.WaitForFences(r.device, 1, &f.fence, true, max(u64))
			r.wait_ns += base.time_ns() - w0
		}
		kms_present(r.image_index, fence_fd)
		r.frame_slot = (r.frame_slot + 1) % MAX_FRAMES
		r.frame_number += 1
		return true
	}

	w0 := base.time_ns()
	defer r.wait_ns += base.time_ns() - w0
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

