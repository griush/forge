#+build linux, windows
package gpu

/*
One array with every texture, which is available to all shaders all the time.

Shaders can't use a texture's address like they can with buffers. They need a "descriptor": a small
driver-specific description of the texture. Descriptors live in "sets", and commands choose which set
shaders see. Traditionally, every material has its own set, and switching between them for every object
is slow and complicated. We have a single set with room for MAX_TEXTURES, chosen once per frame. The index
of a texture's handle is also its place in the array.
*/

import vk "vendor:vulkan"

when FORGE_GPU == "vulkan" {

@(private)
_Bindless :: struct {
	layout:   vk.DescriptorSetLayout, // what is in the set
	pool:     vk.DescriptorPool,      // the memory it comes from
	set:      vk.DescriptorSet,
	samplers: [Sampler]vk.Sampler,
	shadow:   vk.Sampler,
}

@(private)
_bindless_create :: proc(d: ^_Device, features: Features) -> Error {
	b := &d.bindless

	for &sampler, kind in b.samplers {
		filter:  vk.Filter             = .NEAREST if kind == .Nearest_Clamp else .LINEAR
		address: vk.SamplerAddressMode = .REPEAT  if kind == .Linear_Repeat || kind == .Sharp_Repeat else .CLAMP_TO_EDGE
		_check(vk.CreateSampler(d.logical, &vk.SamplerCreateInfo{
			sType            = .SAMPLER_CREATE_INFO,
			magFilter        = filter,
			minFilter        = filter,
			mipmapMode       = .LINEAR if filter == .LINEAR else .NEAREST,
			addressModeU     = address,
			addressModeV     = address,
			addressModeW     = address,
			anisotropyEnable = kind == .Sharp_Repeat && .Sharp_Textures in features,
			maxAnisotropy    = 8,
			maxLod           = vk.LOD_CLAMP_NONE,
		}, nil, &sampler)) or_return
	}

	_check(vk.CreateSampler(d.logical, &vk.SamplerCreateInfo{
		sType         = .SAMPLER_CREATE_INFO,
		magFilter     = .LINEAR,
		minFilter     = .LINEAR,
		addressModeU  = .CLAMP_TO_EDGE,
		addressModeV  = .CLAMP_TO_EDGE,
		addressModeW  = .CLAMP_TO_EDGE,
		compareEnable = true,
		compareOp     = .GREATER_OR_EQUAL,
	}, nil, &b.shadow)) or_return

	bindings := [?]vk.DescriptorSetLayoutBinding{
		{
			binding         = 0,
			descriptorType  = .SAMPLED_IMAGE,
			descriptorCount = MAX_TEXTURES,
			stageFlags      = _SHADER_STAGES,
		},
		{
			binding            = 1,
			descriptorType     = .SAMPLER,
			descriptorCount    = len(Sampler),
			stageFlags         = _SHADER_STAGES,
			pImmutableSamplers = raw_data(&b.samplers),
		},
		{
			binding            = 2,
			descriptorType     = .SAMPLER,
			descriptorCount    = 1,
			stageFlags         = _SHADER_STAGES,
			pImmutableSamplers = &b.shadow,
		},
		{
			// 3D textures are another type for shaders, so they can't be in the first array. Their places in this one are the same
			// as they would be there, which leaves holes in both. That costs nothing.
			binding         = 3,
			descriptorType  = .SAMPLED_IMAGE,
			descriptorCount = MAX_TEXTURES,
			stageFlags      = _SHADER_STAGES,
		},
	}
	// Not every place in the array has a texture, and we can fill free places while the GPU uses others.
	flags := [len(bindings)]vk.DescriptorBindingFlags{
		{.PARTIALLY_BOUND, .UPDATE_AFTER_BIND, .UPDATE_UNUSED_WHILE_PENDING},
		{},
		{},
		{.PARTIALLY_BOUND, .UPDATE_AFTER_BIND, .UPDATE_UNUSED_WHILE_PENDING},
	}
	_check(vk.CreateDescriptorSetLayout(d.logical, &vk.DescriptorSetLayoutCreateInfo{
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		pNext        = &vk.DescriptorSetLayoutBindingFlagsCreateInfo{
			sType         = .DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
			bindingCount  = len(flags),
			pBindingFlags = raw_data(&flags),
		},
		flags        = {.UPDATE_AFTER_BIND_POOL},
		bindingCount = len(bindings),
		pBindings    = raw_data(&bindings),
	}, nil, &b.layout)) or_return

	sizes := [?]vk.DescriptorPoolSize{
		{type = .SAMPLED_IMAGE, descriptorCount = MAX_TEXTURES * 2},
		{type = .SAMPLER,       descriptorCount = len(Sampler) + 1},
	}
	_check(vk.CreateDescriptorPool(d.logical, &vk.DescriptorPoolCreateInfo{
		sType         = .DESCRIPTOR_POOL_CREATE_INFO,
		flags         = {.UPDATE_AFTER_BIND},
		maxSets       = 1,
		poolSizeCount = len(sizes),
		pPoolSizes    = raw_data(&sizes),
	}, nil, &b.pool)) or_return

	return _check(vk.AllocateDescriptorSets(d.logical, &vk.DescriptorSetAllocateInfo{
		sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
		descriptorPool     = b.pool,
		descriptorSetCount = 1,
		pSetLayouts        = &b.layout,
	}, &b.set))
}

@(private)
_bindless_destroy :: proc(d: ^_Device) {
	vk.DestroyDescriptorPool(d.logical, d.bindless.pool, nil) // also frees the set
	vk.DestroyDescriptorSetLayout(d.logical, d.bindless.layout, nil)
	for sampler in d.bindless.samplers {
		vk.DestroySampler(d.logical, sampler, nil)
	}
	vk.DestroySampler(d.logical, d.bindless.shadow, nil)
}

@(private)
_bindless_write :: proc(d: ^_Device, index: u32, view: vk.ImageView, is_volume: bool) {
	vk.UpdateDescriptorSets(d.logical, 1, &vk.WriteDescriptorSet{
		sType           = .WRITE_DESCRIPTOR_SET,
		dstSet          = d.bindless.set,
		dstBinding      = 3 if is_volume else 0,
		dstArrayElement = index,
		descriptorCount = 1,
		descriptorType  = .SAMPLED_IMAGE,
		pImageInfo      = &vk.DescriptorImageInfo{
			imageView   = view,
			imageLayout = .SHADER_READ_ONLY_OPTIMAL,
		},
	}, 0, nil)
}

// All pipelines have the same layout, so this stays valid for the whole command buffer.
@(private)
_bindless_bind :: proc(d: ^_Device, cmd: vk.CommandBuffer) {
	vk.CmdBindDescriptorSets(cmd, .GRAPHICS, d.pipeline_layout, 0, 1, &d.bindless.set, 0, nil)
	vk.CmdBindDescriptorSets(cmd, .COMPUTE,  d.pipeline_layout, 0, 1, &d.bindless.set, 0, nil)
}

}
