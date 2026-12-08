// GPU memory: buffers, images, per-frame staging for uploads, and deferred destruction
// (a resource is freed only once no frame in flight can still use it).
package render

import "base:runtime"
import "core:log"
import vk "vendor:vulkan"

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
