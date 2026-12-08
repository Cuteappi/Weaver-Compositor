// Procedural modelling kit for the booth: a mesh builder, primitives (bevelled boxes,
// lathes, rounded-rectangle lofts, tubes), and ambient occlusion baked into the vertices
// by casting rays against simple box occluders.
package core

import "core:math"
import "core:math/linalg"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"

Builder :: struct {
	vertices: [dynamic]Vertex,
	indices:  [dynamic]u32,
}

builder_make :: proc(allocator := context.temp_allocator) -> Builder {
	return {vertices = make([dynamic]Vertex, allocator), indices = make([dynamic]u32, allocator)}
}

// Appends `src` transformed by `xf` (rotation + translation + uniform-ish scale).
builder_merge :: proc(dst: ^Builder, src: Builder, xf: Mat4 = 1) {
	base := u32(len(dst.vertices))
	nm := linalg.transpose(linalg.inverse(linalg.matrix3_from_matrix4(xf)))
	for v in src.vertices {
		p := xf * Vec4{v.pos.x, v.pos.y, v.pos.z, 1}
		n := linalg.normalize0(nm * Vec3(v.normal))
		append(&dst.vertices, Vertex{pos = p.xyz, normal = n, uv = v.uv, occl = v.occl})
	}
	for i in src.indices do append(&dst.indices, base + i)
}

// ---------------------------------------------------------------------------- primitives

// Grid coordinates along one axis of a rounded box: dense around the rounded edges,
// at most `step` apart across the flat middle.
@(private = "file")
round_coords :: proc(h, r: f32, seg: int, step: f32) -> [dynamic]f32 {
	c := make([dynamic]f32, context.temp_allocator)
	for k in 0 ..< seg do append(&c, -h + r * (1 - math.cos(f32(k) / f32(seg) * math.PI * 0.5)))
	inner := 2 * (h - r)
	n := max(int(math.ceil(inner / step)), 1)
	for k in 0 ..= n do append(&c, -(h - r) + inner * f32(k) / f32(n))
	for k := seg - 1; k >= 0; k -= 1 do append(&c, h - r * (1 - math.cos(f32(k) / f32(seg) * math.PI * 0.5)))
	return c
}

// Box with rounded edges of radius r: every face is a grid whose points are pushed onto
// the rounded surface, so edges catch highlights and normals are exact.
prim_box :: proc(size: Vec3, r: f32 = 0.004, max_seg: int = 3, step: f32 = 0.08) -> Builder {
	b := builder_make()
	h := size * 0.5
	rr := min(r, min(h.x, min(h.y, h.z)) * 0.95)
	// rounding steps by the radius: a 1 mm rounding is under a pixel from anywhere in the
	// booth, and a tiny box with the full grid is ~600 triangles; the GPU shades a 2x2 block
	// of pixels for every triangle, however small, so sub-pixel triangles cost a lot
	seg := clamp(int(math.ceil(rr / 0.002)), 1, max_seg)
	inner := h - rr
	faces := [6][3]int{{0, 1, 2}, {0, 1, 2}, {1, 2, 0}, {1, 2, 0}, {2, 0, 1}, {2, 0, 1}} // normal axis, u, v
	for f, fi in faces {
		axis, ua, va := f[0], f[1], f[2]
		sgn := f32(1) if fi % 2 == 0 else -1
		cu := round_coords(h[ua], rr, seg, step)
		cv := round_coords(h[va], rr, seg, step)
		base := u32(len(b.vertices))
		for v, j in cv {
			for u, i in cu {
				p: Vec3
				p[axis] = sgn * h[axis]
				p[ua] = u
				p[va] = v
				in_ := Vec3{clamp(p.x, -inner.x, inner.x), clamp(p.y, -inner.y, inner.y), clamp(p.z, -inner.z, inner.z)}
				n := linalg.normalize(p - in_)
				append(&b.vertices, Vertex{pos = in_ + n * rr, normal = n, uv = {f32(i) / f32(len(cu) - 1), f32(j) / f32(len(cv) - 1)}})
			}
		}
		w := u32(len(cu))
		for j in 0 ..< u32(len(cv) - 1) {
			for i in 0 ..< w - 1 {
				a := base + j * w + i
				if sgn > 0 == (axis != 1) {
					append(&b.indices, a, a + 1, a + w + 1, a, a + w + 1, a + w)
				} else {
					append(&b.indices, a, a + w + 1, a + 1, a, a + w, a + w + 1)
				}
			}
		}
	}
	return b
}

// Surface of revolution around +Y. `profile` is (radius, y), walked so that the outside
// of the surface is on the right of the walking direction.
prim_lathe :: proc(profile: []Vec2, max_segments: int = 24) -> Builder {
	b := builder_make()
	n := len(profile)
	// segments by size (one per ~3.5 mm of circumference, at least 8): small turned parts
	// (knob caps, screws, bulb rings) would otherwise be dozens of sub-pixel triangles
	radius: f32
	for p in profile do radius = max(radius, p.x)
	segments := clamp(int(math.ceil(math.TAU * radius / 0.0035)), 8, max_segments)
	for p, i in profile {
		d := profile[min(i + 1, n - 1)] - profile[max(i - 1, 0)]
		n2 := linalg.normalize0(Vec2{d.y, -d.x})
		for k in 0 ..= segments {
			a := f32(k) / f32(segments) * math.TAU
			c, s := math.cos(a), math.sin(a)
			append(&b.vertices, Vertex {
				pos = {p.x * c, p.y, p.x * s}, normal = {n2.x * c, n2.y, n2.x * s},
				uv = {f32(k) / f32(segments), f32(i) / f32(max(n - 1, 1))},
			})
		}
	}
	ring := u32(segments + 1)
	for i in 0 ..< u32(n - 1) {
		for k in 0 ..< u32(segments) {
			a := i * ring + k
			append(&b.indices, a, a + ring, a + ring + 1, a, a + ring + 1, a + 1)
		}
	}
	return b
}

// One cross-section of a loft: a rounded rectangle at depth z.
Contour :: struct {
	center: Vec2,
	half:   Vec2,
	radius: f32,
	z:      f32,
	hard:   bool, // a crease: shading does not blend across this contour
	chamfer: bool, // corners cut straight at 45 degrees instead of rounded
	// > 0: the contour follows the edge of a CRT faceplate of this bulge (tube_bulge_z),
	// level with z at the middle of each side and dome / 2 further back at the corners,
	// the way a tube's bezel curves back with the glass behind it
	dome:   f32,
}

// How far a point of contour c sits behind c.z when it follows a dome's edge (Contour.dome).
@(private = "file")
contour_dome_z :: proc(c: Contour, p: Vec2) -> f32 {
	if c.dome == 0 do return 0
	e := (p - c.center) / c.half
	return -c.dome * 0.5 * (clamp(e.x * e.x + e.y * e.y, 1, 2) - 1)
}

LOFT_CORNER :: 5  // points per rounded corner
LOFT_EDGE   :: 6  // points along each straight edge

@(private = "file")
contour_points :: proc(c: Contour) -> (pts: [dynamic]Vec3, nrm: [dynamic]Vec2) {
	pts = make([dynamic]Vec3, context.temp_allocator)
	nrm = make([dynamic]Vec2, context.temp_allocator)
	r := min(c.radius, min(c.half.x, c.half.y))
	inner := c.half - r
	corners := [4]Vec2{{1, 1}, {-1, 1}, {-1, -1}, {1, -1}} // CCW from top-right
	for q in 0 ..< 4 {
		start_angle := f32(q) * math.PI * 0.5
		cc := c.center + inner * corners[q]
		for k in 0 ..< LOFT_CORNER {
			a := start_angle + f32(k) / f32(LOFT_CORNER - 1) * math.PI * 0.5
			dir := Vec2{math.cos(a), math.sin(a)}
			p := cc + dir * r
			if c.chamfer {
				// the same points, on the straight cut between the corner's ends
				t := f32(k) / f32(LOFT_CORNER - 1)
				d0 := Vec2{math.cos(start_angle), math.sin(start_angle)}
				d1 := Vec2{math.cos(start_angle + math.PI * 0.5), math.sin(start_angle + math.PI * 0.5)}
				p = cc + linalg.lerp(d0, d1, t) * r
				if k > 0 && k < LOFT_CORNER - 1 do dir = linalg.normalize(d0 + d1)
			}
			append(&pts, Vec3{p.x, p.y, c.z + contour_dome_z(c, p)})
			append(&nrm, dir)
		}
		// straight edge to the next corner
		nq := (q + 1) % 4
		next_cc := c.center + inner * corners[nq]
		end_dir := Vec2{math.cos(start_angle + math.PI * 0.5), math.sin(start_angle + math.PI * 0.5)}
		for k in 1 ..< LOFT_EDGE {
			t := f32(k) / f32(LOFT_EDGE)
			p := linalg.lerp(cc, next_cc, t) + end_dir * r
			append(&pts, Vec3{p.x, p.y, c.z + contour_dome_z(c, p)})
			append(&nrm, end_dir)
		}
	}
	return
}

// Lofts a run of rounded-rectangle contours (a "rounded-rect lathe"). Contours are walked
// so the outside is on the left in (outward, z): e.g. hole edge -> front face -> outer
// rim -> back along the side. Normals are smoothed within runs between hard contours.
prim_loft :: proc(contours: []Contour, cap_last := false) -> Builder {
	b := builder_make()
	run_start := 0
	for ci in 0 ..< len(contours) {
		end_run := ci == len(contours) - 1 || contours[ci].hard && ci > run_start
		if !end_run do continue
		run := builder_make()
		for c in contours[run_start:ci + 1] {
			pts, _ := contour_points(c)
			for p, k in pts do append(&run.vertices, Vertex{pos = p, uv = {f32(k) / f32(len(pts)), c.z}})
		}
		m := u32(4 * (LOFT_CORNER + LOFT_EDGE - 1))
		rings := u32(ci + 1 - run_start)
		for i in 0 ..< rings - 1 {
			for k in 0 ..< m {
				a := i * m + k
				a1 := i * m + (k + 1) % m
				bb := a + m
				b1 := a1 + m
				append(&run.indices, a, bb, a1, a1, bb, b1)
			}
		}
		smooth_normals_builder(&run)
		builder_merge(&b, run)
		run_start = ci
	}
	if cap_last {
		c := contours[len(contours) - 1]
		pts, _ := contour_points(c)
		base := u32(len(b.vertices))
		append(&b.vertices, Vertex{pos = {c.center.x, c.center.y, c.z}, normal = {0, 0, -1}})
		for p in pts do append(&b.vertices, Vertex{pos = p, normal = {0, 0, -1}})
		m := u32(len(pts))
		for k in 0 ..< m do append(&b.indices, base, base + 1 + (k + 1) % m, base + 1 + k)
	}
	return b
}

smooth_normals_builder :: proc(b: ^Builder) {
	for &v in b.vertices do v.normal = {}
	for i := 0; i < len(b.indices); i += 3 {
		a, c, d := b.indices[i], b.indices[i + 1], b.indices[i + 2]
		n := linalg.cross(b.vertices[c].pos - b.vertices[a].pos, b.vertices[d].pos - b.vertices[a].pos)
		b.vertices[a].normal += n
		b.vertices[c].normal += n
		b.vertices[d].normal += n
	}
	for &v in b.vertices do v.normal = linalg.normalize0(v.normal)
}

// A round tube along a path (cables, handles, wire cages, neon).
prim_tube :: proc(points: []Vec3, radius: f32, sides: int = 8, closed := false) -> Builder {
	b := builder_make()
	n := len(points)
	ref := Vec3{0, 0, 1}
	t0 := linalg.normalize(points[min(1, n - 1)] - points[0])
	if abs(linalg.dot(t0, ref)) > 0.9 do ref = {1, 0, 0}
	for p, i in points {
		prev := points[max(i - 1, 0)] if !closed else points[(i - 1 + n) % n]
		next := points[min(i + 1, n - 1)] if !closed else points[(i + 1) % n]
		tangent := linalg.normalize(next - prev)
		side := linalg.normalize0(linalg.cross(tangent, ref))
		if side == {} do side = linalg.normalize(linalg.cross(tangent, Vec3{0, 1, 0.1}))
		up := linalg.cross(side, tangent)
		ref = up
		for k in 0 ..= sides {
			a := f32(k) / f32(sides) * math.TAU
			dir := side * math.cos(a) + up * math.sin(a)
			append(&b.vertices, Vertex{pos = p + dir * radius, normal = dir, uv = {f32(k) / f32(sides), f32(i) / f32(max(n - 1, 1))}})
		}
	}
	ring := u32(sides + 1)
	segs := u32(n - 1) if !closed else u32(n)
	for i in 0 ..< segs {
		i1 := (i + 1) % u32(n)
		for k in 0 ..< u32(sides) {
			a := i * ring + k
			c := i1 * ring + k
			append(&b.indices, a, c, c + 1, a, c + 1, a + 1)
		}
	}
	return b
}

// A flat rectangle in XY facing +Z (w x h), subdivided; `bulge` pushes the middle forward
// like the glass of a CRT.
// A w x h panel in the xy plane facing +z, bulging `bulge` towards +z at the centre. The
// default bulge is a cushion (every edge flat); `dome` makes it a CRT faceplate instead:
// tube_bulge_z, the corners furthest back, so the picture bows the way a tube's does.
prim_panel :: proc(w, h: f32, nx: int = 1, ny: int = 1, bulge: f32 = 0, dome := false) -> Builder {
	b := builder_make()
	for j in 0 ..= ny {
		for i in 0 ..= nx {
			u := f32(i) / f32(nx)
			v := f32(j) / f32(ny)
			x, y := (u - 0.5) * w, (0.5 - v) * h
			ex, ey := u * 2 - 1, v * 2 - 1
			z := bulge * (1 - ex * ex) * (1 - ey * ey)
			// d z / dx, d z / dy for the normal
			dzx := bulge * (-2 * ex) * (1 - ey * ey) * 2 / w
			dzy := -bulge * (1 - ex * ex) * (-2 * ey) * 2 / h
			if dome {
				z = tube_bulge_z(bulge, ex, ey)
				dzx = -bulge * ex * 2 / w
				dzy = bulge * ey * 2 / h
			}
			append(&b.vertices, Vertex{pos = {x, y, z}, normal = linalg.normalize(Vec3{-dzx, -dzy, 1}), uv = {u, v}})
		}
	}
	w1 := u32(nx + 1)
	for j in 0 ..< u32(ny) {
		for i in 0 ..< u32(nx) {
			a := j * w1 + i
			append(&b.indices, a, a + w1, a + w1 + 1, a, a + w1 + 1, a + 1)
		}
	}
	return b
}

// A CRT faceplate's depth at (ex, ey) in -1..1: a dome, like a real tube's face. `bulge`
// forward at the centre, half that at the middle of each edge, level with its base at
// the corners: the corners recede, so the picture's edges and everything near them bow
// outward (barrel), the way a CRT looks. The glass, the phosphor and the pointer's ray
// (tiling.odin screen_uv) all use it.
tube_bulge_z :: proc(bulge, ex, ey: f32) -> f32 {
	return bulge * (1 - (ex * ex + ey * ey) * 0.5)
}

// A ring of points (for closed tubes such as rings, rims, cage hoops).
circle_points :: proc(center: Vec3, radius: f32, axis_u, axis_v: Vec3, n: int) -> []Vec3 {
	pts := make([]Vec3, n, context.temp_allocator)
	for i in 0 ..< n {
		a := f32(i) / f32(n) * math.TAU
		pts[i] = center + (axis_u * math.cos(a) + axis_v * math.sin(a)) * radius
	}
	return pts
}

// Common lathe profiles.
knob_profile :: proc(r, h: f32) -> []Vec2 {
	p := make([]Vec2, 8, context.temp_allocator)
	p[0] = {0, h}
	p[1] = {r * 0.8, h}
	p[2] = {r * 0.95, h * 0.95}
	p[3] = {r, h * 0.82}
	p[4] = {r, h * 0.15}
	p[5] = {r * 1.12, h * 0.1}
	p[6] = {r * 1.12, 0}
	p[7] = {r * 1.12, -0.002}
	return p
}

// ---------------------------------------------------------------------------- baked AO

Occluder :: struct {
	center: Vec3,
	axes:   [3]Vec3, // unit axes
	half:   Vec3,
	radius: f32,     // bounding sphere
}

occluder_make :: proc(xf: Mat4, size: Vec3) -> Occluder {
	o: Occluder
	o.center = (xf * Vec4{0, 0, 0, 1}).xyz
	for i in 0 ..< 3 {
		col := xf[i].xyz // column i: the box's i-th axis
		l := linalg.length(col)
		o.axes[i] = col / l
		o.half[i] = size[i] * 0.5 * l
	}
	o.radius = linalg.length(o.half)
	return o
}

@(private = "file")
ray_obb :: proc(o: ^Occluder, origin, dir: Vec3, max_t: f32) -> (t: f32, hit: bool) {
	d := origin - o.center
	t0, t1 := f32(-1e9), f32(1e9)
	for i in 0 ..< 3 {
		e := linalg.dot(o.axes[i], d)
		f := linalg.dot(o.axes[i], dir)
		if abs(f) < 1e-6 {
			if abs(e) > o.half[i] do return 0, false
			continue
		}
		a := (-o.half[i] - e) / f
		bb := (o.half[i] - e) / f
		if a > bb do a, bb = bb, a
		t0 = max(t0, a)
		t1 = min(t1, bb)
		if t0 > t1 do return 0, false
	}
	if t0 < 0 || t0 > max_t do return 0, false // starting inside (self) or too far
	return t0, true
}

AO_DIRS :: 14

// Bakes occlusion into every vertex of `b` (whose positions are local; `xf` maps them to
// the world the occluders live in). The street (y = 0) also occludes.
bake_ao :: proc(b: ^Builder, occluders: []Occluder, xf: Mat4 = 1, reach: f32 = 0.32, floor_y: f32 = 0) {
	task := AO_Task{b.vertices[:], xf}
	bake_ao_all({task}, occluders, "")
}

// A run of vertices to bake, and the transform from their space to the occluders' world.
AO_Task :: struct {
	verts: []Vertex,
	xf:    Mat4,
}

AO_CACHE_VERSION :: 1

// Bakes every task in one pass spread over all CPU cores (threads take 2048-vertex pieces
// from a shared counter, so big and small meshes balance out). The result is cached in
// `cache_path`, keyed by a hash of every input: unchanged geometry loads instantly.
bake_ao_all :: proc(tasks: []AO_Task, occluders: []Occluder, cache_path: string) -> (from_cache: bool) {
	total := 0
	for t in tasks do total += len(t.verts)
	if total == 0 do return

	key := u64(0xcbf29ce484222325) + AO_CACHE_VERSION
	for t in tasks {
		for v in t.verts {
			pn := [6]f32{v.pos.x, v.pos.y, v.pos.z, v.normal.x, v.normal.y, v.normal.z}
			key = hash.fnv64a(mem.slice_to_bytes(pn[:]), key)
		}
		xf := t.xf
		key = hash.fnv64a(mem.ptr_to_bytes(&xf), key)
	}
	if len(occluders) > 0 do key = hash.fnv64a(mem.slice_to_bytes(occluders), key)

	if cache_path != "" {
		if data, err := os.read_entire_file(cache_path, context.temp_allocator); err == nil && len(data) == 12 + total * 4 {
			if (^u64)(raw_data(data))^ == key && int((^u32)(&data[8])^) == total {
				values := ([^]f32)(&data[12])
				i := 0
				for t in tasks {
					for &v in t.verts {
						v.occl = values[i]
						i += 1
					}
				}
				return true
			}
		}
	}

	// pieces of at most 2048 vertices, pulled by the worker threads
	Piece :: struct {
		verts: []Vertex,
		xf:    Mat4,
	}
	pieces := make([dynamic]Piece, context.temp_allocator)
	for t in tasks {
		for lo := 0; lo < len(t.verts); lo += 2048 {
			append(&pieces, Piece{t.verts[lo:min(lo + 2048, len(t.verts))], t.xf})
		}
	}
	Shared :: struct {
		pieces:    []Piece,
		occluders: []Occluder,
		next:      int, // atomic
	}
	shared := Shared{pieces[:], occluders, 0}
	cores := clamp(os.get_processor_core_count(), 1, 32)
	threads := make([]^thread.Thread, cores, context.temp_allocator)
	for i in 0 ..< cores {
		// each thread gets its own default context (and so its own temp allocator)
		threads[i] = thread.create(proc(t: ^thread.Thread) {
			sh := (^Shared)(t.data)
			for {
				i := sync.atomic_add(&sh.next, 1)
				if i >= len(sh.pieces) do break
				p := sh.pieces[i]
				bake_ao_range(p.verts, sh.occluders, p.xf, 0.32, 0)
				free_all(context.temp_allocator)
			}
		})
		threads[i].data = &shared
		thread.start(threads[i])
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}

	if cache_path != "" {
		data := make([]u8, 12 + total * 4, context.temp_allocator)
		(^u64)(raw_data(data))^ = key
		(^u32)(&data[8])^ = u32(total)
		values := ([^]f32)(&data[12])
		i := 0
		for t in tasks {
			for v in t.verts {
				values[i] = v.occl
				i += 1
			}
		}
		os.make_directory_all(filepath.dir(cache_path))
		tmp := strings.concatenate({cache_path, ".tmp"}, context.temp_allocator)
		if os.write_entire_file(tmp, data) == nil do os.rename(tmp, cache_path)
	}
	return false
}

@(private = "file")
bake_ao_range :: proc(verts: []Vertex, occluders: []Occluder, xf: Mat4, reach, floor_y: f32) {
	dirs: [AO_DIRS]Vec3
	for i in 0 ..< AO_DIRS {
		// cosine-weighted hemisphere around +Z (Fibonacci spiral)
		u := (f32(i) + 0.5) / AO_DIRS
		r := math.sqrt(u)
		a := f32(i) * 2.399963
		dirs[i] = {r * math.cos(a), r * math.sin(a), math.sqrt(1 - u)}
	}
	nm := linalg.matrix3_from_matrix4(xf)
	// only occluders that can be within reach of this range of vertices
	lo, hi := Vec3{max(f32), max(f32), max(f32)}, Vec3{min(f32), min(f32), min(f32)}
	for v in verts {
		p := (xf * Vec4{v.pos.x, v.pos.y, v.pos.z, 1}).xyz
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	box_c := (lo + hi) * 0.5
	box_r := linalg.length(hi - lo) * 0.5
	candidates := make([dynamic]^Occluder, context.temp_allocator)
	for &o in occluders {
		if linalg.length(o.center - box_c) < o.radius + box_r + reach do append(&candidates, &o)
	}
	near := make([dynamic]^Occluder, context.temp_allocator)
	for &v in verts {
		p := (xf * Vec4{v.pos.x, v.pos.y, v.pos.z, 1}).xyz
		n := linalg.normalize0(nm * Vec3(v.normal))
		if n == {} do continue
		origin := p + n * 0.003
		clear(&near)
		for o in candidates {
			if linalg.length(o.center - origin) < o.radius + reach do append(&near, o)
		}
		tx := linalg.normalize(linalg.cross(n, Vec3{0, 1, 0} if abs(n.y) < 0.9 else Vec3{1, 0, 0}))
		ty := linalg.cross(n, tx)
		occ := f32(0)
		for d in dirs {
			dir := tx * d.x + ty * d.y + n * d.z
			best := reach
			if dir.y < -1e-4 {
				t := (floor_y - origin.y) / dir.y
				if t > 0 && t < best do best = t
			}
			for o in near {
				if t, hit := ray_obb(o, origin, dir, best); hit do best = t
			}
			if best < reach do occ += 1 - best / reach
		}
		v.occl = max(v.occl, occ / AO_DIRS)
	}
}

// ---------------------------------------------------------------------------- level of detail

// A coarser copy of `src` for viewing from afar (vertex clustering): space is cut into cubes
// of side `cell`, the vertices in one cube that face roughly the same way (the same of six
// axis directions) become one vertex at their average, and the triangles left with two
// corners in the same vertex vanish. A rounded edge a few millimetres wide becomes a
// chamfer, a fine grid on a flat face a few big triangles. From the overview a pixel
// covers ~3.5 mm, so with `cell` below that nothing visibly changes, but the GPU stops
// paying for triangles smaller than a pixel (it shades a 2x2 block of pixels for every
// triangle, however small, and sets each one up). UVs are averaged too: fine for the
// materials that work from the world position, not for textured ones.
builder_decimate :: proc(src: ^Builder, cell: f32, allocator := context.allocator) -> Builder {
	Cluster :: struct {
		pos, normal: Vec3,
		uv:          Vec2,
		occl:        f32,
		n:           f32,
	}
	Key :: [4]i32
	ids := make(map[Key]u32, len(src.vertices) / 2, context.temp_allocator)
	clusters := make([dynamic]Cluster, 0, len(src.vertices) / 2, context.temp_allocator)
	remap := make([]u32, len(src.vertices), context.temp_allocator)
	for v, i in src.vertices {
		n := Vec3(v.normal)
		a := Vec3{abs(n.x), abs(n.y), abs(n.z)}
		dir := i32(0) if a.x >= a.y && a.x >= a.z else 2 if a.y >= a.z else 4
		if n[dir / 2] < 0 do dir += 1
		k := Key{i32(math.floor(v.pos.x / cell)), i32(math.floor(v.pos.y / cell)), i32(math.floor(v.pos.z / cell)), dir}
		id, found := ids[k]
		if !found {
			id = u32(len(clusters))
			ids[k] = id
			append(&clusters, Cluster{})
		}
		c := &clusters[id]
		c.pos += Vec3(v.pos)
		c.normal += n
		c.uv += Vec2(v.uv)
		c.occl += v.occl
		c.n += 1
		remap[i] = id
	}
	out := Builder{vertices = make([dynamic]Vertex, 0, len(clusters), allocator), indices = make([dynamic]u32, allocator)}
	for c in clusters {
		append(&out.vertices, Vertex{pos = c.pos / c.n, normal = linalg.normalize0(c.normal), uv = c.uv / c.n, occl = c.occl / c.n})
	}
	for t := 0; t + 2 < len(src.indices); t += 3 {
		a, b, c := remap[src.indices[t]], remap[src.indices[t + 1]], remap[src.indices[t + 2]]
		if a == b || b == c || a == c do continue
		append(&out.indices, a, b, c)
	}
	return out
}
