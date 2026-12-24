#+build linux, windows
package gpu

// Buffers, textures and pipelines.

import "base:runtime"
import hm "core:container/handle_map"
import "core:log"
import "core:strings"
import vk "vendor:vulkan"

when FORGE_GPU == "vulkan" {

@(private)
_Buffer :: struct {
	handle:  Buffer,
	buffer:  vk.Buffer,
	memory:  vk.DeviceMemory,
	size:    int,
	bytes:   []byte, // nil if the CPU can't reach it
	address: Address,
}

@(private)
_Pipeline :: struct {
	handle:     Pipeline,
	pipeline:   vk.Pipeline,
	is_compute: bool,
}

// The kinds of shaders that can use textures and push constants.
@(private)
_SHADER_STAGES :: vk.ShaderStageFlags{.VERTEX, .FRAGMENT, .COMPUTE}

@(private)
_Texture :: struct {
	handle:   Texture,
	readable: bool, // by shaders, so it's in the bindless array. Only the images of a swapchain aren't.
	depth:    bool,
	layout:   vk.ImageLayout, // of targets that shaders can read, after the commands so far. See _target_barrier.
	image:    vk.Image,
	memory:   vk.DeviceMemory, // zero for the images of a swapchain, which owns them
	view:     vk.ImageView, // how to interpret the image; most of Vulkan wants this rather than the image
	target:   vk.ImageView, // only the largest mipmap, to draw to. Zero if there is only one.
	size:     [2]int,
	mipmaps:  int,
}

@(private)
_buffer_create :: proc(device: ^Device, size: int, gpu_only := false) -> (handle: Buffer, err: Error) {
	d := &device.backend

	b := _Buffer{size = size}
	defer if err != nil { _buffer_free(d, &b) }

	_check(vk.CreateBuffer(d.logical, &vk.BufferCreateInfo{
		sType = .BUFFER_CREATE_INFO,
		size  = vk.DeviceSize(size),
		usage = {.STORAGE_BUFFER, .SHADER_DEVICE_ADDRESS, .TRANSFER_SRC, .TRANSFER_DST, .INDEX_BUFFER},
	}, nil, &b.buffer)) or_return

	// A buffer starts without memory, and says which of the device's memory types it can live in.
	requirements: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(d.logical, b.buffer, &requirements)

	// HOST_VISIBLE: the CPU can map it. HOST_COHERENT: writes reach the GPU without explicit flushes.
	// DEVICE_LOCAL: on the graphics card. All three together is also known as "resizable BAR".
	// Without it, many computers have only 256 MB of that kind. When that's full, the GPU has to read from the
	// computer's memory, which is slower.
	// TODO: drivers allow as few as 4096 allocations. Take buffers from larger blocks before we have many.
	kinds := [2]vk.MemoryPropertyFlags{{.HOST_VISIBLE, .HOST_COHERENT, .DEVICE_LOCAL}, {.HOST_VISIBLE, .HOST_COHERENT}}
	if gpu_only { kinds = {0..<2 = {.DEVICE_LOCAL}} }
	allocated := false
	for properties in kinds {
		memory_type := _find_memory_type(d, requirements.memoryTypeBits, properties) or_continue
		result := vk.AllocateMemory(d.logical, &vk.MemoryAllocateInfo{
			sType           = .MEMORY_ALLOCATE_INFO,
			pNext           = &vk.MemoryAllocateFlagsInfo{
				sType = .MEMORY_ALLOCATE_FLAGS_INFO,
				flags = {.DEVICE_ADDRESS},
			},
			allocationSize  = requirements.size,
			memoryTypeIndex = memory_type,
		}, nil, &b.memory)
		if result == .ERROR_OUT_OF_DEVICE_MEMORY { continue }
		_check(result) or_return
		allocated = true
		break
	}
	if !allocated {
		return {}, .Out_Of_Memory
	}
	_check(vk.BindBufferMemory(d.logical, b.buffer, b.memory, 0)) or_return

	if !gpu_only {
		mapped: rawptr
		_check(vk.MapMemory(d.logical, b.memory, 0, vk.DeviceSize(vk.WHOLE_SIZE), {}, &mapped)) or_return
		b.bytes = ([^]byte)(mapped)[:size]
	}

	b.address = Address(vk.GetBufferDeviceAddress(d.logical, &vk.BufferDeviceAddressInfo{
		sType  = .BUFFER_DEVICE_ADDRESS_INFO,
		buffer = b.buffer,
	}))

	ok: bool
	if handle, ok = hm.add(&d.buffers, b); !ok {
		return {}, .Out_Of_Handles
	}
	return handle, nil
}

@(private)
_buffer_destroy :: proc(device: ^Device, handle: Buffer) {
	d := &device.backend
	_buffer_free(d, _get_buffer(d, handle))
	hm.remove(&d.buffers, handle)
}

@(private)
_buffer_free :: proc(d: ^_Device, b: ^_Buffer) {
	vk.DestroyBuffer(d.logical, b.buffer, nil)
	vk.FreeMemory(d.logical, b.memory, nil) // also unmaps it
}

@(private)
_buffer_bytes :: proc(device: ^Device, handle: Buffer) -> []byte {
	bytes := _get_buffer(&device.backend, handle).bytes
	assert(bytes != nil, "the CPU can't reach a gpu_only buffer")
	return bytes
}

@(private)
_buffer_address :: proc(device: ^Device, handle: Buffer) -> Address {
	return _get_buffer(&device.backend, handle).address
}

@(private)
_get_buffer :: proc(d: ^_Device, handle: Buffer) -> ^_Buffer {
	b, ok := hm.get(&d.buffers, handle)
	assert(ok, "invalid or destroyed buffer")
	return b
}

@(private="file")
_find_memory_type :: proc(d: ^_Device, allowed: u32, flags: vk.MemoryPropertyFlags) -> (index: u32, ok: bool) {
	for i in 0..<d.memory.memoryTypeCount {
		if allowed & (1 << i) != 0 && flags <= d.memory.memoryTypes[i].propertyFlags {
			return i, true
		}
	}
	return
}

@(private)
_texture_create :: proc(device: ^Device, desc: Texture_Desc) -> (handle: Texture, err: Error) {
	d := &device.backend

	is_depth := desc.format == .D32_Float
	t: _Texture
	t.readable = true
	t.depth    = is_depth
	t.size     = desc.size
	t.mipmaps  = max(desc.mipmaps, 1)
	defer if err != nil { _texture_free(d, &t) }

	_check(vk.CreateImage(d.logical, &vk.ImageCreateInfo{
		sType       = .IMAGE_CREATE_INFO,
		imageType   = .D2,
		format      = _FORMATS[desc.format],
		extent      = {u32(desc.size.x), u32(desc.size.y), 1},
		mipLevels   = u32(max(desc.mipmaps, 1)),
		arrayLayers = 1,
		samples     = {._1},
		tiling      = .OPTIMAL, // the driver arranges the pixels as it likes, usually in small tiles
		usage       = {.SAMPLED, .TRANSFER_DST} if desc.pixels != nil else {.SAMPLED, .DEPTH_STENCIL_ATTACHMENT} if is_depth else {.SAMPLED, .COLOR_ATTACHMENT} if t.mipmaps == 1 else {.SAMPLED, .COLOR_ATTACHMENT, .TRANSFER_SRC, .TRANSFER_DST},
	}, nil, &t.image)) or_return

	requirements: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(d.logical, t.image, &requirements)
	memory_type, found := _find_memory_type(d, requirements.memoryTypeBits, {.DEVICE_LOCAL})
	if !found {
		return {}, .Out_Of_Memory
	}
	_check(vk.AllocateMemory(d.logical, &vk.MemoryAllocateInfo{
		sType           = .MEMORY_ALLOCATE_INFO,
		allocationSize  = requirements.size,
		memoryTypeIndex = memory_type,
	}, nil, &t.memory)) or_return
	_check(vk.BindImageMemory(d.logical, t.image, t.memory, 0)) or_return

	_check(vk.CreateImageView(d.logical, &vk.ImageViewCreateInfo{
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = t.image,
		viewType         = .D2,
		format           = _FORMATS[desc.format],
		subresourceRange = {aspectMask = {.DEPTH} if is_depth else {.COLOR}, levelCount = vk.REMAINING_MIP_LEVELS, layerCount = 1},
	}, nil, &t.view)) or_return

	if desc.pixels == nil && t.mipmaps > 1 {
		_check(vk.CreateImageView(d.logical, &vk.ImageViewCreateInfo{
			sType            = .IMAGE_VIEW_CREATE_INFO,
			image            = t.image,
			viewType         = .D2,
			format           = _FORMATS[desc.format],
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}, nil, &t.target)) or_return
	}

	if desc.pixels != nil {
		_upload_pixels(device, t.image, desc) or_return
	}

	ok: bool
	if handle, ok = hm.add(&d.textures, t); !ok {
		return {}, .Out_Of_Handles
	}
	_bindless_write(d, u32(handle.idx), t.view)
	return handle, nil
}

/*
Images on the graphics card are arranged in a way only the driver knows, so we can't write them directly.
We write the pixels to a temporary ("staging") buffer, and the GPU copies and rearranges them.
*/
@(private="file")
_upload_pixels :: proc(device: ^Device, image: vk.Image, desc: Texture_Desc) -> Error {
	d := &device.backend
	all_mipmaps := vk.ImageSubresourceRange{aspectMask = {.COLOR}, levelCount = vk.REMAINING_MIP_LEVELS, layerCount = 1}

	staging := _buffer_create(device, len(desc.pixels)) or_return
	defer _buffer_destroy(device, staging)
	copy(_buffer_bytes(device, staging), desc.pixels)

	pool: vk.CommandPool
	_check(vk.CreateCommandPool(d.logical, &vk.CommandPoolCreateInfo{
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.TRANSIENT},
		queueFamilyIndex = d.queue_family,
	}, nil, &pool)) or_return
	defer vk.DestroyCommandPool(d.logical, pool, nil)

	cmd: vk.CommandBuffer
	_check(vk.AllocateCommandBuffers(d.logical, &vk.CommandBufferAllocateInfo{
		sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
		commandPool        = pool,
		level              = .PRIMARY,
		commandBufferCount = 1,
	}, &cmd)) or_return
	_check(vk.BeginCommandBuffer(cmd, &vk.CommandBufferBeginInfo{
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	})) or_return

	_image_barrier(cmd, vk.ImageMemoryBarrier2{
		dstStageMask     = {.COPY},
		dstAccessMask    = {.TRANSFER_WRITE},
		oldLayout        = .UNDEFINED,
		newLayout        = .TRANSFER_DST_OPTIMAL,
		image            = image,
		subresourceRange = all_mipmaps,
	})
	offset, size := 0, desc.size
	for mipmap in 0..<max(desc.mipmaps, 1) {
		vk.CmdCopyBufferToImage(cmd, _get_buffer(d, staging).buffer, image, .TRANSFER_DST_OPTIMAL, 1, &vk.BufferImageCopy{
			bufferOffset     = vk.DeviceSize(offset),
			imageSubresource = {aspectMask = {.COLOR}, mipLevel = u32(mipmap), layerCount = 1},
			imageExtent      = {u32(size.x), u32(size.y), 1},
		})
		offset += image_bytes(desc.format, size)
		size    = mipmap_size(size)
	}
	_image_barrier(cmd, vk.ImageMemoryBarrier2{
		srcStageMask     = {.COPY},
		srcAccessMask    = {.TRANSFER_WRITE},
		dstStageMask     = {.VERTEX_SHADER, .FRAGMENT_SHADER, .COMPUTE_SHADER},
		dstAccessMask    = {.SHADER_SAMPLED_READ},
		oldLayout        = .TRANSFER_DST_OPTIMAL,
		newLayout        = .SHADER_READ_ONLY_OPTIMAL,
		image            = image,
		subresourceRange = all_mipmaps,
	})
	_check(vk.EndCommandBuffer(cmd)) or_return

	_check(vk.QueueSubmit2(d.queue, 1, &vk.SubmitInfo2{
		sType                  = .SUBMIT_INFO_2,
		commandBufferInfoCount = 1,
		pCommandBufferInfos    = &vk.CommandBufferSubmitInfo{
			sType         = .COMMAND_BUFFER_SUBMIT_INFO,
			commandBuffer = cmd,
		},
	}, 0)) or_return
	// TODO: this stalls everything. Terrain needs uploads that happen while we keep drawing.
	return _check(vk.QueueWaitIdle(d.queue))
}

@(private)
_texture_index :: proc(device: ^Device, handle: Texture) -> u32 {
	assert(_get_texture(&device.backend, handle).readable, "shaders cannot read this texture")
	return u32(handle.idx)
}

@(private)
_texture_destroy :: proc(device: ^Device, handle: Texture) {
	d := &device.backend
	t := _get_texture(d, handle)
	assert(t.memory != 0, "swapchain textures cannot be destroyed")
	_texture_free(d, t)
	hm.remove(&d.textures, handle)
}

@(private)
_texture_free :: proc(d: ^_Device, t: ^_Texture) {
	vk.DestroyImageView(d.logical, t.view, nil)
	vk.DestroyImageView(d.logical, t.target, nil)
	vk.DestroyImage(d.logical, t.image, nil)
	vk.FreeMemory(d.logical, t.memory, nil)
}

@(private)
_pipeline_create :: proc(device: ^Device, desc: Pipeline_Desc) -> (handle: Pipeline, err: Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	d := &device.backend

	module := _shader_module_create(d, desc.shader) or_return
	defer vk.DestroyShaderModule(d.logical, module, nil) // only needed during creation

	stages := [?]vk.PipelineShaderStageCreateInfo{
		{
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.VERTEX},
			module = module,
			pName  = strings.clone_to_cstring(desc.vertex_entry, context.temp_allocator),
		},
		{
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.FRAGMENT},
			module = module,
			pName  = strings.clone_to_cstring(desc.fragment_entry, context.temp_allocator),
		},
	}

	formats: [MAX_COLOR_TARGETS]vk.Format
	blends:  [MAX_COLOR_TARGETS]vk.PipelineColorBlendAttachmentState
	for format, i in desc.color_formats {
		formats[i] = _FORMATS[format]
		blends[i]  = {
			// Alpha: color = new * new.alpha + old * (1 - new.alpha)
			// Add:   color = new + old
			blendEnable         = desc.blend != .None,
			srcColorBlendFactor = .ONE if desc.blend == .Add else .SRC_ALPHA,
			dstColorBlendFactor = .ONE if desc.blend == .Add else .ONE_MINUS_SRC_ALPHA,
			srcAlphaBlendFactor = .ONE,
			dstAlphaBlendFactor = .ONE_MINUS_SRC_ALPHA,
			colorWriteMask      = {.R, .G, .B, .A},
		}
	}

	// "Dynamic" state is set by commands instead of being fixed in the pipeline.
	dynamic_states := [?]vk.DynamicState{.VIEWPORT, .SCISSOR}

	pipeline: vk.Pipeline
	_check(vk.CreateGraphicsPipelines(d.logical, 0, 1, &vk.GraphicsPipelineCreateInfo{
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &vk.PipelineRenderingCreateInfo{
			sType                   = .PIPELINE_RENDERING_CREATE_INFO,
			colorAttachmentCount    = u32(len(desc.color_formats)),
			pColorAttachmentFormats = raw_data(&formats),
			depthAttachmentFormat   = _FORMATS[desc.depth_format],
		},
		stageCount          = len(stages),
		pStages             = raw_data(&stages),
		// Empty: shaders fetch vertices through a pointer, not through fixed hardware state.
		pVertexInputState   = &vk.PipelineVertexInputStateCreateInfo{
			sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
		},
		pInputAssemblyState = &vk.PipelineInputAssemblyStateCreateInfo{
			sType    = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
			topology = .TRIANGLE_LIST,
		},
		pViewportState      = &vk.PipelineViewportStateCreateInfo{
			sType         = .PIPELINE_VIEWPORT_STATE_CREATE_INFO,
			viewportCount = 1,
			scissorCount  = 1,
		},
		pRasterizationState = &vk.PipelineRasterizationStateCreateInfo{
			sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
			polygonMode = .FILL,
			lineWidth   = 1,
		},
		pMultisampleState   = &vk.PipelineMultisampleStateCreateInfo{
			sType                = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
			rasterizationSamples = {._1},
		},
		pDepthStencilState  = &vk.PipelineDepthStencilStateCreateInfo{
			sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
			depthTestEnable  = desc.depth_format != .Unknown,
			depthWriteEnable = b32(desc.depth_write),
			depthCompareOp   = _COMPARE_OPS[desc.depth_compare],
		},
		pColorBlendState    = &vk.PipelineColorBlendStateCreateInfo{
			sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
			attachmentCount = u32(len(desc.color_formats)),
			pAttachments    = raw_data(&blends),
		},
		pDynamicState       = &vk.PipelineDynamicStateCreateInfo{
			sType             = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
			dynamicStateCount = len(dynamic_states),
			pDynamicStates    = raw_data(&dynamic_states),
		},
		layout              = d.pipeline_layout,
	}, nil, &pipeline)) or_return

	return _pipeline_add(d, {pipeline = pipeline})
}

@(private)
_compute_pipeline_create :: proc(device: ^Device, shader: []u32, entry: string) -> (handle: Pipeline, err: Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	d := &device.backend

	module := _shader_module_create(d, shader) or_return
	defer vk.DestroyShaderModule(d.logical, module, nil)

	pipeline: vk.Pipeline
	_check(vk.CreateComputePipelines(d.logical, 0, 1, &vk.ComputePipelineCreateInfo{
		sType  = .COMPUTE_PIPELINE_CREATE_INFO,
		stage  = {
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.COMPUTE},
			module = module,
			pName  = strings.clone_to_cstring(entry, context.temp_allocator),
		},
		layout = d.pipeline_layout,
	}, nil, &pipeline)) or_return
	return _pipeline_add(d, {pipeline = pipeline, is_compute = true})
}

@(private="file")
_shader_module_create :: proc(d: ^_Device, shader: []u32) -> (module: vk.ShaderModule, err: Error) {
	err = _check(vk.CreateShaderModule(d.logical, &vk.ShaderModuleCreateInfo{
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(shader) * size_of(u32),
		pCode    = raw_data(shader),
	}, nil, &module))
	return
}

@(private="file")
_pipeline_add :: proc(d: ^_Device, pipeline: _Pipeline) -> (handle: Pipeline, err: Error) {
	ok: bool
	if handle, ok = hm.add(&d.pipelines, pipeline); !ok {
		log.error("Too many pipelines")
		vk.DestroyPipeline(d.logical, pipeline.pipeline, nil)
		return {}, .Out_Of_Handles
	}
	return handle, nil
}

@(private="file")
_COMPARE_OPS := [Compare_Op]vk.CompareOp{
	.Always        = .ALWAYS,
	.Less          = .LESS,
	.Less_Equal    = .LESS_OR_EQUAL,
	.Greater       = .GREATER,
	.Greater_Equal = .GREATER_OR_EQUAL,
	.Equal         = .EQUAL,
}

@(private)
_pipeline_destroy :: proc(device: ^Device, handle: Pipeline) {
	d := &device.backend
	vk.DestroyPipeline(d.logical, _get_pipeline(d, handle).pipeline, nil)
	hm.remove(&d.pipelines, handle)
}

@(private)
_get_pipeline :: proc(d: ^_Device, handle: Pipeline) -> ^_Pipeline {
	p, ok := hm.get(&d.pipelines, handle)
	assert(ok, "invalid or destroyed pipeline")
	return p
}

@(private)
_get_texture :: proc(d: ^_Device, handle: Texture) -> ^_Texture {
	t, ok := hm.get(&d.textures, handle)
	assert(ok, "invalid or destroyed texture")
	return t
}

}
