// The renderer sits below the compositor and the shell, so it never calls up into them.
// The few things it does on their behalf, they hand it here (main.odin render_hooks).
package render

import vk "vendor:vulkan"

Hooks :: struct {
	// at shutdown, with the device idle: the shell frees the GPU things it made (meshes...)
	scene_teardown: proc(),
	// a recorder wants frames (wlr-screencopy, wayland/comp_screencopy.odin): record a copy of
	// the finished image (in layout `from`) and say whether it did; then, when that frame
	// slot comes round again (its fence passed), hand the copies over
	capture_record: proc(cmd: vk.CommandBuffer, image: vk.Image, from: vk.ImageLayout, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) -> bool,
	capture_finish: proc(slot: int),
	// a frame the screenshot tool asked for (r.screenshot_capture), as BGRA pixels it now owns
	frame_captured: proc(bgra: []u8, w, h: u32),
	// while waiting for the GPU to finish a frame: handle what clients sent meanwhile (the
	// wait is most of a GPU-bound frame; a recorder's requests are answered in it)
	wait_dispatch: proc(),
}

hooks: Hooks
