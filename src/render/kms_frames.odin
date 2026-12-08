// Following monitors as they are plugged in and out, and showing frames: page flips, the
// in-fence, the copy to another GPU, and the flip events.
package render

import "core:log"
import "core:strings"
import vk "vendor:vulkan"
import "core:c"
import "core:sys/linux"
import drm "packages:bindings/libdrm"
import li "packages:bindings/libinput"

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
