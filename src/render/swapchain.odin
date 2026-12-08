// The nested backend's swapchain: the images the host compositor shows, rebuilt when the
// window is resized. (On a VT, kms.odin provides the images instead.)
package render

import "core:os"
import sdl "vendor:sdl3"
import vk "vendor:vulkan"

// ---------------------------------------------------------------------------- swapchain

@(private)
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

@(private)
destroy_swapchain :: proc() {
	for v in r.swap_views do vk.DestroyImageView(r.device, v, nil)
	for s in r.render_finished do vk.DestroySemaphore(r.device, s, nil)
	clear(&r.swap_views)
	clear(&r.render_finished)
	clear(&r.swap_images)
	targets_destroy()
}

@(private)
recreate_swapchain :: proc() {
	w, h: i32
	sdl.GetWindowSizeInPixels(r.window, &w, &h)
	if w == 0 || h == 0 do return // minimized
	vk.DeviceWaitIdle(r.device)
	destroy_swapchain()
	create_swapchain()
}
