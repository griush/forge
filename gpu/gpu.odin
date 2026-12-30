/*
A thin, modern abstraction over GPU APIs. No Vulkan type leaves this package.

This file is the whole public API and checks for caller mistakes. As in forge:platform, a backend
implements the private `_procs` and `_Types`, and is chosen with `-define:FORGE_GPU=<name>`.

The model:
	- Shaders read buffers through plain 64-bit pointers (`buffer_address`), so there is no
	  "vertex layout" or "resource binding" to describe. A draw gets a pointer via push constants.
	- Shaders reach every texture through one big array, with the number from `texture_index`. This is
	  called "bindless". See bindless.slang, which shaders import to use it.
	- Commands are recorded into a `Command_Buffer` and run later on the GPU, when the frame ends.
	- The CPU prepares a frame while the GPU still draws the previous one. Memory the GPU may be
	  reading must not be written: keep `FRAMES_IN_FLIGHT` copies of data that changes every
	  frame, and index them with `Frame.index`.

Errors caused by the environment are returned. Caller mistakes are asserts.
*/
package gpu

import "base:runtime"
import hm "core:container/handle_map"

import "forge:platform"

FORGE_GPU :: #config(FORGE_GPU, "vulkan")

FRAMES_IN_FLIGHT :: 2

// The largest size that every Vulkan device is guaranteed to support.
MAX_PUSH_CONSTANTS_SIZE :: 128

MAX_COLOR_TARGETS :: 8
MAX_BUFFERS       :: 4096
MAX_PIPELINES     :: 1024
MAX_TEXTURES      :: 4096
MAX_TIMINGS       :: 32

Error :: enum {
	None,
	Backend_Unavailable, // no Vulkan driver installed, or too old
	No_Suitable_Device,  // no GPU has everything that this package and the game require
	Unsupported_Window,  // the GPU cannot draw to this window
	Invalid_Shader,
	Out_Of_Memory,
	Out_Of_Handles,      // one of the MAX_* limits above was reached
	Device_Lost,         // the GPU or its driver crashed; nothing works after this
	Unknown,
}

/*
Resources are referred to with generational handles: an index into a pool, plus a counter which
changes when the slot is reused. Using a destroyed resource is therefore caught by an assert.
The zero value is never valid.
*/
Buffer   :: distinct hm.Handle32
Pipeline :: distinct hm.Handle32
Texture  :: distinct hm.Handle32

// A pointer in GPU memory. Maps to a pointer in Slang.
Address :: distinct u64

Device :: struct {
	name:      string,   // of the graphics card
	features:  Features, // those you asked for and the card has
	allocator: runtime.Allocator,
	backend:   _Device,
}

// The images of a window: one is on the screen while we draw to another.
Swapchain :: struct {
	device:  ^Device,
	size:    [2]int, // pixels
	format:  Format,
	vsync:   bool,
	timings: [dynamic; MAX_TIMINGS]Timing, // see `cmd_time`
	backend: _Swapchain,
}

// How long the GPU spent on a part of a frame.
Timing :: struct {
	name:    string,
	seconds: f64,
}

Command_Buffer :: struct {
	device:       ^Device,
	render_size:  [2]int,
	is_rendering: bool,
	has_pipeline: bool,
	is_compute:   bool, // the pipeline
	backend:      _Command_Buffer,
}

Frame :: struct {
	cmd:    ^Command_Buffer,
	target: Texture, // what ends up on the screen; only valid during this frame
	size:   [2]int,  // of `target`, in pixels
	index:  int,     // 0 ..< FRAMES_IN_FLIGHT
}

/*
What not every graphics card can do, and not every game needs. Ask for it in `Device_Desc`, or you can't use it.

The rest of this package needs Vulkan 1.3, pointers in shaders and bindless textures, so all of that is always required.
*/
Feature :: enum {
	Compressed_Textures, // the BC formats. Cards for desktops have them, those of phones usually don't.
	Sharp_Textures,      // Sampler.Sharp_Repeat. Without this, it does the same as Linear_Repeat.
}
Features :: bit_set[Feature]

/*
Which graphics card to use, if there are several. Many laptops have a fast one, and one inside of the processor that needs less power.

Players can choose another with the environment variable FORGE_GPU_CARD: a part of its name, such as "intel".
If that one can't run the game, there is no other: you get .No_Suitable_Device.
*/
Power_Preference :: enum {
	System_Default, // the first one that the system lists, which may follow the settings of the player
	Fast,           // for games that need a lot
	Low_Power,      // for games that don't need much: the battery lasts longer
}

Device_Desc :: struct {
	app_name:   string,
	power:      Power_Preference,
	required:   Features, // cards without all of these are not used
	optional:   Features, // nice to have: look in `Device.features` for which ones you got
	// Checks every call for mistakes and logs them. Slow, and needs the Vulkan validation layers.
	validation: bool,
}

Swapchain_Desc :: struct {
	window: platform.Native_Window,
	size:   [2]int, // pixels
	// Wait for the screen to refresh before showing a frame: no tearing, and no wasted work.
	vsync:  bool,
}

/*
UNORM stores 0..1 as 0..255 directly. With SRGB the GPU converts between the linear values shaders
calculate with (twice the number is twice the light) and the curve that screens expect.
*/
Format :: enum {
	Unknown,
	BGRA8_Unorm,
	BGRA8_Srgb,
	RGBA8_Unorm,
	RGBA8_Srgb,
	R8_Unorm,     // one channel, such as the shapes of letters
	BC1_Srgb,     // compressed, 8 bytes for each block of 4 x 4 pixels. Shaders read it like any other.
	BC1_Unorm,    // the same for three plain numbers instead of a color, such as roughness
	BC3_Srgb,     // 16 bytes for each block: the same, and a fourth channel that is not a color
	BC5_Unorm,    // 16 bytes for each block: two channels, more exact than those of colors. For normal maps.
	RGBA16_Float, // light, which can be brighter than white
	RGBA32_Float, // the same, also for light that is a million times weaker
	R32_Float,    // plain numbers instead of colors, for calculating with
	RG32_Float,
	D32_Float,    // for depth only
}

/*
All state that affects how triangles become pixels. Drivers compile this into GPU machine code,
which is slow: create pipelines while loading, not while drawing.
*/
Pipeline_Desc :: struct {
	shader:         []u32,    // SPIR-V, containing both entry points
	vertex_entry:   string,   // "vertex_main" if you leave it empty
	fragment_entry: string,   // "fragment_main"
	color_formats:  []Format, // of the targets it will draw to

	// Leave as `.Unknown` to draw without a depth target.
	depth_format:   Format,
	depth_compare:  Compare_Op, // draw a pixel only if: its depth <op> the depth already there
	depth_write:    bool,       // replace the depth already there

	blend:          Blend,
	one_sided:      bool,       // skip triangles that we see from behind: their corners go clockwise on the screen
}

Blend :: enum {
	None,     // replace what is there
	Alpha,    // mix with what is there: the color's alpha is how opaque it is
	Add,      // add to what is there, like light
	Multiply, // what is there times the new color, like dark glass. The alpha that is there stays.
}

Compare_Op :: enum {
	Always,
	Less,
	Less_Equal,
	Greater,
	Greater_Equal,
	Equal,
}

Load_Op :: enum {
	Clear,     // start from `clear_color`
	Load,      // keep what is already there
	Dont_Care, // contents are undefined; fastest if every pixel gets overwritten
}

Color_Target :: struct {
	texture:     Texture,
	load_op:     Load_Op,
	clear_color: [4]f32, // linear
}

// Stores the depth of every pixel, so that near things cover far ones whatever the drawing order.
Depth_Target :: struct {
	texture:     Texture,
	load_op:     Load_Op,
	clear_depth: f32,
}

/*
With `pixels`, a texture for shaders to read: rows from top to bottom, without gaps between them.
Without, a target to draw to. Shaders can read it after the `cmd_end_rendering` that drew it. Until then it has no
defined contents.

"Mipmaps" are smaller versions of the same image, each half the size of the one before, rounded down. Without them
a texture that is far away flickers, as each pixel on the screen then picks one of many in the texture. They come
after each other in `pixels`, the largest first. Of a target, you only draw to the largest: `cmd_make_mipmaps` makes the others.

With `depth`, it's a block instead of an image: a "3D texture" of that many images, one behind the other, such as for smoke or clouds.
Shaders read it with `sample_volume`. You can't draw to one: give it `pixels`, or fill it with `cmd_copy_to_texture`.
*/
Texture_Desc :: struct {
	size:    [2]int,
	depth:   int, // how many images. 0 is a normal texture
	format:  Format,
	pixels:  []byte,
	mipmaps: int, // including the full size, so 0 and 1 are the same
}

// How shaders read between the pixels of a texture, and outside of it. Must match bindless.slang.
Sampler :: enum u32 {
	Nearest_Clamp, // the closest pixel, and the ones at the edge continue forever
	Linear_Clamp,  // a mix of the 4 closest pixels
	Linear_Repeat, // the texture repeats itself forever
	Sharp_Repeat,  // the same, but not blurry at a shallow angle, like a road in the distance ("anisotropic"). Slower, and needs .Sharp_Textures.
}
// There is one more, only for `sample_shadow` in bindless.slang.

@(require_results)
device_create :: proc(desc: Device_Desc, allocator := context.allocator) -> (device: ^Device, err: Error) {
	d, alloc_err := new(Device, allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	d.allocator = allocator
	if err = _device_create(d, desc); err != nil {
		_device_destroy(d)
		free(d, allocator)
		return nil, err
	}
	return d, nil
}

// Also destroys remaining buffers, textures and pipelines, but swapchains must be destroyed first.
device_destroy :: proc(device: ^Device) {
	if device == nil { return }
	device_wait_idle(device)
	_device_destroy(device)
	free(device, device.allocator)
}

// Blocks until the GPU has nothing left to do. For loading and shutting down, not for every frame.
device_wait_idle :: proc(device: ^Device) {
	_device_wait_idle(device)
}

@(require_results)
swapchain_create :: proc(device: ^Device, desc: Swapchain_Desc) -> (swapchain: ^Swapchain, err: Error) {
	assert(desc.window != nil, "swapchain needs a window")

	s, alloc_err := new(Swapchain, device.allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	s.device = device
	s.size   = desc.size
	s.vsync  = desc.vsync
	if err = _swapchain_create(s, desc); err != nil {
		_swapchain_destroy(s)
		free(s, device.allocator)
		return nil, err
	}
	return s, nil
}

swapchain_destroy :: proc(swapchain: ^Swapchain) {
	if swapchain == nil { return }
	device_wait_idle(swapchain.device)
	_swapchain_destroy(swapchain)
	free(swapchain, swapchain.device.allocator)
}

// Call when the window's size in pixels changes. The work happens in the next `frame_begin`.
swapchain_resize :: proc(swapchain: ^Swapchain, size: [2]int) {
	if swapchain.size == size { return }
	swapchain.size = size
	_swapchain_invalidate(swapchain)
}

/*
Waits until there is room for another frame, and starts it. `ok` is false when there is nothing to
draw to, such as a minimized window: skip drawing, and do not call `frame_end`.
*/
@(require_results)
frame_begin :: proc(swapchain: ^Swapchain) -> (frame: Frame, ok: bool, err: Error) {
	if swapchain.size.x <= 0 || swapchain.size.y <= 0 {
		return {}, false, nil
	}
	return _frame_begin(swapchain)
}

// Hands the recorded commands to the GPU, and shows the result when they are done.
@(require_results)
frame_end :: proc(swapchain: ^Swapchain, frame: Frame) -> Error {
	assert(!frame.cmd.is_rendering, "missing cmd_end_rendering")
	return _frame_end(swapchain, frame)
}

/*
Creates a buffer that both the CPU can write (through `buffer_bytes`) and the GPU can read.
Prefers memory on the graphics card itself, if the CPU can reach it.

The CPU often reaches only 256 MB of that. For more than a few dozen MB, use `gpu_only`: always on the graphics card,
but without `buffer_bytes`. Fill it with `cmd_copy_buffer`, from another buffer.
*/
@(require_results)
buffer_create :: proc(device: ^Device, size: int, gpu_only := false) -> (buffer: Buffer, err: Error) {
	assert(size > 0, "buffer size must be positive")
	return _buffer_create(device, size, gpu_only)
}

// The same, just large enough for `items` and with a copy of them.
@(require_results)
buffer_create_from :: proc(device: ^Device, items: []$T) -> (buffer: Buffer, err: Error) {
	buffer = buffer_create(device, len(items) * size_of(T)) or_return
	copy(buffer_bytes(device, buffer), ([^]byte)(raw_data(items))[:len(items) * size_of(T)])
	return
}

// The GPU must be done with it. If in doubt, call `device_wait_idle` first.
buffer_destroy :: proc(device: ^Device, buffer: Buffer) {
	_buffer_destroy(device, buffer)
}

// The buffer's memory, for writing. Reading from it can be extremely slow.
@(require_results)
buffer_bytes :: proc(device: ^Device, buffer: Buffer) -> []byte {
	return _buffer_bytes(device, buffer)
}

@(require_results)
buffer_address :: proc(device: ^Device, buffer: Buffer) -> Address {
	return _buffer_address(device, buffer)
}

// With `pixels`, it waits until the GPU has them. To load something while you keep drawing, use `cmd_copy_to_texture` instead.
@(require_results)
texture_create :: proc(device: ^Device, desc: Texture_Desc) -> (texture: Texture, err: Error) {
	assert(desc.size.x > 0 && desc.size.y > 0, "texture size must be positive")
	assert(desc.format != .Unknown, "texture needs a format")
	assert(!is_compressed(desc.format) || .Compressed_Textures in device.features, "compressed textures need the feature .Compressed_Textures")
	assert(desc.mipmaps <= 1 || max(desc.size.x, desc.size.y, desc.depth) >> uint(desc.mipmaps - 1) > 0, "too many mipmaps for this size")
	assert(desc.depth == 0 || (!is_compressed(desc.format) && desc.format != .D32_Float), "this format cannot have a depth")
	if desc.pixels == nil {
		assert(desc.mipmaps <= 1 || desc.format != .D32_Float, "depth textures cannot have mipmaps")
	} else {
		assert(desc.format != .D32_Float, "depth textures cannot be created with contents")
		expected, size, depth := 0, desc.size, max(desc.depth, 1)
		for _ in 0..<max(desc.mipmaps, 1) {
			expected += image_bytes(desc.format, size) * depth
			size      = mipmap_size(size)
			depth     = max(depth / 2, 1)
		}
		assert(len(desc.pixels) == expected, "wrong amount of pixels for this size and format")
	}
	return _texture_create(device, desc)
}

// The texture's place in the array that shaders see. Stays the same until the texture is destroyed.
@(require_results)
texture_index :: proc(device: ^Device, texture: Texture) -> u32 {
	return _texture_index(device, texture)
}

@(require_results)
image_bytes :: proc(format: Format, size: [2]int) -> int {
	switch format {
	case .Unknown:                                             return 0
	case .R8_Unorm:                                            return size.x * size.y
	case .BGRA8_Unorm, .BGRA8_Srgb, .RGBA8_Unorm, .RGBA8_Srgb: return size.x * size.y * 4
	case .R32_Float, .D32_Float:                               return size.x * size.y * 4
	case .RGBA16_Float, .RG32_Float:                           return size.x * size.y * 8
	case .RGBA32_Float:                                        return size.x * size.y * 16
	case .BC1_Srgb, .BC1_Unorm:                                return (size.x + 3) / 4 * ((size.y + 3) / 4) * 8
	case .BC3_Srgb, .BC5_Unorm:                                return (size.x + 3) / 4 * ((size.y + 3) / 4) * 16
	}
	return 0
}

// In blocks of 4 x 4 pixels.
@(require_results)
is_compressed :: proc(format: Format) -> bool {
	#partial switch format {
	case .BC1_Srgb, .BC1_Unorm, .BC3_Srgb, .BC5_Unorm: return true
	}
	return false
}

// Of the mipmap that comes after one of this size.
@(require_results)
mipmap_size :: proc(size: [2]int) -> [2]int {
	return {max(size.x / 2, 1), max(size.y / 2, 1)}
}

// The GPU must be done with it. If in doubt, call `device_wait_idle` first.
texture_destroy :: proc(device: ^Device, texture: Texture) {
	_texture_destroy(device, texture)
}

@(require_results)
pipeline_create :: proc(device: ^Device, desc: Pipeline_Desc) -> (pipeline: Pipeline, err: Error) {
	assert(len(desc.shader) > 0, "pipeline needs a shader")
	assert(len(desc.color_formats) <= MAX_COLOR_TARGETS, "too many color targets")
	desc := desc
	if desc.vertex_entry   == "" { desc.vertex_entry   = "vertex_main" }
	if desc.fragment_entry == "" { desc.fragment_entry = "fragment_main" }
	return _pipeline_create(device, desc)
}

/*
A pipeline that draws nothing: the GPU only calculates, and writes the results to buffers. `entry` is marked with
[shader("compute")] and has [numthreads(x, y, z)], the size of a "group". See `cmd_dispatch`.
*/
@(require_results)
compute_pipeline_create :: proc(device: ^Device, shader: []u32, entry: string) -> (pipeline: Pipeline, err: Error) {
	assert(len(shader) > 0, "pipeline needs a shader")
	return _compute_pipeline_create(device, shader, entry)
}

// The GPU must be done with it. If in doubt, call `device_wait_idle` first.
pipeline_destroy :: proc(device: ^Device, pipeline: Pipeline) {
	_pipeline_destroy(device, pipeline)
}

/*
Starts drawing to `colors` and optionally `depth`, over an area of `size` pixels from the top left corner.
Whatever the backend, x goes right and y goes *up*, both from -1 to 1.
*/
cmd_begin_rendering :: proc(cmd: ^Command_Buffer, size: [2]int, colors: []Color_Target, depth: Maybe(Depth_Target) = nil) {
	assert(!cmd.is_rendering, "already rendering")
	assert(len(colors) <= MAX_COLOR_TARGETS, "too many color targets")
	_cmd_begin_rendering(cmd, size, colors, depth)
	cmd.is_rendering = true
	cmd.render_size  = size
}

cmd_end_rendering :: proc(cmd: ^Command_Buffer) {
	assert(cmd.is_rendering, "not rendering")
	_cmd_end_rendering(cmd)
	cmd.is_rendering = false
}

/*
Measures how long the GPU takes. Everything from here until the next `cmd_time`, or the end of the frame, counts
as `name`, which must stay valid: use a constant.

The results are in `Swapchain.timings` after a `frame_begin`. They are of a few frames ago, as the GPU runs
behind the CPU. Always empty if the graphics card can't measure time.

GPUs slow down to save power when they have little to do, so the same work can take longer in a light frame.
*/
cmd_time :: proc(cmd: ^Command_Buffer, name: string) {
	_cmd_time(cmd, name)
}

/*
Copies `size` bytes between buffers. Shaders in later commands see the result. Not while rendering.

The GPU does this later, so don't change the source until the frame is done, and don't overwrite anything that a
previous frame may still be reading.
*/
cmd_copy_buffer :: proc(cmd: ^Command_Buffer, from: Buffer, from_offset: int, to: Buffer, to_offset: int, size: int) {
	assert(!cmd.is_rendering, "cannot copy between cmd_begin_rendering and cmd_end_rendering")
	assert(size > 0 && from_offset >= 0 && to_offset >= 0, "nothing to copy, or from outside of the buffer")
	_cmd_copy_buffer(cmd, from, from_offset, to, to_offset, size)
}

/*
Fills a texture with pixels from a buffer, such as those that a compute shader made. They are arranged as in `Texture_Desc.pixels`,
but only the full size: `cmd_make_mipmaps` makes the others. Or with `all_mipmaps`, they are in the buffer too. Only for textures without
`pixels`. Not while rendering.

With `size`, it only replaces that part of it, from `corner`. In compressed textures, parts must consist of whole blocks of 4 x 4 pixels.
*/
cmd_copy_to_texture :: proc(cmd: ^Command_Buffer, from: Buffer, from_offset: int, to: Texture, corner := [2]int{}, size := [2]int{}, all_mipmaps := false) {
	assert(!cmd.is_rendering, "cannot copy between cmd_begin_rendering and cmd_end_rendering")
	_cmd_copy_to_texture(cmd, from, from_offset, to, corner, size, all_mipmaps)
}

// Makes the smaller versions of a target, from what was drawn or copied to it. Not while rendering.
cmd_make_mipmaps :: proc(cmd: ^Command_Buffer, texture: Texture) {
	assert(!cmd.is_rendering, "cannot make mipmaps between cmd_begin_rendering and cmd_end_rendering")
	_cmd_make_mipmaps(cmd, texture)
}

cmd_set_pipeline :: proc(cmd: ^Command_Buffer, pipeline: Pipeline) {
	cmd.is_compute   = _cmd_set_pipeline(cmd, pipeline)
	cmd.has_pipeline = true
}

// Only draw inside this rectangle, in pixels from the top left corner. Lasts until `cmd_end_rendering`.
cmd_set_scissor :: proc(cmd: ^Command_Buffer, position, size: [2]int) {
	assert(cmd.is_rendering, "set the scissor after cmd_begin_rendering, which resets it")
	lo := [2]int{clamp(position.x,          0,    cmd.render_size.x), clamp(position.y,          0,    cmd.render_size.y)}
	hi := [2]int{clamp(position.x + size.x, lo.x, cmd.render_size.x), clamp(position.y + size.y, lo.y, cmd.render_size.y)}
	_cmd_set_scissor(cmd, lo, hi - lo)
}

// A small amount of data stored directly in the command buffer: usually pointers to the rest.
cmd_push_constants :: proc(cmd: ^Command_Buffer, data: ^$T) {
	#assert(size_of(T) <= MAX_PUSH_CONSTANTS_SIZE, "push constants are too large, put the data in a buffer")
	#assert(size_of(T) % 4 == 0, "the size of push constants must be a multiple of 4")
	_cmd_push_constants(cmd, ([^]byte)(data)[:size_of(T)])
}

/*
Runs a compute shader in `groups` groups of threads, many at the same time and in any order. The threads of one group can
share memory and wait for each other, but groups can't.

It starts when everything before it is done with its buffers, and later commands see the results. Not while rendering.
*/
cmd_dispatch :: proc(cmd: ^Command_Buffer, groups: [3]int) {
	assert(!cmd.is_rendering, "cannot compute between cmd_begin_rendering and cmd_end_rendering")
	assert(cmd.has_pipeline && cmd.is_compute, "dispatch without a compute pipeline")
	_cmd_dispatch(cmd, groups)
}

// The same, but the number of groups comes from a buffer: 3 u32 at `offset` bytes. So a compute shader can decide how much work the next one has.
cmd_dispatch_indirect :: proc(cmd: ^Command_Buffer, commands: Buffer, offset: int) {
	assert(!cmd.is_rendering, "cannot compute between cmd_begin_rendering and cmd_end_rendering")
	assert(cmd.has_pipeline && cmd.is_compute, "dispatch without a compute pipeline")
	assert(offset % 4 == 0, "commands must start at a multiple of 4 bytes")
	_cmd_dispatch_indirect(cmd, commands, offset)
}

cmd_draw :: proc(cmd: ^Command_Buffer, vertex_count: int, instance_count := 1) {
	_assert_can_draw(cmd)
	_cmd_draw(cmd, vertex_count, instance_count)
}

/*
Like `cmd_draw`, but the vertex shader gets the numbers in `indices`, a buffer of u32, instead of 0, 1, 2...
When triangles share a vertex, the GPU then only has to calculate it once.
*/
cmd_draw_indexed :: proc(cmd: ^Command_Buffer, indices: Buffer, first, count: int) {
	_assert_can_draw(cmd)
	_cmd_draw_indexed(cmd, indices, first, count)
}

/*
What a `cmd_draw_indexed` would get, in a buffer. So a compute shader can decide how much to draw, without the CPU ever knowing. The vertex
shader runs for each index, and all of that `instance_count` times: SV_VulkanInstanceID says which of them it is.
*/
Indirect_Draw :: struct {
	index_count, instance_count: u32,
	first_index:                 u32,
	vertex_offset:               i32, // added to each index
	first_instance:              u32, // must be 0
}

// Draws an `Indirect_Draw`, which is at `offset` bytes in `commands`.
cmd_draw_indexed_indirect :: proc(cmd: ^Command_Buffer, indices, commands: Buffer, offset: int) {
	_assert_can_draw(cmd)
	assert(offset % 4 == 0, "commands must start at a multiple of 4 bytes")
	_cmd_draw_indexed_indirect(cmd, indices, commands, offset)
}

@(private="file")
_assert_can_draw :: proc(cmd: ^Command_Buffer, loc := #caller_location) {
	assert(cmd.is_rendering, "draw outside of cmd_begin_rendering and cmd_end_rendering", loc)
	assert(cmd.has_pipeline && !cmd.is_compute, "draw without a pipeline for drawing", loc)
}
