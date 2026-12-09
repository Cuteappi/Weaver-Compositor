// Screen and window capture for recorders and screenshot tools. Two protocols ask for
// frames, both served from the same copies:
//
//   wlr-screencopy (here)                  grim, wf-recorder, older portals: the output only
//   ext-image-copy-capture (comp_image_copy.odin)
//                                          xdg-desktop-portal-wlr (OBS, browsers sharing a
//                                          screen or a window): the output or one window
//
// plus xdg-output, which the portal needs to name the output.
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
// it is read once that slot comes round again (frame_begin has waited for its fence by then
// anyway): no waiting.
//
// And no round trips through frames either. A recorder asks for one frame at a time, and
// each step of the conversation above lands on the next pass of the main loop; served
// strictly in order (the request, then a copy in the next frame, the answer one frame
// later) a frame took four of WC's, 33 fps on a 144 Hz display. So while a recorder is
// active (it asked within the last second) every frame is copied out, and a copy request
// is answered at once from the newest finished frame it has not had yet: the recorder gets
// every frame WC draws.
//
// What is copied is a *stream*: the output (the finished frame, as shown), or one window.
// The booth shows windows on curved CRTs, lit and reflected, so a window's own picture is
// never on screen as such: a captured window is drawn alone, flat, into a picture of its
// own size (window_draw.odin capture_tube_passes), and that is copied out.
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

// ---------------------------------------------------------------------------- streams

// Per frame slot: the finished picture in host memory (see the top of the file).
@(private = "file")
Readback :: struct {
	buf:      vk.Buffer,
	mem:      vk.DeviceMemory,
	mapped:   [^]u8,
	size:     [2]u32,
	coherent: bool,
}

Stream :: struct {
	window:       Window,           // {}: the output
	texture:      Texture_Handle,   // a window's picture, drawn for the capture
	size:         [2]u32,           // the picture's size (a window's; the output's is the swap extent)
	readback:     [MAX_FRAMES]Readback,
	active_until: u64,              // draw it every frame until then (a second after the last request)
	shm_until:    u64,              // ... and copy it out to host memory (a shared-memory recorder)
	seq:          u64,              // frames copied out so far
	slot_seq:     [MAX_FRAMES]u64,  // which frame each slot's readback holds (when finished)
	latest:       int,              // the slot holding the newest finished frame (-1: none)
	latest_seq:   u64,
	latest_ns:    u64,              // when it finished: only a fresh one is handed out at once
	users:        int,              // capture sessions on it (window streams)
	gpu_last:     Image,            // the newest frame, kept on the GPU for dma-buf recorders
	gpu_seq:      u64,              // ... which frame that is (counts up)
	gpu_ns:       u64,              // ... when it was drawn
	gone_after:   u64,              // unused: freed once the GPU passes this submission
}

@(private = "file")
output_stream := Stream{latest = -1}

@(private = "file")
window_streams: [dynamic]^Stream

@(private = "file")
dying: [dynamic]^Stream // unused window streams a submitted frame may still copy into

// The stream of the output.
stream_output :: proc() -> ^Stream {
	return &output_stream
}

// The stream of window `w`, made if needed. Its user (a capture session) releases it with
// stream_release.
stream_window_acquire :: proc(w: Window) -> ^Stream {
	for s in window_streams {
		if s.window == w {
			s.users += 1
			return s
		}
	}
	s := new(Stream)
	s^ = {window = w, latest = -1, users = 1}
	append(&window_streams, s)
	return s
}

stream_release :: proc(s: ^Stream) {
	if s == &output_stream do return
	s.users -= 1
	if s.users > 0 do return
	for x, i in window_streams do if x == s { ordered_remove(&window_streams, i); break }
	texture_release(s.texture)
	s.texture = {}
	if s.gpu_last.image != 0 do defer_destroy(s.gpu_last)
	s.gpu_last = {}
	s.gone_after = r.submitted
	append(&dying, s)
}

// A recorder is at work on `s`: keep drawing it for another second, and (`shm`: it takes
// shared memory) copying its frames out to host memory.
stream_touch :: proc(s: ^Stream, shm := true) {
	s.active_until = time_ns() + 1_000_000_000
	if shm do s.shm_until = s.active_until
}

// The newest finished frame of `s`, if it is recent and newer than `last_seq` (the newest a
// recorder already had). (After a pause the newest copy can be minutes old, from when a
// recorder last asked: then the next frame instead.)
stream_fresh :: proc(s: ^Stream, last_seq: u64) -> (slot: int, ok: bool) {
	if s.latest < 0 || time_ns() - s.latest_ns >= 50_000_000 || s.latest_seq <= last_seq do return -1, false
	return s.latest, true
}

// Copies `region` (x, y, w, h) of the frame in slot `slot` into a client's wl_shm buffer.
// False if the buffer does not fit (the caller tells the client the copy failed).
stream_copy :: proc(s: ^Stream, slot: int, buffer: ^wl.Resource, region: [4]i32) -> bool {
	rb := &s.readback[slot]
	x, y, w, h := region[0], region[1], region[2], region[3]
	if buffer == nil || x < 0 || y < 0 || x + w > i32(rb.size.x) || y + h > i32(rb.size.y) do return false
	b := wl.shmem_buffer_get(buffer)
	if b == nil || wl.shmem_buffer_get_width(b) != w || wl.shmem_buffer_get_height(b) != h do return false
	stride := int(wl.shmem_buffer_get_stride(b))
	dst := cast([^]u8)wl.shmem_buffer_get_data(b)
	row := int(w) * 4
	wl.shmem_buffer_begin_access(b)
	if stride == row && x == 0 && w == i32(rb.size.x) {
		copy(dst[:row * int(h)], rb.mapped[int(y) * row:][:row * int(h)]) // one block
	} else {
		for j in 0 ..< int(h) {
			src := (int(y) + j) * int(rb.size.x) * 4 + int(x) * 4
			copy(dst[j * stride:][:row], rb.mapped[src:][:row])
		}
	}
	wl.shmem_buffer_end_access(b)
	return true
}

// Is a recorder at work on `s`? (It asked within the last second, or a copy waits.)
@(private = "file")
stream_wanted :: proc(s: ^Stream) -> bool {
	return time_ns() < s.active_until || stream_shm_wanted(s) || image_copy_waiting(s, dma = true)
}

// ... one that takes shared memory, so frames are copied out to host memory?
@(private = "file")
stream_shm_wanted :: proc(s: ^Stream) -> bool {
	if time_ns() < s.shm_until do return true
	if s == &output_stream {
		for f in frames do if f.state == .Queued do return true
	}
	return image_copy_waiting(s, dma = false)
}

// A window a recorder captures, to be drawn alone this frame (window_draw.odin).
Capture_Target :: struct {
	window:  Window,
	texture: Texture_Handle,
	size:    [2]i32,
}

// The windows to draw for recorders this frame, each with the picture to draw it into (made
// or remade here at the window's current size; a new size is announced to the recorders).
capture_window_targets :: proc() -> []Capture_Target {
	out := make([dynamic]Capture_Target, context.temp_allocator)
	for s in window_streams {
		if !stream_wanted(s) || !window_is_mapped(s.window) do continue
		size := window_size(s.window)
		if size.x <= 0 || size.y <= 0 do continue
		if s.size != {u32(size.x), u32(size.y)} || texture_get(s.texture) == nil {
			texture_release(s.texture)
			s.texture = tube_texture_create(u32(size.x), u32(size.y), readable = true)
			resized := s.size != {} && s.size != {u32(size.x), u32(size.y)}
			s.size = {u32(size.x), u32(size.y)}
			if resized do image_copy_resized(s)
		}
		if texture_get(s.texture) == nil do continue
		append(&out, Capture_Target{s.window, s.texture, size})
	}
	return out[:]
}

// The size a capture of `s` has: the output's, or the window's (before its first frame:
// its current size).
stream_size :: proc(s: ^Stream) -> [2]i32 {
	if s == &output_stream do return comp.output_size
	if s.size != {} do return {i32(s.size.x), i32(s.size.y)}
	return window_size(s.window)
}

// ---------------------------------------------------------------------------- wlr-screencopy

Screencopy_State :: enum {
	Offered, // buffer events sent, waiting for copy
	Queued,  // the client gave a buffer: fill it with the next frame it has not had
	Done,    // ready or failed was sent: the client destroys it next
}

Screencopy_Frame :: struct {
	resource:    ^wl.Resource,
	manager:     ^Screencopy_Manager,
	region:      [4]i32, // x, y, w, h in output pixels
	state:       Screencopy_State,
	with_damage: bool,
	buffer:      ^wl.Resource,
	buffer_gone: wl.Listener, // the client destroyed the buffer before we filled it
}

// One per bound manager (a recorder): the newest frame it was given, so it is never given
// the same one twice.
Screencopy_Manager :: struct {
	last_seq: u64,
}

@(private = "file")
frames: [dynamic]^Screencopy_Frame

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
	stream_touch(&output_stream)
	// a finished frame this recorder has not had yet: now
	last := f.manager.last_seq if f.manager != nil else 0
	if slot, ok := stream_fresh(&output_stream, last); ok do frame_fill(f, slot)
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
	f.manager = (^Screencopy_Manager)(wl.resource_get_user_data(manager))
	stream_touch(&output_stream)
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
	context = base.g_context
	res := wl.resource_create(client, &wl.zwlr_screencopy_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &manager_impl, new(Screencopy_Manager), proc "c" (res: ^wl.Resource) {
		context = base.g_context
		m := (^Screencopy_Manager)(wl.resource_get_user_data(res))
		// a frame can outlive its manager: it then takes any frame
		for f in frames do if f.manager == m do f.manager = nil
		free(m)
	})
}

// Fills a queued frame's buffer from the output stream's slot `slot` and tells the client.
@(private = "file")
frame_fill :: proc(f: ^Screencopy_Frame, slot: int) {
	f.state = .Done
	if f.manager != nil do f.manager.last_seq = output_stream.latest_seq
	ok := f.buffer != nil && stream_copy(&output_stream, slot, f.buffer, f.region)
	if f.buffer != nil do wl.listener_detach(&f.buffer_gone)
	f.buffer = nil
	if !ok {
		wl.zwlr_screencopy_frame_v1_send_failed(f.resource)
		return
	}
	ts, _ := linux.clock_gettime(.MONOTONIC)
	wl.zwlr_screencopy_frame_v1_send_flags(f.resource, 0)
	if f.with_damage do wl.zwlr_screencopy_frame_v1_send_damage(f.resource, 0, 0, u32(f.region[2]), u32(f.region[3]))
	sec := u64(ts.time_sec)
	wl.zwlr_screencopy_frame_v1_send_ready(f.resource, u32(sec >> 32), u32(sec), u32(ts.time_nsec))
}

// ---------------------------------------------------------------------------- xdg-output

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
	image_copy_init()
}

screencopy_shutdown :: proc() {
	delete(frames)
	image_copy_shutdown()
	vk.DeviceWaitIdle(r.device)
	for &rb in output_stream.readback do readback_free(&rb)
	image_destroy(output_stream.gpu_last)
	output_stream = {latest = -1}
	for s in window_streams do append(&dying, s)
	clear(&window_streams)
	for s in dying {
		texture_release(s.texture)
		image_destroy(s.gpu_last)
		for &rb in s.readback do readback_free(&rb)
		free(s)
	}
	delete(window_streams)
	delete(dying)
}

// ---------------------------------------------------------------------------- the copy

// Is a recorder at work? (The main loop then renders at full rate instead of idling.)
screencopy_wanted :: proc() -> bool {
	if stream_wanted(&output_stream) do return true
	for s in window_streams do if stream_wanted(s) do return true
	return false
}

// Records, at the end of this frame, copies of the finished pictures recorders want into
// this slot's readback buffers: the output's (`image`, the swap image, in layout `from`) and
// each captured window's (drawn earlier in the frame: window_draw.odin). Leaves the swap
// image in TRANSFER_SRC_OPTIMAL and returns true if it copied it (the caller then hands it
// to the display from that layout).
screencopy_record :: proc(cmd: vk.CommandBuffer, image: vk.Image, from: vk.ImageLayout, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) -> bool {
	any := false // copied to host memory: the host needs to see it
	output := false
	shm, dma := stream_shm_wanted(&output_stream), image_copy_waiting(&output_stream, dma = true)
	if shm || dma {
		size := [2]u32{r.swap_extent.width, r.swap_extent.height}
		transition(cmd, image, from, .TRANSFER_SRC_OPTIMAL, src_stage, src_access, {.COPY}, {.TRANSFER_READ})
		output = true
		if shm && record_copy(cmd, &output_stream, image, size) {
			copy_image(cmd, &output_stream, image, size)
			any = true
		}
		if dma do image_copy_record_dma(cmd, &output_stream, image, size)
	}
	if image_copy_dma_active(&output_stream) {
		if !output {
			transition(cmd, image, from, .TRANSFER_SRC_OPTIMAL, src_stage, src_access, {.COPY}, {.TRANSFER_READ})
			output = true
		}
		keep_on_gpu(cmd, &output_stream, image, {r.swap_extent.width, r.swap_extent.height})
	}
	for s in window_streams {
		tex := texture_get(s.texture)
		if tex == nil || !stream_wanted(s) || !window_is_mapped(s.window) do continue
		size := [2]u32{tex.image.width, tex.image.height}
		w_shm, w_dma := stream_shm_wanted(s), image_copy_waiting(s, dma = true)
		keep := image_copy_dma_active(s)
		if !w_shm && !w_dma && !keep do continue
		// drawn this frame by the screen pass, which left it ready for sampling
		transition(cmd, tex.image.image, .SHADER_READ_ONLY_OPTIMAL, .TRANSFER_SRC_OPTIMAL,
			{.COLOR_ATTACHMENT_OUTPUT, .FRAGMENT_SHADER}, {.COLOR_ATTACHMENT_WRITE}, {.COPY}, {.TRANSFER_READ})
		if w_shm && record_copy(cmd, s, tex.image.image, size) {
			copy_image(cmd, s, tex.image.image, size)
			any = true
		}
		if w_dma do image_copy_record_dma(cmd, s, tex.image.image, size)
		if keep do keep_on_gpu(cmd, s, tex.image.image, size)
		transition(cmd, tex.image.image, .TRANSFER_SRC_OPTIMAL, .SHADER_READ_ONLY_OPTIMAL,
			{.COPY}, {}, {.FRAGMENT_SHADER}, {.SHADER_SAMPLED_READ})
	}
	if any {
		vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo {
			sType = .DEPENDENCY_INFO, memoryBarrierCount = 1,
			pMemoryBarriers = &vk.MemoryBarrier2 {
				sType = .MEMORY_BARRIER_2, srcStageMask = {.COPY}, srcAccessMask = {.TRANSFER_WRITE},
				dstStageMask = {.HOST}, dstAccessMask = {.HOST_READ},
			},
		})
	}
	return output
}

// Keeps a GPU copy of this frame of `s` (`src`, in TRANSFER_SRC_OPTIMAL), the picture a
// dma-buf recorder gets at once when it asks (comp_image_copy.odin).
@(private = "file")
keep_on_gpu :: proc(cmd: vk.CommandBuffer, s: ^Stream, src: vk.Image, size: [2]u32) {
	if s.gpu_last.image != 0 && (s.gpu_last.width != size.x || s.gpu_last.height != size.y) {
		defer_destroy(s.gpu_last)
		s.gpu_last = {}
	}
	fresh := s.gpu_last.image == 0
	if fresh {
		img, ok := image_try_create(size.x, size.y, COLOR_FORMAT, {.TRANSFER_SRC, .TRANSFER_DST}, {.COLOR})
		if !ok do return
		s.gpu_last = img
	}
	transition(cmd, s.gpu_last.image, .UNDEFINED if fresh else .TRANSFER_SRC_OPTIMAL, .TRANSFER_DST_OPTIMAL,
		{.COPY}, {.TRANSFER_READ}, {.COPY}, {.TRANSFER_WRITE})
	layers := vk.ImageSubresourceLayers{aspectMask = {.COLOR}, layerCount = 1}
	region := vk.ImageCopy{srcSubresource = layers, dstSubresource = layers, extent = {size.x, size.y, 1}}
	vk.CmdCopyImage(cmd, src, .TRANSFER_SRC_OPTIMAL, s.gpu_last.image, .TRANSFER_DST_OPTIMAL, 1, &region)
	transition(cmd, s.gpu_last.image, .TRANSFER_DST_OPTIMAL, .TRANSFER_SRC_OPTIMAL, {.COPY}, {.TRANSFER_WRITE}, {.COPY}, {.TRANSFER_READ})
	s.gpu_seq += 1
	s.gpu_ns = time_ns()
}

// Readies this slot's readback of `s` for a `size` picture; false if there is no memory.
@(private = "file")
record_copy :: proc(cmd: vk.CommandBuffer, s: ^Stream, image: vk.Image, size: [2]u32) -> bool {
	slot := r.frame_slot
	rb := &s.readback[slot]
	if rb.size != size {
		readback_free(rb) // (this slot's previous frame is finished: frame_begin waited for it)
		if s.latest == slot do s.latest = -1
		if !readback_alloc(rb, size.x, size.y) do return false
	}
	return true
}

@(private = "file")
copy_image :: proc(cmd: vk.CommandBuffer, s: ^Stream, image: vk.Image, size: [2]u32) {
	slot := r.frame_slot
	region := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {size.x, size.y, 1}}
	vk.CmdCopyImageToBuffer(cmd, image, .TRANSFER_SRC_OPTIMAL, s.readback[slot].buf, 1, &region)
	// this slot is being written again: it is not a finished frame until its fence says so
	if s.latest == slot do s.latest = -1
	s.seq += 1
	s.slot_seq[slot] = s.seq
}

// Frame slot `slot` is finished (frame_begin waited for its fence): each stream it holds a
// copy of has a new newest frame, and the recorders waiting for one get it.
screencopy_finish :: proc(slot: int) {
	if stream_finish(&output_stream, slot) {
		for f in frames do if f.state == .Queued && (f.manager == nil || f.manager.last_seq < output_stream.latest_seq) do frame_fill(f, slot)
		image_copy_finished(&output_stream, slot)
	}
	for s in window_streams do if stream_finish(s, slot) do image_copy_finished(s, slot)
	image_copy_poll() // dma-bufs this slot's frame copied into
	// unused window streams the GPU is done with
	if len(dying) > 0 {
		done: u64
		vk.GetSemaphoreCounterValue(r.device, r.timeline, &done)
		for i := len(dying) - 1; i >= 0; i -= 1 {
			s := dying[i]
			if s.gone_after > done do continue
			for &rb in s.readback do readback_free(&rb)
			free(s)
			unordered_remove(&dying, i)
		}
	}
}

@(private = "file")
stream_finish :: proc(s: ^Stream, slot: int) -> bool {
	seq := s.slot_seq[slot]
	if seq == 0 || seq <= s.latest_seq || s.readback[slot].buf == 0 do return false
	s.slot_seq[slot] = 0
	s.latest, s.latest_seq, s.latest_ns = slot, seq, time_ns()
	rb := &s.readback[slot]
	if !rb.coherent {
		vk.InvalidateMappedMemoryRanges(r.device, 1, &vk.MappedMemoryRange{sType = .MAPPED_MEMORY_RANGE, memory = rb.mem, size = vk.DeviceSize(vk.WHOLE_SIZE)})
	}
	return true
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
