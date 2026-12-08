// Screen capture for recorders and screenshot tools: wlr-screencopy (what OBS reaches through
// xdg-desktop-portal-wlr, and what grim and wf-recorder use directly), plus xdg-output,
// which the portal needs to name the output.
//
// The conversation, for each frame a client wants:
//
//   client: capture_output            -> WC: "buffer XRGB8888 1920x1080, stride 7680", buffer_done
//   client: copy(wl_buffer)           -> WC copies the next frame it renders into it
//                                     -> WC: flags, damage, ready(timestamp)   (or failed)
//
// The copy must not stall the compositor. Reading a GPU image on the CPU right after drawing
// it would mean waiting for the GPU every frame. Instead the frame's own command buffer also
// copies the finished image into a host-visible *readback buffer* (one per frame slot), and
// the copy into the client's buffer happens when that slot comes round again (frame_begin
// has waited for its fence by then anyway): a frame or two of latency, no waiting.
//
// Only wl_shm buffers (memory the client shares with us): the portal and grim fall back to
// them when no dma-buf format is offered.
package wayland

import "wc:base"

import "core:log"
import "core:sys/linux"
import vk "vendor:vulkan"
import "packages:wl"

SCREENCOPY_FORMAT :: u32(wl.Wl_Shm_Format.Xrgb8888) // B, G, R, X bytes: what our swap images hold

Screencopy_State :: enum {
	Offered,   // buffer events sent, waiting for copy
	Queued,    // the client gave a buffer: copy the next rendered frame
	In_Flight, // the copy is recorded into frame slot `slot`
	Done,      // ready or failed was sent: the client destroys it next
}

Screencopy_Frame :: struct {
	resource:    ^wl.Resource,
	region:      [4]i32, // x, y, w, h in output pixels
	state:       Screencopy_State,
	with_damage: bool,
	buffer:      ^wl.Resource,
	buffer_gone: wl.Listener, // the client destroyed the buffer before we filled it
	slot:        int,
}

@(private = "file")
frames: [dynamic]^Screencopy_Frame

// Per frame slot: the finished picture in host memory (see the top of the file).
@(private = "file")
Readback :: struct {
	buf:      vk.Buffer,
	mem:      vk.DeviceMemory,
	mapped:   [^]u8,
	size:     [2]u32,
	coherent: bool,
}

@(private = "file")
readback: [MAX_FRAMES]Readback

// ---------------------------------------------------------------------------- protocol

@(private = "file")
frame_impl := wl.Zwlr_Screencopy_Frame_V1_Requests {
	copy = proc "c" (client: ^wl.Client, resource: ^wl.Resource, buffer: ^wl.Resource) {
		context = base.g_context
		frame_copy(resource, buffer, false)
	},
	copy_with_damage = proc "c" (client: ^wl.Client, resource: ^wl.Resource, buffer: ^wl.Resource) {
		context = base.g_context
		frame_copy(resource, buffer, true)
	},
	destroy = req_destroy,
}

@(private = "file")
frame_copy :: proc(resource: ^wl.Resource, buffer: ^wl.Resource, with_damage: bool) {
	f := (^Screencopy_Frame)(wl.resource_get_user_data(resource))
	if f == nil do return
	if f.state != .Offered {
		wl.post_error(resource, u32(wl.Zwlr_Screencopy_Frame_V1_Error.Already_Used), "frame already used")
		return
	}
	b := wl.shmem_buffer_get(buffer)
	if b == nil || wl.shmem_buffer_get_format(b) != SCREENCOPY_FORMAT ||
	   wl.shmem_buffer_get_width(b) != f.region[2] || wl.shmem_buffer_get_height(b) != f.region[3] ||
	   wl.shmem_buffer_get_stride(b) < f.region[2] * 4 || !wl.shmem_buffer_writable(b) {
		wl.post_error(resource, u32(wl.Zwlr_Screencopy_Frame_V1_Error.Invalid_Buffer), "invalid buffer (WC fills writable XRGB8888 shm buffers of the offered size only)")
		return
	}
	f.buffer, f.with_damage, f.state = buffer, with_damage, .Queued
	f.buffer_gone.notify = proc "c" (listener: ^wl.Listener, data: rawptr) {
		f := container_of(listener, Screencopy_Frame, "buffer_gone")
		wl.listener_detach(&f.buffer_gone)
		f.buffer = nil
	}
	wl.resource_add_destroy_listener(buffer, &f.buffer_gone)
}

@(private = "file")
frame_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	f := (^Screencopy_Frame)(wl.resource_get_user_data(resource))
	if f == nil do return
	if f.buffer != nil do wl.listener_detach(&f.buffer_gone)
	for x, i in frames do if x == f { ordered_remove(&frames, i); break }
	free(f)
}

// A new frame object: tell the client what buffer to bring.
@(private = "file")
new_frame :: proc(client: ^wl.Client, manager: ^wl.Resource, id: u32, region: [4]i32) {
	res := wl.resource_create(client, &wl.zwlr_screencopy_frame_v1_interface, wl.resource_get_version(manager), id)
	if res == nil { wl.client_post_no_memory(client); return }
	f := new(Screencopy_Frame)
	f.resource, f.region = res, region
	wl.resource_set_implementation(res, &frame_impl, f, frame_destroyed)
	append(&frames, f)
	if region[2] <= 0 || region[3] <= 0 {
		wl.zwlr_screencopy_frame_v1_send_failed(res)
		return
	}
	wl.zwlr_screencopy_frame_v1_send_buffer(res, SCREENCOPY_FORMAT, u32(region[2]), u32(region[3]), u32(region[2] * 4))
	if wl.resource_get_version(res) >= 3 do wl.zwlr_screencopy_frame_v1_send_buffer_done(res)
}

@(private = "file")
manager_impl := wl.Zwlr_Screencopy_Manager_V1_Requests {
	capture_output = proc "c" (client: ^wl.Client, resource: ^wl.Resource, frame: u32, overlay_cursor: i32, output: ^wl.Resource) {
		context = base.g_context
		new_frame(client, resource, frame, {0, 0, comp.output_size.x, comp.output_size.y})
	},
	capture_output_region = proc "c" (client: ^wl.Client, resource: ^wl.Resource, frame: u32, overlay_cursor: i32, output: ^wl.Resource, x, y, width, height: i32) {
		context = base.g_context
		// clipped to the output (the region is in output pixels: WC's scale is 1)
		W, H := comp.output_size.x, comp.output_size.y
		x0, y0 := clamp(x, 0, W), clamp(y, 0, H)
		x1, y1 := clamp(x + width, 0, W), clamp(y + height, 0, H)
		new_frame(client, resource, frame, {x0, y0, x1 - x0, y1 - y0})
	},
	destroy = req_destroy,
}

@(private = "file")
bind_screencopy :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.zwlr_screencopy_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &manager_impl, nil, nil)
}

// xdg-output: the output's name and its size in the desktop's coordinates (one output, at 0,0).
@(private = "file")
xdg_output_impl := wl.Zxdg_Output_V1_Requests {
	destroy = req_destroy,
}

@(private = "file")
xdg_output_manager_impl := wl.Zxdg_Output_Manager_V1_Requests {
	get_xdg_output = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, output: ^wl.Resource) {
		context = base.g_context
		version := wl.resource_get_version(resource)
		res := wl.resource_create(client, &wl.zxdg_output_v1_interface, version, id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &xdg_output_impl, nil, nil)
		wl.zxdg_output_v1_send_logical_position(res, 0, 0)
		wl.zxdg_output_v1_send_logical_size(res, comp.output_size.x, comp.output_size.y)
		if version >= 2 {
			wl.zxdg_output_v1_send_name(res, "WC-1")
			wl.zxdg_output_v1_send_description(res, "WC 3D scene")
		}
		// The burst of output details ends with a done event, so a client applies them all
		// at once: before version 3 xdg_output.done, from version 3 the wl_output's own done,
		// sent again now (its first done came before these). Without it a client sees the
		// output as half-described (SDL crashes on that).
		if version < 3 {
			wl.zxdg_output_v1_send_done(res)
		} else if output != nil && wl.resource_get_version(output) >= wl.WL_OUTPUT_DONE_SINCE {
			wl.wl_output_send_done(output)
		}
	},
	destroy = req_destroy,
}

@(private = "file")
bind_xdg_output :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.zxdg_output_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &xdg_output_manager_impl, nil, nil)
}

screencopy_init :: proc() {
	wl.global_create(comp.display, &wl.zwlr_screencopy_manager_v1_interface, 3, nil, bind_screencopy)
	wl.global_create(comp.display, &wl.zxdg_output_manager_v1_interface, 3, nil, bind_xdg_output)
}

screencopy_shutdown :: proc() {
	delete(frames)
	vk.DeviceWaitIdle(r.device)
	for &rb in readback do readback_free(&rb)
}

// ---------------------------------------------------------------------------- the copy

// Is a client waiting for a frame? (The main loop then renders at full rate instead of idling.)
screencopy_wanted :: proc() -> bool {
	for f in frames do if f.state == .Queued || f.state == .In_Flight do return true
	return false
}

// Records, at the end of this frame, a copy of the finished image (`image`, in layout
// `from`) into this slot's readback buffer, if any client is waiting. Leaves the image in
// TRANSFER_SRC_OPTIMAL and returns true if it recorded one (the caller then hands the image
// to the display from that layout).
screencopy_record :: proc(cmd: vk.CommandBuffer, image: vk.Image, from: vk.ImageLayout, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) -> bool {
	queued := false
	for f in frames do if f.state == .Queued do queued = true
	if !queued do return false
	slot := r.frame_slot
	rb := &readback[slot]
	w, h := r.swap_extent.width, r.swap_extent.height
	if rb.size != {w, h} {
		readback_free(rb) // (this slot's previous frame is finished: frame_begin waited for it)
		if !readback_alloc(rb, w, h) do return false
	}
	transition(cmd, image, from, .TRANSFER_SRC_OPTIMAL, src_stage, src_access, {.COPY}, {.TRANSFER_READ})
	region := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {w, h, 1}}
	vk.CmdCopyImageToBuffer(cmd, image, .TRANSFER_SRC_OPTIMAL, rb.buf, 1, &region)
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
		sType = .DEPENDENCY_INFO, memoryBarrierCount = 1,
		pMemoryBarriers = &vk.MemoryBarrier2 {
			sType = .MEMORY_BARRIER_2, srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE},
			dstStageMask = {.HOST}, dstAccessMask = {.HOST_READ},
		},
	})
	for f in frames do if f.state == .Queued {
		f.state, f.slot = .In_Flight, slot
	}
	return true
}

// Frame slot `slot` is finished (frame_begin waited for its fence): fill the buffers of the
// frames copied in it and tell their clients.
screencopy_finish :: proc(slot: int) {
	rb := &readback[slot]
	any := false
	for f in frames do if f.state == .In_Flight && f.slot == slot do any = true
	if !any do return
	if !rb.coherent {
		vk.InvalidateMappedMemoryRanges(r.device, 1, &vk.MappedMemoryRange{sType = .MAPPED_MEMORY_RANGE, memory = rb.mem, size = vk.DeviceSize(vk.WHOLE_SIZE)})
	}
	ts, _ := linux.clock_gettime(.MONOTONIC)
	for f in frames {
		if f.state != .In_Flight || f.slot != slot do continue
		f.state = .Done
		x, y, w, h := f.region[0], f.region[1], f.region[2], f.region[3]
		ok := f.buffer != nil && x + w <= i32(rb.size.x) && y + h <= i32(rb.size.y)
		if ok {
			b := wl.shmem_buffer_get(f.buffer)
			stride := int(wl.shmem_buffer_get_stride(b))
			dst := cast([^]u8)wl.shmem_buffer_get_data(b)
			row := int(w) * 4
			wl.shmem_buffer_begin_access(b)
			for j in 0 ..< int(h) {
				src := (int(y) + j) * int(rb.size.x) * 4 + int(x) * 4
				copy(dst[j * stride:][:row], rb.mapped[src:][:row])
			}
			wl.shmem_buffer_end_access(b)
			wl.listener_detach(&f.buffer_gone)
		}
		f.buffer = nil
		if !ok {
			wl.zwlr_screencopy_frame_v1_send_failed(f.resource)
			continue
		}
		wl.zwlr_screencopy_frame_v1_send_flags(f.resource, 0)
		if f.with_damage do wl.zwlr_screencopy_frame_v1_send_damage(f.resource, 0, 0, u32(w), u32(h))
		sec := u64(ts.time_sec)
		wl.zwlr_screencopy_frame_v1_send_ready(f.resource, u32(sec >> 32), u32(sec), u32(ts.time_nsec))
	}
}

@(private = "file")
readback_alloc :: proc(rb: ^Readback, w, h: u32) -> bool {
	info := vk.BufferCreateInfo{sType = .BUFFER_CREATE_INFO, size = vk.DeviceSize(w * h * 4), usage = {.TRANSFER_DST}, sharingMode = .EXCLUSIVE}
	if vk.CreateBuffer(r.device, &info, nil, &rb.buf) != .SUCCESS do return false
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(r.device, rb.buf, &req)
	// cached memory: the CPU reads it back at full speed (uncached reads crawl)
	type := -1
	for want in ([]vk.MemoryPropertyFlags{{.HOST_VISIBLE, .HOST_CACHED}, {.HOST_VISIBLE, .HOST_COHERENT}}) {
		for i in 0 ..< r.mem_props.memoryTypeCount {
			if req.memoryTypeBits & (1 << i) != 0 && r.mem_props.memoryTypes[i].propertyFlags >= want { type = int(i); break }
		}
		if type >= 0 do break
	}
	if type < 0 || vk.AllocateMemory(r.device, &vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = req.size, memoryTypeIndex = u32(type)}, nil, &rb.mem) != .SUCCESS {
		log.warn("screencopy: no host memory for the readback buffer")
		vk.DestroyBuffer(r.device, rb.buf, nil)
		rb^ = {}
		return false
	}
	rb.coherent = .HOST_COHERENT in r.mem_props.memoryTypes[type].propertyFlags
	vk.BindBufferMemory(r.device, rb.buf, rb.mem, 0)
	ptr: rawptr
	vk.MapMemory(r.device, rb.mem, 0, vk.DeviceSize(vk.WHOLE_SIZE), {}, &ptr)
	rb.mapped, rb.size = cast([^]u8)ptr, {w, h}
	return true
}

@(private = "file")
readback_free :: proc(rb: ^Readback) {
	if rb.buf != 0 do vk.DestroyBuffer(r.device, rb.buf, nil)
	if rb.mem != 0 do vk.FreeMemory(r.device, rb.mem, nil)
	rb^ = {}
}
