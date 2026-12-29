#+build linux, windows
package gpu

/*
The swapchain, and everything about timing between CPU, GPU and screen.

Vulkan runs nothing in order unless told so. A frame goes through these steps:

	1. wait until the GPU finished the frame that last used this slot      (CPU waits, timeline semaphore)
	2. acquire:  ask for an image to draw to, which may still be on screen (signals `image_acquired`)
	3. record commands
	4. submit:   the GPU starts drawing once `image_acquired` is signaled  (signals `render_finished` and the timeline)
	5. present:  the image is shown once `render_finished` is signaled

A normal ("binary") semaphore is a flag that only the GPU waits for. A timeline semaphore is a counter
that only goes up, and that the CPU can wait for too: "wait until frame 41 is done".
*/

import "base:runtime"
import hm "core:container/handle_map"
import "core:log"
import vk "vendor:vulkan"

import "forge:platform"

when FORGE_GPU == "vulkan" {

// If no image is available after this long, skip the frame. Compositors may stop handing out images
// while a window is hidden, and we should keep responding to events meanwhile.
@(private="file")
ACQUIRE_TIMEOUT_NS :: 100_000_000

@(private)
_Swapchain :: struct {
	surface:      vk.SurfaceKHR,
	swapchain:    vk.SwapchainKHR,
	color_space:  vk.ColorSpaceKHR,
	images:       []_Swapchain_Image,
	image_index:  u32,
	invalid:      bool, // must be recreated before the next frame

	slots:        [FRAMES_IN_FLIGHT]_Frame_Slot,
	timeline:     vk.Semaphore, // reaches N when the GPU finished frame N
	frame_number: u64,          // of the frame being recorded, starting at 1
	is_recording: bool,
}

@(private)
_Swapchain_Image :: struct {
	texture:         Texture,
	// One per image and not per slot: presenting gives no signal when it is done with the semaphore,
	// but getting the same image again implies it.
	render_finished: vk.Semaphore,
}

@(private)
_Frame_Slot :: struct {
	pool:           vk.CommandPool, // memory for command buffers; resetting it recycles all at once
	cmd:            Command_Buffer,
	image_acquired: vk.Semaphore,
}

@(private)
_Command_Buffer :: struct {
	buffer:       vk.CommandBuffer,
	timestamps:   vk.QueryPool, // one for each of `timing_names`, and one for the end of the frame
	timing_names: [dynamic; MAX_TIMINGS]string,
	targets:      [dynamic; MAX_COLOR_TARGETS + 1]Texture, // that we are drawing to
}

@(private)
_swapchain_create :: proc(swapchain: ^Swapchain, desc: Swapchain_Desc) -> Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	d := &swapchain.device.backend
	s := &swapchain.backend

	_create_surface(d, s, desc.window) or_return

	supported: b32
	_check(vk.GetPhysicalDeviceSurfaceSupportKHR(d.physical, d.queue_family, s.surface, &supported)) or_return
	if !supported {
		log.error("The graphics card cannot draw to this window")
		return .Unsupported_Window
	}
	_choose_format(swapchain) or_return

	timeline_type := vk.SemaphoreTypeCreateInfo{
		sType         = .SEMAPHORE_TYPE_CREATE_INFO,
		semaphoreType = .TIMELINE,
	}
	_check(vk.CreateSemaphore(d.logical, &vk.SemaphoreCreateInfo{
		sType = .SEMAPHORE_CREATE_INFO,
		pNext = &timeline_type,
	}, nil, &s.timeline)) or_return

	for &slot in s.slots {
		slot.cmd.device = swapchain.device
		_commands_create(d, &slot.pool, &slot.cmd.backend.buffer) or_return

		if d.timestamp_period > 0 {
			_check(vk.CreateQueryPool(d.logical, &vk.QueryPoolCreateInfo{
				sType      = .QUERY_POOL_CREATE_INFO,
				queryType  = .TIMESTAMP,
				queryCount = MAX_TIMINGS + 1,
			}, nil, &slot.cmd.backend.timestamps)) or_return
		}

		_create_semaphore(d, &slot.image_acquired) or_return
	}

	// The images are created by the first frame_begin, in the same way as after a resize.
	s.invalid = true
	return nil
}

// Also called on a swapchain whose creation failed halfway.
@(private)
_swapchain_destroy :: proc(swapchain: ^Swapchain) {
	d := &swapchain.device.backend
	s := &swapchain.backend

	_destroy_images(swapchain)
	vk.DestroySwapchainKHR(d.logical, s.swapchain, nil)
	for &slot in s.slots {
		vk.DestroySemaphore(d.logical, slot.image_acquired, nil)
		vk.DestroyQueryPool(d.logical, slot.cmd.backend.timestamps, nil)
		vk.DestroyCommandPool(d.logical, slot.pool, nil)
	}
	vk.DestroySemaphore(d.logical, s.timeline, nil)
	vk.DestroySurfaceKHR(d.instance, s.surface, nil)
}

@(private)
_swapchain_invalidate :: proc(swapchain: ^Swapchain) {
	swapchain.backend.invalid = true
}

// A surface is Vulkan's view of an OS window.
@(private="file")
_create_surface :: proc(d: ^_Device, s: ^_Swapchain, window: platform.Native_Window) -> Error {
	switch w in window {
	case platform.Wayland_Window:
		if .Wayland not_in d.surface_exts { return .Unsupported_Window }
		return _check(vk.CreateWaylandSurfaceKHR(d.instance, &vk.WaylandSurfaceCreateInfoKHR{
			sType   = .WAYLAND_SURFACE_CREATE_INFO_KHR,
			display = (^vk.wl_display)(w.display),
			surface = (^vk.wl_surface)(w.surface),
		}, nil, &s.surface))
	case platform.Xlib_Window:
		if .Xlib not_in d.surface_exts { return .Unsupported_Window }
		return _check(vk.CreateXlibSurfaceKHR(d.instance, &vk.XlibSurfaceCreateInfoKHR{
			sType  = .XLIB_SURFACE_CREATE_INFO_KHR,
			dpy    = (^vk.XlibDisplay)(w.display),
			window = vk.XlibWindow(w.window),
		}, nil, &s.surface))
	case platform.Win32_Window:
		if .Win32 not_in d.surface_exts { return .Unsupported_Window }
		return _check(vk.CreateWin32SurfaceKHR(d.instance, &vk.Win32SurfaceCreateInfoKHR{
			sType     = .WIN32_SURFACE_CREATE_INFO_KHR,
			hinstance = vk.HINSTANCE(w.instance),
			hwnd      = vk.HWND(w.window),
		}, nil, &s.surface))
	}
	return .Unsupported_Window
}

@(private="file")
_choose_format :: proc(swapchain: ^Swapchain) -> Error {
	d := &swapchain.device.backend
	s := &swapchain.backend

	for format in _list(vk.GetPhysicalDeviceSurfaceFormatsKHR, vk.SurfaceFormatKHR, d.physical, s.surface) or_return {
		if format.colorSpace != .SRGB_NONLINEAR { continue }
		known := _format_from_vk(format.format)
		if known == .BGRA8_Srgb || known == .RGBA8_Srgb {
			swapchain.format = known
			s.color_space    = format.colorSpace
			return nil
		}
	}
	log.error("The window supports none of the pixel formats we can use")
	return .Unsupported_Window
}

// `created` is false when the window currently has no area.
@(private="file")
_recreate :: proc(swapchain: ^Swapchain) -> (created: bool, err: Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	d := &swapchain.device.backend
	s := &swapchain.backend

	// Simple but not smooth: resizing stalls until the GPU is done with the old images.
	_check(vk.DeviceWaitIdle(d.logical)) or_return

	capabilities: vk.SurfaceCapabilitiesKHR
	_check(vk.GetPhysicalDeviceSurfaceCapabilitiesKHR(d.physical, s.surface, &capabilities)) or_return

	// On X11 and Windows the window dictates the size. On Wayland it's the other way around, marked with max(u32).
	extent := capabilities.currentExtent
	if extent.width == max(u32) {
		lo, hi := capabilities.minImageExtent, capabilities.maxImageExtent
		extent.width  = clamp(u32(swapchain.size.x), lo.width,  hi.width)
		extent.height = clamp(u32(swapchain.size.y), lo.height, hi.height)
	}
	if extent.width == 0 || extent.height == 0 {
		return false, nil
	}

	// One more than the minimum, so that we rarely have to wait for the screen. A max of 0 means no limit.
	image_count := capabilities.minImageCount + 1
	if capabilities.maxImageCount > 0 {
		image_count = min(image_count, capabilities.maxImageCount)
	}

	// How the window blends with what is behind it.
	alpha: vk.CompositeAlphaFlagsKHR = {.OPAQUE}
	if .OPAQUE not_in capabilities.supportedCompositeAlpha {
		alpha = {.INHERIT}
	}

	present_mode := _choose_present_mode(swapchain) or_return

	old := s.swapchain
	new_swapchain: vk.SwapchainKHR
	_check(vk.CreateSwapchainKHR(d.logical, &vk.SwapchainCreateInfoKHR{
		sType            = .SWAPCHAIN_CREATE_INFO_KHR,
		surface          = s.surface,
		minImageCount    = image_count,
		imageFormat      = _FORMATS[swapchain.format],
		imageColorSpace  = s.color_space,
		imageExtent      = extent,
		imageArrayLayers = 1,
		imageUsage       = {.COLOR_ATTACHMENT},
		preTransform     = capabilities.currentTransform,
		compositeAlpha   = alpha,
		presentMode      = present_mode,
		clipped          = true,
		oldSwapchain     = old,
	}, nil, &new_swapchain)) or_return

	_destroy_images(swapchain)
	vk.DestroySwapchainKHR(d.logical, old, nil)
	s.swapchain    = new_swapchain
	swapchain.size = {int(extent.width), int(extent.height)}

	images := _list(vk.GetSwapchainImagesKHR, vk.Image, d.logical, s.swapchain) or_return
	alloc_err: runtime.Allocator_Error
	s.images, alloc_err = make([]_Swapchain_Image, len(images), swapchain.device.allocator)
	if alloc_err != nil { return false, .Out_Of_Memory }

	for image, i in images {
		_create_semaphore(d, &s.images[i].render_finished) or_return

		view := _view_create(d, image, swapchain.format, _mipmaps(0, 1)) or_return
		ok: bool
		if s.images[i].texture, ok = hm.add(&d.textures, _Texture{image = image, view = view, mipmaps = 1}); !ok {
			vk.DestroyImageView(d.logical, view, nil)
			return false, .Out_Of_Handles
		}
	}

	s.invalid = false
	return true, nil
}

@(private="file")
_destroy_images :: proc(swapchain: ^Swapchain) {
	d := &swapchain.device.backend
	s := &swapchain.backend
	for image in s.images {
		vk.DestroySemaphore(d.logical, image.render_finished, nil)
		if texture, ok := hm.get(&d.textures, image.texture); ok {
			vk.DestroyImageView(d.logical, texture.view, nil) // the image itself belongs to the swapchain
			hm.remove(&d.textures, image.texture)
		}
	}
	delete(s.images, swapchain.device.allocator)
	s.images = nil
}

/*
FIFO:      a queue, shown one per screen refresh. This is vsync, and the only mode that always exists.
MAILBOX:   newer frames replace the waiting one. No tearing, low latency, but draws frames nobody sees.
IMMEDIATE: shown right away, even halfway through a refresh, which tears.
*/
@(private="file")
_choose_present_mode :: proc(swapchain: ^Swapchain) -> (mode: vk.PresentModeKHR, err: Error) {
	if swapchain.vsync {
		return .FIFO, nil
	}

	mode = .FIFO
	physical, surface := swapchain.device.backend.physical, swapchain.backend.surface
	for available in _list(vk.GetPhysicalDeviceSurfacePresentModesKHR, vk.PresentModeKHR, physical, surface) or_return {
		if available == .MAILBOX   { return .MAILBOX, nil }
		if available == .IMMEDIATE { mode = .IMMEDIATE }
	}
	return mode, nil
}

@(private)
_frame_begin :: proc(swapchain: ^Swapchain) -> (frame: Frame, ok: bool, err: Error) {
	d := &swapchain.device.backend
	s := &swapchain.backend
	assert(!s.is_recording, "missing frame_end")

	if s.invalid {
		if created := _recreate(swapchain) or_return; !created {
			return {}, false, nil
		}
	}

	// Frames 1, 2, 3, 4 use slots 1, 0, 1, 0. Before reusing a slot, wait for the frame that had it.
	number := s.frame_number + 1
	index  := int(number % FRAMES_IN_FLIGHT)
	slot   := &s.slots[index]
	if number > FRAMES_IN_FLIGHT {
		value := number - FRAMES_IN_FLIGHT
		_check(vk.WaitSemaphores(d.logical, &vk.SemaphoreWaitInfo{
			sType          = .SEMAPHORE_WAIT_INFO,
			semaphoreCount = 1,
			pSemaphores    = &s.timeline,
			pValues        = &value,
		}, max(u64))) or_return
		_read_timings(swapchain, slot) or_return
	}

	result := vk.AcquireNextImageKHR(d.logical, s.swapchain, ACQUIRE_TIMEOUT_NS, slot.image_acquired, 0, &s.image_index)
	#partial switch result {
	case .ERROR_OUT_OF_DATE_KHR:
		s.invalid = true
		return {}, false, nil
	case .TIMEOUT, .NOT_READY:
		return {}, false, nil
	case .SUBOPTIMAL_KHR:
		// Still usable, and we did get an image: draw this frame, and recreate for the next.
		s.invalid = true
	case:
		_check(result) or_return
	}

	_check(vk.ResetCommandPool(d.logical, slot.pool, {})) or_return
	_commands_begin(slot.cmd.backend.buffer) or_return
	slot.cmd.has_pipeline = false
	clear(&slot.cmd.backend.timing_names)
	if d.timestamp_period > 0 {
		vk.CmdResetQueryPool(slot.cmd.backend.buffer, slot.cmd.backend.timestamps, 0, MAX_TIMINGS + 1)
	}
	_bindless_bind(d, slot.cmd.backend.buffer)

	/*
	A barrier says "finish `src` before starting `dst`", and changes the image's layout: how its pixels
	are arranged in memory, which is different for drawing and for showing. From UNDEFINED means that
	the old contents may be lost. The wait for `image_acquired` happens at COLOR_ATTACHMENT_OUTPUT,
	so using that as `src` makes the change of layout wait for it too.
	*/
	texture := s.images[s.image_index].texture
	_image_barrier(slot.cmd.backend.buffer, vk.ImageMemoryBarrier2{
		srcStageMask     = {.COLOR_ATTACHMENT_OUTPUT},
		dstStageMask     = {.COLOR_ATTACHMENT_OUTPUT},
		dstAccessMask    = {.COLOR_ATTACHMENT_READ, .COLOR_ATTACHMENT_WRITE},
		oldLayout        = .UNDEFINED,
		newLayout        = .COLOR_ATTACHMENT_OPTIMAL,
		image            = _get_texture(d, texture).image,
		subresourceRange = _mipmaps(0, 1),
	})

	s.frame_number = number
	s.is_recording = true
	return Frame{
		cmd    = &slot.cmd,
		target = texture,
		size   = swapchain.size,
		index  = index,
	}, true, nil
}

@(private)
_frame_end :: proc(swapchain: ^Swapchain, frame: Frame) -> Error {
	d := &swapchain.device.backend
	s := &swapchain.backend
	assert(s.is_recording, "frame_end without frame_begin")
	s.is_recording = false

	slot  := &s.slots[frame.index]
	image := &s.images[s.image_index]
	cmd   := slot.cmd.backend.buffer

	// Nothing to wait for in `dst`: presenting waits for the `render_finished` semaphore.
	_image_barrier(cmd, vk.ImageMemoryBarrier2{
		srcStageMask     = {.COLOR_ATTACHMENT_OUTPUT},
		srcAccessMask    = {.COLOR_ATTACHMENT_WRITE},
		oldLayout        = .COLOR_ATTACHMENT_OPTIMAL,
		newLayout        = .PRESENT_SRC_KHR,
		image            = _get_texture(d, image.texture).image,
		subresourceRange = _mipmaps(0, 1),
	})
	if len(slot.cmd.backend.timing_names) > 0 {
		_write_timestamp(&slot.cmd)
	}
	_check(vk.EndCommandBuffer(cmd)) or_return

	signals := [?]vk.SemaphoreSubmitInfo{
		{
			sType     = .SEMAPHORE_SUBMIT_INFO,
			semaphore = image.render_finished,
			stageMask = {.ALL_COMMANDS},
		},
		{
			sType     = .SEMAPHORE_SUBMIT_INFO,
			semaphore = s.timeline,
			value     = s.frame_number,
			stageMask = {.ALL_COMMANDS},
		},
	}
	_check(vk.QueueSubmit2(d.queue, 1, &vk.SubmitInfo2{
		sType                    = .SUBMIT_INFO_2,
		waitSemaphoreInfoCount   = 1,
		pWaitSemaphoreInfos      = &vk.SemaphoreSubmitInfo{
			sType     = .SEMAPHORE_SUBMIT_INFO,
			semaphore = slot.image_acquired,
			stageMask = {.COLOR_ATTACHMENT_OUTPUT},
		},
		commandBufferInfoCount   = 1,
		pCommandBufferInfos      = &vk.CommandBufferSubmitInfo{
			sType         = .COMMAND_BUFFER_SUBMIT_INFO,
			commandBuffer = cmd,
		},
		signalSemaphoreInfoCount = len(signals),
		pSignalSemaphoreInfos    = raw_data(&signals),
	}, 0)) or_return

	result := vk.QueuePresentKHR(d.queue, &vk.PresentInfoKHR{
		sType              = .PRESENT_INFO_KHR,
		waitSemaphoreCount = 1,
		pWaitSemaphores    = &image.render_finished,
		swapchainCount     = 1,
		pSwapchains        = &s.swapchain,
		pImageIndices      = &s.image_index,
	})
	if result == .ERROR_OUT_OF_DATE_KHR || result == .SUBOPTIMAL_KHR {
		s.invalid = true
		return nil
	}
	return _check(result)
}

// The GPU must be done with the frame that last used this slot.
@(private="file")
_read_timings :: proc(swapchain: ^Swapchain, slot: ^_Frame_Slot) -> Error {
	d   := &swapchain.device.backend
	cmd := &slot.cmd.backend
	clear(&swapchain.timings)
	if len(cmd.timing_names) == 0 { return nil }

	times: [MAX_TIMINGS + 1]u64
	count := len(cmd.timing_names) + 1
	_check(vk.GetQueryPoolResults(d.logical, cmd.timestamps, 0, u32(count), size_of(times), &times, size_of(u64), {._64})) or_return
	for name, i in cmd.timing_names {
		steps := times[i + 1] - times[i]
		if d.timestamp_bits < 64 { steps &= 1 << d.timestamp_bits - 1 } // the clock may have started over
		append(&swapchain.timings, Timing{name, f64(steps) * d.timestamp_period})
	}
	return nil
}

// ALL_COMMANDS: the GPU writes the time once everything before this is completely done.
@(private="file")
_write_timestamp :: proc(cmd: ^Command_Buffer) {
	c := &cmd.backend
	vk.CmdWriteTimestamp2(c.buffer, {.ALL_COMMANDS}, c.timestamps, u32(len(c.timing_names)))
}

@(private)
_cmd_time :: proc(cmd: ^Command_Buffer, name: string) {
	if cmd.device.backend.timestamp_period == 0 { return }
	assert(len(cmd.backend.timing_names) < MAX_TIMINGS, "too many calls of cmd_time in one frame")
	_write_timestamp(cmd)
	append(&cmd.backend.timing_names, name)
}

@(private)
_cmd_begin_rendering :: proc(cmd: ^Command_Buffer, size: [2]int, colors: []Color_Target, depth: Maybe(Depth_Target)) {
	d := &cmd.device.backend

	attachments: [MAX_COLOR_TARGETS]vk.RenderingAttachmentInfo
	clear(&cmd.backend.targets)
	for color, i in colors {
		_target_barrier(cmd, color.texture, .COLOR_ATTACHMENT_OPTIMAL, color.load_op)
		append(&cmd.backend.targets, color.texture)
		texture := _get_texture(d, color.texture)
		attachments[i] = {
			sType       = .RENDERING_ATTACHMENT_INFO,
			imageView   = texture.target if texture.target != 0 else texture.view,
			imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp      = _LOAD_OPS[color.load_op],
			storeOp     = .STORE,
			clearValue  = {color = {float32 = color.clear_color}},
		}
	}

	depth_attachment: vk.RenderingAttachmentInfo
	if target, has_depth := depth.?; has_depth {
		texture := _get_texture(d, target.texture)
		depth_attachment = {
			sType       = .RENDERING_ATTACHMENT_INFO,
			imageView   = texture.view,
			imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
			loadOp      = _LOAD_OPS[target.load_op],
			storeOp     = .STORE,
			clearValue  = {depthStencil = {depth = target.clear_depth}},
		}
		_target_barrier(cmd, target.texture, .DEPTH_ATTACHMENT_OPTIMAL, target.load_op)
		append(&cmd.backend.targets, target.texture)
	}

	area := vk.Rect2D{extent = {u32(size.x), u32(size.y)}}
	vk.CmdBeginRendering(cmd.backend.buffer, &vk.RenderingInfo{
		sType                = .RENDERING_INFO,
		renderArea           = area,
		layerCount           = 1,
		colorAttachmentCount = u32(len(colors)),
		pColorAttachments    = raw_data(&attachments),
		pDepthAttachment     = &depth_attachment if depth != nil else nil,
	})

	// Vulkan's y goes down, unlike most other APIs. A negative height flips it.
	vk.CmdSetViewport(cmd.backend.buffer, 0, 1, &vk.Viewport{
		y        = f32(size.y),
		width    = f32(size.x),
		height   = -f32(size.y),
		maxDepth = 1,
	})
	vk.CmdSetScissor(cmd.backend.buffer, 0, 1, &area)
}

@(private="file")
_LOAD_OPS := [Load_Op]vk.AttachmentLoadOp{
	.Clear     = .CLEAR,
	.Load      = .LOAD,
	.Dont_Care = .DONT_CARE,
}

@(private)
_cmd_end_rendering :: proc(cmd: ^Command_Buffer) {
	vk.CmdEndRendering(cmd.backend.buffer)
	for target in cmd.backend.targets {
		if _get_texture(&cmd.device.backend, target).readable { _target_barrier(cmd, target, .SHADER_READ_ONLY_OPTIMAL, .Load) }
	}
}

/*
Between drawing to a texture and reading it, the GPU has to finish the first, and may arrange the pixels differently.
Frames share their textures, so this also makes it wait until the previous frame is done with it.

The GPU tests depth before the fragment shader if it can ("early"), and otherwise after it ("late").
*/
@(private="file")
_target_barrier :: proc(cmd: ^Command_Buffer, target: Texture, layout: vk.ImageLayout, load_op: Load_Op) {
	DRAWING :: vk.PipelineStageFlags2{.COLOR_ATTACHMENT_OUTPUT, .EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}
	WRITES  :: vk.AccessFlags2{.COLOR_ATTACHMENT_WRITE, .DEPTH_STENCIL_ATTACHMENT_WRITE}
	READS   :: vk.AccessFlags2{.COLOR_ATTACHMENT_READ, .DEPTH_STENCIL_ATTACHMENT_READ}

	t      := _get_texture(&cmd.device.backend, target)
	before := t.layout if t.readable else .COLOR_ATTACHMENT_OPTIMAL
	to_read := layout == .SHADER_READ_ONLY_OPTIMAL
	_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
		srcStageMask     = DRAWING if to_read else DRAWING + _SHADERS,
		srcAccessMask    = WRITES,
		dstStageMask     = _SHADERS if to_read else DRAWING,
		dstAccessMask    = {.SHADER_SAMPLED_READ} if to_read else READS + WRITES,
		oldLayout        = before if load_op == .Load || !t.readable else .UNDEFINED, // that loses the contents, which is faster
		newLayout        = layout,
		image            = t.image,
		subresourceRange = _mipmaps(0, t.mipmaps, t.is_depth),
	})
	t.layout = layout
}

// A "blit" copies an image while changing its size. Each mipmap comes from the one before, so they have to wait for each other.
@(private)
_cmd_make_mipmaps :: proc(cmd: ^Command_Buffer, texture: Texture) {
	t := _get_texture(&cmd.device.backend, texture)
	assert(t.mipmaps > 1 && t.layout == .SHADER_READ_ONLY_OPTIMAL, "draw or copy to it first, and it must have mipmaps")

	size, depth := t.size, t.depth
	for mipmap in 1..<t.mipmaps {
		_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
			srcStageMask     = _SHADERS if mipmap == 1 else {.BLIT},
			srcAccessMask    = {} if mipmap == 1 else {.TRANSFER_WRITE},
			dstStageMask     = {.BLIT},
			dstAccessMask    = {.TRANSFER_READ},
			oldLayout        = .SHADER_READ_ONLY_OPTIMAL if mipmap == 1 else .TRANSFER_DST_OPTIMAL,
			newLayout        = .TRANSFER_SRC_OPTIMAL,
			image            = t.image,
			subresourceRange = _mipmaps(mipmap - 1, 1),
		})
		_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
			srcStageMask     = _SHADERS,
			dstStageMask     = {.BLIT},
			dstAccessMask    = {.TRANSFER_WRITE},
			oldLayout        = .UNDEFINED,
			newLayout        = .TRANSFER_DST_OPTIMAL,
			image            = t.image,
			subresourceRange = _mipmaps(mipmap, 1),
		})
		half, half_depth := mipmap_size(size), max(depth / 2, 1)
		vk.CmdBlitImage(cmd.backend.buffer, t.image, .TRANSFER_SRC_OPTIMAL, t.image, .TRANSFER_DST_OPTIMAL, 1, &vk.ImageBlit{
			srcSubresource = {aspectMask = {.COLOR}, mipLevel = u32(mipmap - 1), layerCount = 1},
			srcOffsets     = {{}, {i32(size.x), i32(size.y), i32(depth)}},
			dstSubresource = {aspectMask = {.COLOR}, mipLevel = u32(mipmap), layerCount = 1},
			dstOffsets     = {{}, {i32(half.x), i32(half.y), i32(half_depth)}},
		}, .LINEAR)
		size, depth = half, half_depth
	}
	finish :: proc(cmd: ^Command_Buffer, t: ^_Texture, layout: vk.ImageLayout, first, count: int) {
		_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
			srcStageMask     = {.BLIT},
			srcAccessMask    = {.TRANSFER_WRITE},
			dstStageMask     = _SHADERS,
			dstAccessMask    = {.SHADER_SAMPLED_READ},
			oldLayout        = layout,
			newLayout        = .SHADER_READ_ONLY_OPTIMAL,
			image            = t.image,
			subresourceRange = _mipmaps(first, count),
		})
	}
	finish(cmd, t, .TRANSFER_SRC_OPTIMAL, 0, t.mipmaps - 1)
	finish(cmd, t, .TRANSFER_DST_OPTIMAL, t.mipmaps - 1, 1)
}

@(private)
_cmd_set_pipeline :: proc(cmd: ^Command_Buffer, pipeline: Pipeline) -> (is_compute: bool) {
	p := _get_pipeline(&cmd.device.backend, pipeline)
	vk.CmdBindPipeline(cmd.backend.buffer, .COMPUTE if p.is_compute else .GRAPHICS, p.pipeline)
	return p.is_compute
}

@(private)
_cmd_dispatch :: proc(cmd: ^Command_Buffer, groups: [3]int) {
	// Whoever still reads the buffers, also in the previous frame, has to finish before we overwrite them.
	_memory_barrier(cmd.backend.buffer, {
		srcStageMask = _SHADERS + {.INDEX_INPUT, .DRAW_INDIRECT},
		dstStageMask = {.COMPUTE_SHADER},
	})
	vk.CmdDispatch(cmd.backend.buffer, u32(groups.x), u32(groups.y), u32(groups.z))
	_memory_barrier(cmd.backend.buffer, {
		srcStageMask  = {.COMPUTE_SHADER},
		srcAccessMask = {.SHADER_WRITE},
		dstStageMask  = _SHADERS + {.INDEX_INPUT, .DRAW_INDIRECT, .COPY},
		dstAccessMask = {.SHADER_READ, .SHADER_WRITE, .INDEX_READ, .INDIRECT_COMMAND_READ, .TRANSFER_READ},
	})
}

@(private)
_cmd_dispatch_indirect :: proc(cmd: ^Command_Buffer, commands: Buffer, offset: int) {
	from := _get_buffer(&cmd.device.backend, commands)
	assert(offset >= 0 && offset + size_of(vk.DispatchIndirectCommand) <= from.size, "commands outside of the buffer")
	// Whoever still reads the buffers, also in the previous frame, has to finish before we overwrite them.
	_memory_barrier(cmd.backend.buffer, {
		srcStageMask = _SHADERS + {.INDEX_INPUT, .DRAW_INDIRECT},
		dstStageMask = {.COMPUTE_SHADER},
	})
	vk.CmdDispatchIndirect(cmd.backend.buffer, from.buffer, vk.DeviceSize(offset))
	_memory_barrier(cmd.backend.buffer, {
		srcStageMask  = {.COMPUTE_SHADER},
		srcAccessMask = {.SHADER_WRITE},
		dstStageMask  = _SHADERS + {.INDEX_INPUT, .DRAW_INDIRECT, .COPY},
		dstAccessMask = {.SHADER_READ, .SHADER_WRITE, .INDEX_READ, .INDIRECT_COMMAND_READ, .TRANSFER_READ},
	})
}

@(private)
_cmd_set_scissor :: proc(cmd: ^Command_Buffer, position, size: [2]int) {
	vk.CmdSetScissor(cmd.backend.buffer, 0, 1, &vk.Rect2D{
		offset = {i32(position.x), i32(position.y)},
		extent = {u32(size.x), u32(size.y)},
	})
}

@(private)
_cmd_push_constants :: proc(cmd: ^Command_Buffer, data: []byte) {
	vk.CmdPushConstants(cmd.backend.buffer, cmd.device.backend.pipeline_layout, _SHADER_STAGES, 0, u32(len(data)), raw_data(data))
}

@(private)
_cmd_draw :: proc(cmd: ^Command_Buffer, vertex_count, instance_count: int) {
	vk.CmdDraw(cmd.backend.buffer, u32(vertex_count), u32(instance_count), 0, 0)
}

@(private)
_cmd_draw_indexed :: proc(cmd: ^Command_Buffer, indices: Buffer, first, count: int) {
	vk.CmdBindIndexBuffer(cmd.backend.buffer, _get_buffer(&cmd.device.backend, indices).buffer, 0, .UINT32)
	vk.CmdDrawIndexed(cmd.backend.buffer, u32(count), 1, u32(first), 0, 0)
}

@(private)
_cmd_draw_indexed_indirect :: proc(cmd: ^Command_Buffer, indices, commands: Buffer, offset: int) {
	#assert(size_of(Indirect_Draw) == size_of(vk.DrawIndexedIndirectCommand))
	d    := &cmd.device.backend
	from := _get_buffer(d, commands)
	assert(offset >= 0 && offset + size_of(Indirect_Draw) <= from.size, "commands outside of the buffer")
	vk.CmdBindIndexBuffer(cmd.backend.buffer, _get_buffer(d, indices).buffer, 0, .UINT32)
	vk.CmdDrawIndexedIndirect(cmd.backend.buffer, from.buffer, vk.DeviceSize(offset), 1, size_of(Indirect_Draw))
}

@(private)
_cmd_copy_buffer :: proc(cmd: ^Command_Buffer, from: Buffer, from_offset: int, to: Buffer, to_offset: int, size: int) {
	d := &cmd.device.backend
	source, target := _get_buffer(d, from), _get_buffer(d, to)
	assert(from_offset + size <= source.size && to_offset + size <= target.size, "copy outside of a buffer")
	vk.CmdCopyBuffer(cmd.backend.buffer, source.buffer, target.buffer, 1, &vk.BufferCopy{
		srcOffset = vk.DeviceSize(from_offset),
		dstOffset = vk.DeviceSize(to_offset),
		size      = vk.DeviceSize(size),
	})
	// The GPU overlaps commands where it can. This makes shaders wait until the copy is done.
	_memory_barrier(cmd.backend.buffer, {
		srcStageMask  = {.COPY},
		srcAccessMask = {.TRANSFER_WRITE},
		dstStageMask  = _SHADERS + {.INDEX_INPUT, .DRAW_INDIRECT},
		dstAccessMask = {.SHADER_READ, .INDEX_READ, .INDIRECT_COMMAND_READ},
	})
}

@(private)
_cmd_copy_to_texture :: proc(cmd: ^Command_Buffer, from: Buffer, from_offset: int, to: Texture, corner, size: [2]int, all_mipmaps: bool) {
	d := &cmd.device.backend
	source, t := _get_buffer(d, from), _get_texture(d, to)
	assert(t.readable && !t.is_depth, "cannot copy to this texture")
	is_part := size != {}
	size    := size if is_part else t.size
	assert(!is_part || t.depth == 1, "cannot copy to a part of a texture with a depth")
	assert(corner.x >= 0 && corner.y >= 0 && corner.x + size.x <= t.size.x && corner.y + size.y <= t.size.y, "copy outside of a texture")
	assert(!is_compressed(t.format) || (corner % 4 == {} && (!is_part || size % 4 == {})), "copy of a part of a compressed block")
	assert(!is_part || !all_mipmaps, "a part of a texture can only be copied to its full size")
	needed, mipmap, depth := 0, size, t.depth
	for _ in 0..<(t.mipmaps if all_mipmaps else 1) {
		needed += image_bytes(t.format, mipmap) * depth
		mipmap  = mipmap_size(mipmap)
		depth   = max(depth / 2, 1)
	}
	assert(from_offset >= 0 && from_offset + needed <= source.size, "copy outside of a buffer")

	_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
		srcStageMask     = _SHADERS + {.COLOR_ATTACHMENT_OUTPUT},
		srcAccessMask    = {.COLOR_ATTACHMENT_WRITE},
		dstStageMask     = {.COPY},
		dstAccessMask    = {.TRANSFER_WRITE},
		oldLayout        = t.layout if is_part else .UNDEFINED, // nothing in it has to stay
		newLayout        = .TRANSFER_DST_OPTIMAL,
		image            = t.image,
		subresourceRange = _mipmaps(0, t.mipmaps),
	})
	if all_mipmaps {
		_copy_mipmaps(cmd.backend.buffer, source.buffer, from_offset, t^)
	} else {
		vk.CmdCopyBufferToImage(cmd.backend.buffer, source.buffer, t.image, .TRANSFER_DST_OPTIMAL, 1, &vk.BufferImageCopy{
			bufferOffset     = vk.DeviceSize(from_offset),
			imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			imageOffset      = {i32(corner.x), i32(corner.y), 0},
			imageExtent      = {u32(size.x), u32(size.y), u32(t.depth)},
		})
	}
	_image_barrier(cmd.backend.buffer, vk.ImageMemoryBarrier2{
		srcStageMask     = {.COPY},
		srcAccessMask    = {.TRANSFER_WRITE},
		dstStageMask     = _SHADERS,
		dstAccessMask    = {.SHADER_SAMPLED_READ},
		oldLayout        = .TRANSFER_DST_OPTIMAL,
		newLayout        = .SHADER_READ_ONLY_OPTIMAL,
		image            = t.image,
		subresourceRange = _mipmaps(0, t.mipmaps),
	})
	t.layout = .SHADER_READ_ONLY_OPTIMAL
}

// All stages that run shaders, for barriers.
@(private)
_SHADERS :: vk.PipelineStageFlags2{.VERTEX_SHADER, .FRAGMENT_SHADER, .COMPUTE_SHADER}

// `count` mipmaps of an image, from `first`.
@(private)
_mipmaps :: proc(first, count: int, is_depth := false) -> vk.ImageSubresourceRange {
	return {aspectMask = {.DEPTH} if is_depth else {.COLOR}, baseMipLevel = u32(first), levelCount = u32(count), layerCount = 1}
}

@(private="file")
_memory_barrier :: proc(cmd: vk.CommandBuffer, barrier: vk.MemoryBarrier2) {
	barrier := barrier
	barrier.sType = .MEMORY_BARRIER_2
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{
		sType              = .DEPENDENCY_INFO,
		memoryBarrierCount = 1,
		pMemoryBarriers    = &barrier,
	})
}

@(private)
_image_barrier :: proc(cmd: vk.CommandBuffer, barrier: vk.ImageMemoryBarrier2) {
	barrier := barrier
	barrier.sType               = .IMAGE_MEMORY_BARRIER_2
	barrier.srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED
	barrier.dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED
	vk.CmdPipelineBarrier2(cmd, &vk.DependencyInfo{
		sType                   = .DEPENDENCY_INFO,
		imageMemoryBarrierCount = 1,
		pImageMemoryBarriers    = &barrier,
	})
}

// Memory for commands, and a list of commands in it.
@(private)
_commands_create :: proc(d: ^_Device, pool: ^vk.CommandPool, buffer: ^vk.CommandBuffer) -> Error {
	_check(vk.CreateCommandPool(d.logical, &vk.CommandPoolCreateInfo{
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.TRANSIENT},
		queueFamilyIndex = d.queue_family,
	}, nil, pool)) or_return
	return _check(vk.AllocateCommandBuffers(d.logical, &vk.CommandBufferAllocateInfo{
		sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
		commandPool        = pool^,
		level              = .PRIMARY,
		commandBufferCount = 1,
	}, buffer))
}

@(private)
_commands_begin :: proc(buffer: vk.CommandBuffer) -> Error {
	return _check(vk.BeginCommandBuffer(buffer, &vk.CommandBufferBeginInfo{
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	}))
}

@(private="file")
_create_semaphore :: proc(d: ^_Device, semaphore: ^vk.Semaphore) -> Error {
	return _check(vk.CreateSemaphore(d.logical, &vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO}, nil, semaphore))
}

}
