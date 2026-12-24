/*
Lines, arrows and simple shapes in the world, for developers: forces, positions, sizes, paths...

	debug_draw.arrow(lines, plane.position, lift * scale, {0.2, 1, 0.2})
	debug_draw.sphere(lines, center, 2, {1, 1, 1})
	...
	debug_draw.draw(lines, frame, depth, camera_matrix, camera_position) // after everything else in the world

Nothing is kept: add what you want to see again every frame.

Lines and points are as thick on the screen from any distance. What is behind something else is still visible, but faint, as
most of what you want to know about is inside of something.

Positions are in f64 meters, in any axes, and only become f32 when they are relative to the camera.
*/
package debug_draw

import "base:runtime"
import "core:log"
import "core:math"
import "core:math/linalg"
import "forge:gpu"

MAX_PIECES :: 16384 // per frame. Anything beyond this is not drawn. A sphere is 96 of them, and a box 12.

WIDTH      :: 2.5  // pixels
POINT_SIZE :: 10   // pixels
FILL       :: 0.25 // how opaque the inside of a shape is

State :: struct {
	device:          ^gpu.Device,
	visible, hidden: gpu.Pipeline, // for what is in front of the rest, and what is behind it
	buffers:         [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	pieces:          [dynamic]Piece,
	allocator:       runtime.Allocator,
}

// All shapes are made of these.
Piece :: struct {
	kind:    Kind,
	corners: [3][3]f64, // lines and arrows go from the first to the second, and points only have one
	color:   [3]f32,    // linear
	opacity: f32,
	width:   f32,       // pixels
}

Kind :: enum u32 { Line, Arrow, Point, Triangle } // the same as in debug_draw.slang

// These two must match those with the same names in debug_draw.slang.
@(private)
Gpu_Piece :: struct {
	corners: [3][3]f32, // relative to the camera
	color:   [3]f32,
	opacity: f32,
	width:   f32,
	kind:    Kind,
}

@(private)
Constants :: struct {
	camera:      matrix[4, 4]f32,
	pieces:      gpu.Address,
	screen_size: [2]f32,
	opacity:     f32,
}

// The formats are those of the targets it will draw to.
@(require_results)
create :: proc(device: ^gpu.Device, color_format, depth_format: gpu.Format, allocator := context.allocator) -> (state: ^State, err: gpu.Error) {
	s, alloc_err := new(State, allocator)
	if alloc_err != nil { return nil, .Out_Of_Memory }
	defer if err != nil { destroy(s) }
	s.device    = device
	s.allocator = allocator
	s.pieces    = make([dynamic]Piece, allocator)

	desc := gpu.Pipeline_Desc{
		shader         = #load("debug_draw.spv", []u32), // compiled from debug_draw.slang by build.sh
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {color_format},
		depth_format   = depth_format,
		blend          = .Alpha,
	}
	// With reversed-Z, greater is nearer.
	desc.depth_compare = .Greater_Equal
	s.visible = gpu.pipeline_create(device, desc) or_return
	desc.depth_compare = .Less
	s.hidden = gpu.pipeline_create(device, desc) or_return

	for &buffer in s.buffers {
		buffer = gpu.buffer_create(device, MAX_PIECES * size_of(Gpu_Piece)) or_return
	}
	return s, nil
}

// The device must be done with it: call gpu.device_wait_idle first.
destroy :: proc(state: ^State) {
	if state == nil { return }
	if state.visible != {} { gpu.pipeline_destroy(state.device, state.visible) }
	if state.hidden  != {} { gpu.pipeline_destroy(state.device, state.hidden) }
	for buffer in state.buffers {
		if buffer != {} { gpu.buffer_destroy(state.device, buffer) }
	}
	delete(state.pieces)
	free(state, state.allocator)
}

line :: proc(state: ^State, from, to: [3]f64, color: [3]f32, width: f32 = WIDTH, opacity: f32 = 1) {
	append(&state.pieces, Piece{.Line, {from, to, {}}, color, opacity, width})
}

// `vector` is how far it points, in meters. Scale it yourself if it's something else, like a force.
arrow :: proc(state: ^State, from, vector: [3]f64, color: [3]f32, width: f32 = WIDTH) {
	append(&state.pieces, Piece{.Arrow, {from, from + vector, {}}, color, 1, width})
}

// A dot. `size` is in pixels: use a sphere for something that has a size in the world.
point :: proc(state: ^State, position: [3]f64, color: [3]f32, size: f32 = POINT_SIZE) {
	append(&state.pieces, Piece{.Point, {position, {}, {}}, color, 1, size})
}

// Filled, without lines around it.
triangle :: proc(state: ^State, a, b, c: [3]f64, color: [3]f32, opacity: f32 = FILL) {
	append(&state.pieces, Piece{.Triangle, {a, b, c}, color, opacity, 0})
}

// Four corners, in order around it. They don't need right angles, so a wing that gets narrower is fine too.
quad :: proc(state: ^State, corners: [4][3]f64, color: [3]f32, opacity: f32 = FILL, width: f32 = WIDTH) {
	if opacity > 0 {
		triangle(state, corners[0], corners[1], corners[2], color, opacity)
		triangle(state, corners[0], corners[2], corners[3], color, opacity)
	}
	for corner, i in corners { line(state, corner, corners[(i + 1) % 4], color, width) }
}

// `right` and `up` go from the center to the middle of two sides, so they say both where it faces and how large it is.
rectangle :: proc(state: ^State, center, right, up: [3]f64, color: [3]f32, opacity: f32 = FILL, width: f32 = WIDTH) {
	quad(state, {center - right - up, center + right - up, center + right + up, center - right + up}, color, opacity, width)
}

// Only its edges. `orientation` takes the axes of the box to those of the world.
box :: proc(state: ^State, center, size: [3]f64, orientation: quaternion256, color: [3]f32, width: f32 = WIDTH) {
	for axis in 0..<3 {
		for side in 0..<4 {
			from, to: [3]f64
			from[axis], to[axis] = -0.5, 0.5
			from[(axis + 1) % 3] = -0.5 if side & 1 == 0 else 0.5
			from[(axis + 2) % 3] = -0.5 if side & 2 == 0 else 0.5
			to[(axis + 1) % 3] = from[(axis + 1) % 3]
			to[(axis + 2) % 3] = from[(axis + 2) % 3]
			line(state,
				center + linalg.quaternion256_mul_vector3(orientation, from * size),
				center + linalg.quaternion256_mul_vector3(orientation, to * size),
				color, width)
		}
	}
}

// `right` and `up` go from the center to the edge. With different lengths it's an ellipse.
circle :: proc(state: ^State, center, right, up: [3]f64, color: [3]f32, width: f32 = WIDTH) {
	SIDES :: 32
	previous := center + right
	for i in 1..=SIDES {
		sin, cos := math.sincos(f64(i) / SIDES * math.TAU)
		next := center + right * cos + up * sin
		line(state, previous, next, color, width)
		previous = next
	}
}

// Three circles around its center, one for each axis.
sphere :: proc(state: ^State, center: [3]f64, radius: f64, color: [3]f32, width: f32 = WIDTH) {
	circle(state, center, {radius, 0, 0}, {0, radius, 0}, color, width)
	circle(state, center, {0, radius, 0}, {0, 0, radius}, color, width)
	circle(state, center, {0, 0, radius}, {radius, 0, 0}, color, width)
}

/*
Draws everything added since the last time. Call while recording a frame, outside of cmd_begin_rendering and
cmd_end_rendering.

`camera` takes a position relative to `camera_position` to the screen. `depth` is what the scene was drawn with, in
reversed-Z: 1 is near and 0 is infinitely far.
*/
draw :: proc(state: ^State, frame: gpu.Frame, depth: gpu.Texture, camera: matrix[4, 4]f32, camera_position: [3]f64) {
	defer clear(&state.pieces)
	if len(state.pieces) == 0 { return }

	buffer := state.buffers[frame.index]
	mapped := ([^]Gpu_Piece)(raw_data(gpu.buffer_bytes(state.device, buffer)))[:MAX_PIECES]
	count  := min(len(state.pieces), MAX_PIECES)
	for piece, i in state.pieces[:count] {
		corners: [3][3]f32
		for corner, c in piece.corners {
			relative := corner - camera_position
			corners[c] = {f32(relative.x), f32(relative.y), f32(relative.z)}
		}
		mapped[i] = {corners, piece.color, piece.opacity, piece.width, piece.kind}
	}
	if len(state.pieces) > MAX_PIECES {
		log.warnf("debug_draw: only %d of %d pieces are drawn", MAX_PIECES, len(state.pieces))
	}

	cmd := frame.cmd
	gpu.cmd_begin_rendering(cmd, frame.size,
		{{texture = frame.target, load_op = .Load}},
		gpu.Depth_Target{texture = depth, load_op = .Load},
	)
	defer gpu.cmd_end_rendering(cmd)

	constants := Constants{
		camera      = camera,
		pieces      = gpu.buffer_address(state.device, buffer),
		screen_size = {f32(frame.size.x), f32(frame.size.y)},
	}
	for pipeline in ([2]gpu.Pipeline{state.hidden, state.visible}) {
		constants.opacity = 0.35 if pipeline == state.hidden else 1
		gpu.cmd_set_pipeline(cmd, pipeline)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, count * 9) // up to three triangles each
	}
}
