// Procedural geometry: icospheres, quads, boxes, beams, tubes.
package wc

import "core:math"
import "core:math/linalg"

@(private = "file")
Edge_Key :: struct {
	a, b: u32,
}

// Unit icosphere. `subdiv` 0 = 20 triangles; each level multiplies by 4.
icosphere :: proc(subdiv: int, allocator := context.allocator) -> (positions: [dynamic]Vec3, indices: [dynamic]u32) {
	context.allocator = allocator
	t := (1 + math.sqrt(f32(5))) / 2
	base := [12]Vec3 {
		{-1, t, 0}, {1, t, 0}, {-1, -t, 0}, {1, -t, 0},
		{0, -1, t}, {0, 1, t}, {0, -1, -t}, {0, 1, -t},
		{t, 0, -1}, {t, 0, 1}, {-t, 0, -1}, {-t, 0, 1},
	}
	for p in base do append(&positions, linalg.normalize(p))
	append(&indices,
		0, 11, 5, 0, 5, 1, 0, 1, 7, 0, 7, 10, 0, 10, 11,
		1, 5, 9, 5, 11, 4, 11, 10, 2, 10, 7, 6, 7, 1, 8,
		3, 9, 4, 3, 4, 2, 3, 2, 6, 3, 6, 8, 3, 8, 9,
		4, 9, 5, 2, 4, 11, 6, 2, 10, 8, 6, 7, 9, 8, 1)

	for _ in 0 ..< subdiv {
		cache := make(map[Edge_Key]u32, context.temp_allocator)
		midpoint := proc(a, b: u32, positions: ^[dynamic]Vec3, cache: ^map[Edge_Key]u32) -> u32 {
			key := Edge_Key{min(a, b), max(a, b)}
			if idx, ok := cache[key]; ok do return idx
			append(positions, linalg.normalize((positions[a] + positions[b]) * 0.5))
			idx := u32(len(positions) - 1)
			cache[key] = idx
			return idx
		}
		next: [dynamic]u32
		for i := 0; i < len(indices); i += 3 {
			a, b, c := indices[i], indices[i + 1], indices[i + 2]
			ab := midpoint(a, b, &positions, &cache)
			bc := midpoint(b, c, &positions, &cache)
			ca := midpoint(c, a, &positions, &cache)
			append(&next, a, ab, ca, b, bc, ab, c, ca, bc, ab, bc, ca)
		}
		delete(indices)
		indices = next
	}
	return
}

sphere_mesh :: proc(subdiv: int) -> Mesh {
	positions, indices := icosphere(subdiv, context.temp_allocator)
	vertices := make([]Vertex, len(positions), context.temp_allocator)
	for p, i in positions {
		u := 0.5 + math.atan2(p.z, p.x) / math.TAU
		v := 0.5 - math.asin(p.y) / math.PI
		vertices[i] = {pos = p, normal = p, uv = {u, v}}
	}
	return mesh_create(vertices, indices[:])
}

Crater :: struct {
	dir:    Vec3,
	radius: f32, // angular radius (radians)
	depth:  f32,
}

// Unit quad in the XY plane facing +Z, centred at the origin. uv (0,0) is top-left, as
// in a client buffer.
quad_mesh :: proc() -> Mesh {
	vertices := []Vertex {
		{pos = {-0.5, 0.5, 0}, normal = {0, 0, 1}, uv = {0, 0}},
		{pos = {0.5, 0.5, 0}, normal = {0, 0, 1}, uv = {1, 0}},
		{pos = {0.5, -0.5, 0}, normal = {0, 0, 1}, uv = {1, 1}},
		{pos = {-0.5, -0.5, 0}, normal = {0, 0, 1}, uv = {0, 1}},
	}
	indices := []u32{0, 3, 2, 0, 2, 1}
	return mesh_create(vertices, indices)
}

// Open cone along +Y from radius `bottom` at y=0 to `top` at y=1. uv.y = 0 at the bottom.
beam_mesh :: proc(bottom, top: f32, segments: int) -> Mesh {
	vertices := make([dynamic]Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for i in 0 ..= segments {
		a := f32(i) / f32(segments) * math.TAU
		dir := Vec3{math.cos(a), 0, math.sin(a)}
		u := f32(i) / f32(segments)
		append(&vertices, Vertex{pos = dir * bottom, normal = dir, uv = {u, 0}})
		append(&vertices, Vertex{pos = dir * top + {0, 1, 0}, normal = dir, uv = {u, 1}})
	}
	for i in 0 ..< u32(segments) {
		b := i * 2
		append(&indices, b, b + 1, b + 3, b, b + 3, b + 2)
	}
	return mesh_create(vertices[:], indices[:])
}

// Unit cube centred at the origin, one quad per face (flat normals). uv spans each face.
box_mesh :: proc() -> Mesh {
	vertices := make([dynamic]Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	faces := [6][3]Vec3 { // normal, u axis, v axis
		{{1, 0, 0}, {0, 0, -1}, {0, 1, 0}},
		{{-1, 0, 0}, {0, 0, 1}, {0, 1, 0}},
		{{0, 1, 0}, {1, 0, 0}, {0, 0, -1}},
		{{0, -1, 0}, {1, 0, 0}, {0, 0, 1}},
		{{0, 0, 1}, {1, 0, 0}, {0, 1, 0}},
		{{0, 0, -1}, {-1, 0, 0}, {0, 1, 0}},
	}
	for f in faces {
		n, u, v := f[0], f[1], f[2]
		b := u32(len(vertices))
		corners := [4]Vec2{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}
		for c in corners {
			append(&vertices, Vertex{pos = (n + u * c.x + v * c.y) * 0.5, normal = n, uv = {c.x * 0.5 + 0.5, 0.5 - c.y * 0.5}})
		}
		append(&indices, b, b + 1, b + 2, b, b + 2, b + 3)
	}
	return mesh_create(vertices[:], indices[:])
}

// A round tube following `points` (world space), e.g. a sagging cable.
tube_mesh :: proc(points: []Vec3, radius: f32, sides: int) -> Mesh {
	vertices := make([dynamic]Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	n := len(points)
	ref := Vec3{0, 0, 1}
	for p, i in points {
		tangent := linalg.normalize(points[min(i + 1, n - 1)] - points[max(i - 1, 0)])
		if abs(linalg.dot(tangent, ref)) > 0.95 do ref = {1, 0, 0}
		side := linalg.normalize(linalg.cross(tangent, ref))
		up := linalg.cross(side, tangent)
		ref = up // parallel transport keeps the rings from twisting
		for k in 0 ..= sides {
			a := f32(k) / f32(sides) * math.TAU
			dir := side * math.cos(a) + up * math.sin(a)
			append(&vertices, Vertex{pos = p + dir * radius, normal = dir, uv = {f32(k) / f32(sides), f32(i) / f32(n - 1)}})
		}
	}
	ring := u32(sides + 1)
	for i in 0 ..< u32(n - 1) {
		for k in 0 ..< u32(sides) {
			a := i * ring + k
			b := a + ring
			append(&indices, a, b, b + 1, a, b + 1, a + 1)
		}
	}
	return mesh_create(vertices[:], indices[:])
}
