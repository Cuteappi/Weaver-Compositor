// GPU time per render pass, with timestamp queries. WC_PROFILE=1 logs the averages once a
// second ("gpu: tubes 0.4 ms, reflection 1.1 ms, scene 4.2 ms ..."), for finding what costs.
//
// Each frame slot has its own query pool: stamps are written while its command buffer
// runs and read back the next time the slot comes round (after its fence), so reading
// never waits on the GPU.
package render

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import vk "vendor:vulkan"

PROF_MAX :: 1024

@(private = "file")
Prof :: struct {
	on:      bool,
	log:     bool, // WC_PROFILE=1: the per-second report (on is also set by the frame-rate overlay)
	ready:   bool, // the query pools exist
	last_ms: f64,  // GPU time of the latest measured frame, smoothed (the overlay)
	period:  f32, // ns per tick
	pools:   [MAX_FRAMES]vk.QueryPool,
	names:   [MAX_FRAMES][PROF_MAX]string,
	count:   [MAX_FRAMES]int,
	total:   f64,             // ms, since the last report
	sums:    map[string]f64,  // per label (a pass, or one material inside the scene pass)
	order:   [dynamic]string, // labels in the order first seen
	frames:  int,
	last_ns: u64,
	stats:   [MAX_FRAMES]vk.QueryPool, // fragment shader invocations per pass (0: unsupported)
	stat_names: [MAX_FRAMES][PROF_STATS]string,
	stat_count: [MAX_FRAMES]int,
	frags:   f64,                      // since the last report
	frag_sums: map[string]f64,
	vert_sums: map[string]f64,
	frag_frames: int,
}

PROF_STATS :: 16

@(private = "file")
prof: Prof

gpu_profile_init :: proc() {
	prof.log = os.get_env("WC_PROFILE", context.temp_allocator) == "1"
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(r.phys, &props)
	if props.limits.timestampPeriod == 0 {
		log.warn("gpu profile: this GPU has no timestamps")
		return
	}
	prof.period = props.limits.timestampPeriod
	for &p in prof.pools {
		info := vk.QueryPoolCreateInfo{sType = .QUERY_POOL_CREATE_INFO, queryType = .TIMESTAMP, queryCount = PROF_MAX}
		if vk.CreateQueryPool(r.device, &info, nil, &p) != .SUCCESS do return
	}
	prof.ready = true
	if !prof.log do return // (the overlay switches timing on when it opens: gpu_profile_enable)
	feats: vk.PhysicalDeviceFeatures
	vk.GetPhysicalDeviceFeatures(r.phys, &feats)
	if feats.pipelineStatisticsQuery {
		for &p in prof.stats {
			info := vk.QueryPoolCreateInfo{sType = .QUERY_POOL_CREATE_INFO, queryType = .PIPELINE_STATISTICS, queryCount = PROF_STATS, pipelineStatistics = {.VERTEX_SHADER_INVOCATIONS, .FRAGMENT_SHADER_INVOCATIONS}}
			if vk.CreateQueryPool(r.device, &info, nil, &p) != .SUCCESS do p = 0
		}
	}
	prof.on = true
	log.info("gpu profile: on (WC_PROFILE=1)")
}

// The frame-rate overlay wants the GPU's frame time: timestamps on (or back to WC_PROFILE).
gpu_profile_enable :: proc(want: bool) {
	if !prof.ready do return
	prof.on = prof.log || want
	for &c in prof.count do c = 0 // nothing stale gets read
	prof.last_ms = 0
}

// The GPU's time for a frame, smoothed (ms; 0 until measured).
gpu_frame_ms :: proc() -> f64 { return prof.last_ms }

gpu_profile_shutdown :: proc() {
	for p in prof.pools do if p != 0 do vk.DestroyQueryPool(r.device, p, nil)
	for p in prof.stats do if p != 0 do vk.DestroyQueryPool(r.device, p, nil)
	delete(prof.sums)
	delete(prof.frag_sums)
	delete(prof.vert_sums)
	delete(prof.order)
	prof = {}
}

// At the start of a frame's command buffer: collect what this slot measured last time,
// then reset its pool.
gpu_profile_begin :: proc(cmd: vk.CommandBuffer) {
	if !prof.on do return
	slot := r.frame_slot
	n := prof.count[slot]
	if n >= 2 {
		stamps: [PROF_MAX]u64
		if vk.GetQueryPoolResults(r.device, prof.pools[slot], 0, u32(n), size_of(stamps), &stamps, 8, {._64}) == .SUCCESS {
			for k in 1 ..< n {
				name := prof.names[slot][k]
				if name not_in prof.sums do append(&prof.order, name)
				prof.sums[name] += f64(stamps[k] - stamps[k - 1]) * f64(prof.period) / 1e6
			}
			ms := f64(stamps[n - 1] - stamps[0]) * f64(prof.period) / 1e6
			prof.total += ms
			prof.frames += 1
			prof.last_ms = ms if prof.last_ms == 0 else prof.last_ms * 0.9 + ms * 0.1
		}
	}
	if m := prof.stat_count[slot]; prof.stats[slot] != 0 && m >= 1 && n >= 2 {
		res: [PROF_STATS][2]u64 // per query: vertex, fragment shader invocations (bit order)
		if vk.GetQueryPoolResults(r.device, prof.stats[slot], 0, u32(m), size_of(res), &res, 16, {._64}) == .SUCCESS {
			for k in 0 ..< m {
				prof.frags += f64(res[k][1])
				prof.frag_sums[prof.stat_names[slot][k]] += f64(res[k][1])
				prof.vert_sums[prof.stat_names[slot][k]] += f64(res[k][0])
			}
			prof.frag_frames += 1
		}
	}
	now := time_ns()
	if now - prof.last_ns > 1_000_000_000 && prof.frames > 0 && !prof.log {
		clear(&prof.sums)
		clear(&prof.order)
		prof.total, prof.frames, prof.last_ns = 0, 0, now
	} else if now - prof.last_ns > 1_000_000_000 && prof.frames > 0 {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "gpu %.2f ms:", prof.total / f64(prof.frames))
		if prof.frag_frames > 0 {
			fmt.sbprintf(&sb, " [%.2f M fragments:", prof.frags / f64(prof.frag_frames) / 1e6)
			for name in ([]string{"tubes", "reflection", "scene", "resolve", "bloom", "post+ui"}) {
				if v, ok := prof.frag_sums[name]; ok do fmt.sbprintf(&sb, " %s %.2f/%.2fv", name, v / f64(prof.frag_frames) / 1e6, prof.vert_sums[name] / f64(prof.frag_frames) / 1e6)
			}
			strings.write_byte(&sb, ']')
		}
		for name in prof.order {
			v := prof.sums[name] / f64(prof.frames)
			if v >= 0.05 do fmt.sbprintf(&sb, " %s %.2f", name, v)
		}
		log.info(strings.to_string(sb))
		clear(&prof.sums)
		clear(&prof.order)
		prof.total, prof.frames, prof.last_ns = 0, 0, now
		prof.frags, prof.frag_frames = 0, 0
		clear(&prof.frag_sums)
		clear(&prof.vert_sums)
	}
	vk.CmdResetQueryPool(cmd, prof.pools[slot], 0, PROF_MAX)
	prof.count[slot] = 0
	prof.stat_count[slot] = 0
	if prof.stats[slot] != 0 {
		vk.CmdResetQueryPool(cmd, prof.stats[slot], 0, PROF_STATS)
		vk.CmdBeginQuery(cmd, prof.stats[slot], 0, {})
	}
	gpu_mark(cmd, "start")
}

// Marks the end of a whole pass (outside any render pass): its time, and how many fragment
// shader runs it took.
gpu_pass_mark :: proc(cmd: vk.CommandBuffer, name: string) {
	gpu_mark(cmd, name)
	slot := r.frame_slot
	if !prof.on || prof.stats[slot] == 0 do return
	k := prof.stat_count[slot]
	if k >= PROF_STATS - 1 do return
	vk.CmdEndQuery(cmd, prof.stats[slot], u32(k))
	prof.stat_names[slot][k] = name
	prof.stat_count[slot] = k + 1
	vk.CmdBeginQuery(cmd, prof.stats[slot], u32(k + 1), {})
}

// At the end of the frame's drawing: stop counting fragment shader runs.
gpu_profile_end :: proc(cmd: vk.CommandBuffer) {
	if !prof.on || prof.stats[r.frame_slot] == 0 do return
	vk.CmdEndQuery(cmd, prof.stats[r.frame_slot], u32(prof.stat_count[r.frame_slot]))
}

// Marks the end of the pass named `name` (the time since the previous mark is its cost).
gpu_mark :: proc(cmd: vk.CommandBuffer, name: string) {
	if !prof.on do return
	slot := r.frame_slot
	n := prof.count[slot]
	if n >= PROF_MAX do return
	vk.CmdWriteTimestamp2(cmd, {.ALL_COMMANDS}, prof.pools[slot], u32(n))
	prof.names[slot][n] = name
	prof.count[slot] = n + 1
}

gpu_profiling :: proc() -> bool { return prof.on }
