// Screenshots, GPU side: copying a finished frame back to the CPU, and encoding PNGs on
// worker threads so the render loop keeps going.
package render

import "base:runtime"
import "core:log"
import "core:strings"
import "core:thread"
import stbi "vendor:stb/image"
import vk "vendor:vulkan"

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

@(private)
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
@(private)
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
