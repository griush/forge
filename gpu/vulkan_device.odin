#+build linux, windows
package gpu

// Finding the Vulkan driver, choosing a graphics card, and reporting mistakes.

import "base:runtime"
import hm "core:container/handle_map"
import "core:dynlib"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import vk "vendor:vulkan"

when FORGE_GPU == "vulkan" {

@(private)
_Device :: struct {
	ctx:              runtime.Context, // for the validation callback, which is called from C
	library:          dynlib.Library,
	instance:         vk.Instance,     // our connection to the Vulkan loader
	messenger:        vk.DebugUtilsMessengerEXT,
	surface_exts:     bit_set[_Surface_Extension],

	physical:         vk.PhysicalDevice, // the graphics card
	logical:          vk.Device,         // our session with it
	memory:           vk.PhysicalDeviceMemoryProperties,
	queue:            vk.Queue,          // where work is submitted
	queue_family:     u32,
	timestamp_period: f64,              // seconds per step of the GPU's clock, or 0 if it has none
	timestamp_bits:   uint,             // its clock starts over after this many

	// Shared by all pipelines: shaders get MAX_PUSH_CONSTANTS_SIZE bytes and the array of textures.
	pipeline_layout:  vk.PipelineLayout,
	bindless:         _Bindless,

	buffers:          hm.Static_Handle_Map(MAX_BUFFERS, _Buffer, Buffer),
	pipelines:        hm.Static_Handle_Map(MAX_PIPELINES, _Pipeline, Pipeline),
	textures:         hm.Static_Handle_Map(MAX_TEXTURES, _Texture, Texture),
}

@(private)
_Surface_Extension :: enum { Wayland, Xlib, Win32 }

@(private="file")
VALIDATION_LAYER :: "VK_LAYER_KHRONOS_validation"

@(private)
_device_create :: proc(device: ^Device, desc: Device_Desc) -> Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	device.backend.ctx = context
	_load_vulkan(device)           or_return
	_create_instance(device, desc) or_return
	_choose_physical(device, desc) or_return
	_create_logical(device)        or_return

	_bindless_create(&device.backend, device.features) or_return

	push_constants := vk.PushConstantRange{
		stageFlags = _SHADER_STAGES,
		size       = MAX_PUSH_CONSTANTS_SIZE,
	}
	return _check(vk.CreatePipelineLayout(device.backend.logical, &vk.PipelineLayoutCreateInfo{
		sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount         = 1,
		pSetLayouts            = &device.backend.bindless.layout,
		pushConstantRangeCount = 1,
		pPushConstantRanges    = &push_constants,
	}, nil, &device.backend.pipeline_layout))
}

// Also called on a device whose creation failed halfway.
@(private)
_device_destroy :: proc(device: ^Device) {
	d := &device.backend
	if d.logical != nil {
		buffers := hm.iterator_make(&d.buffers)
		for buffer, _ in hm.iterate(&buffers) {
			_buffer_free(d, buffer)
		}
		pipelines := hm.iterator_make(&d.pipelines)
		for pipeline, _ in hm.iterate(&pipelines) {
			vk.DestroyPipeline(d.logical, pipeline.pipeline, nil)
		}
		textures := hm.iterator_make(&d.textures)
		for texture, _ in hm.iterate(&textures) {
			_texture_free(d, texture)
		}
		vk.DestroyPipelineLayout(d.logical, d.pipeline_layout, nil)
		_bindless_destroy(d)
		vk.DestroyDevice(d.logical, nil)
	}
	if d.messenger != 0 {
		vk.DestroyDebugUtilsMessengerEXT(d.instance, d.messenger, nil)
	}
	if d.instance != nil {
		vk.DestroyInstance(d.instance, nil)
	}
	if d.library != nil {
		dynlib.unload_library(d.library)
	}
	delete(device.name, device.allocator)
}

@(private)
_device_wait_idle :: proc(device: ^Device) {
	_ = _check(vk.DeviceWaitIdle(device.backend.logical))
}

// Loaded at runtime rather than linked, so that without Vulkan we can report an error instead of not starting.
@(private="file")
_load_vulkan :: proc(device: ^Device) -> Error {
	LIBRARY :: "vulkan-1.dll" when ODIN_OS == .Windows else "libvulkan.so.1"
	library, loaded := dynlib.load_library(LIBRARY)
	if !loaded {
		log.error("Vulkan is not installed:", dynlib.last_error())
		return .Backend_Unavailable
	}
	device.backend.library = library

	get_instance_proc_addr, found := dynlib.symbol_address(library, "vkGetInstanceProcAddr")
	if !found {
		return .Backend_Unavailable
	}
	vk.load_proc_addresses_global(get_instance_proc_addr)
	return nil
}

@(private="file")
_create_instance :: proc(device: ^Device, desc: Device_Desc) -> Error {
	d := &device.backend

	version: u32
	if vk.EnumerateInstanceVersion != nil {
		_check(vk.EnumerateInstanceVersion(&version)) or_return
	}
	if version < vk.API_VERSION_1_3 {
		log.error("Vulkan 1.3 or newer is required")
		return .Backend_Unavailable
	}

	available := _list(vk.EnumerateInstanceExtensionProperties, vk.ExtensionProperties, cstring(nil)) or_return

	// We don't know yet which kind of window we'll get, so enable whatever there is.
	extensions := make([dynamic]cstring, context.temp_allocator)
	if !_has_extension(available, vk.KHR_SURFACE_EXTENSION_NAME) {
		log.error("Vulkan cannot draw to windows on this system")
		return .Backend_Unavailable
	}
	append(&extensions, vk.KHR_SURFACE_EXTENSION_NAME)
	if _has_extension(available, vk.KHR_WAYLAND_SURFACE_EXTENSION_NAME) {
		append(&extensions, vk.KHR_WAYLAND_SURFACE_EXTENSION_NAME)
		d.surface_exts += {.Wayland}
	}
	if _has_extension(available, vk.KHR_XLIB_SURFACE_EXTENSION_NAME) {
		append(&extensions, vk.KHR_XLIB_SURFACE_EXTENSION_NAME)
		d.surface_exts += {.Xlib}
	}
	if _has_extension(available, vk.KHR_WIN32_SURFACE_EXTENSION_NAME) {
		append(&extensions, vk.KHR_WIN32_SURFACE_EXTENSION_NAME)
		d.surface_exts += {.Win32}
	}

	// Vulkan itself does not check for mistakes. A "layer" sits between us and the driver, and does.
	validation := desc.validation && _has_validation_layer()
	if desc.validation && !validation {
		log.warn("Vulkan validation layers are not installed: mistakes will not be reported")
	}
	layers := []cstring{VALIDATION_LAYER}
	if validation {
		append(&extensions, vk.EXT_DEBUG_UTILS_EXTENSION_NAME)
	}

	messenger_info := vk.DebugUtilsMessengerCreateInfoEXT{
		sType           = .DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
		messageSeverity = {.WARNING, .ERROR},
		messageType     = {.GENERAL, .VALIDATION, .PERFORMANCE},
		pfnUserCallback = _on_validation_message,
		pUserData       = device,
	}

	_check(vk.CreateInstance(&vk.InstanceCreateInfo{
		sType                   = .INSTANCE_CREATE_INFO,
		// Reports problems with creating the instance itself, before the messenger below exists.
		pNext                   = &messenger_info if validation else nil,
		pApplicationInfo        = &vk.ApplicationInfo{
			sType            = .APPLICATION_INFO,
			pApplicationName = strings.clone_to_cstring(desc.app_name, context.temp_allocator),
			pEngineName      = "forge",
			apiVersion       = vk.API_VERSION_1_3,
		},
		enabledLayerCount       = 1 if validation else 0,
		ppEnabledLayerNames     = raw_data(layers),
		enabledExtensionCount   = u32(len(extensions)),
		ppEnabledExtensionNames = raw_data(extensions),
	}, nil, &d.instance)) or_return
	vk.load_proc_addresses_instance(d.instance)

	if validation {
		_check(vk.CreateDebugUtilsMessengerEXT(d.instance, &messenger_info, nil, &d.messenger)) or_return
	}
	return nil
}

@(private="file")
_choose_physical :: proc(device: ^Device, desc: Device_Desc) -> Error {
	d := &device.backend

	wanted := strings.to_lower(os.get_env("FORGE_GPU_CARD", context.temp_allocator), context.temp_allocator)
	usable := make([dynamic]string, context.temp_allocator)

	best_score := 0
	best_properties: vk.PhysicalDeviceProperties
	for physical in _list(vk.EnumeratePhysicalDevices, vk.PhysicalDevice, d.instance) or_return {
		properties: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(physical, &properties)

		name := cstring(&properties.deviceName[0])
		queues, supported, suitable := _check_physical(physical, properties)
		if !suitable {
			log.infof("Ignoring graphics card without the Vulkan 1.3 features that Forge needs: %s", name)
			continue
		}
		if missing := desc.required - supported; missing != {} {
			log.infof("Ignoring graphics card without %v, which the game needs: %s", missing, name)
			continue
		}

		append(&usable, strings.clone_from_cstring(name, context.temp_allocator))

		if !strings.contains(strings.to_lower(string(name), context.temp_allocator), wanted) { continue }

		// The type of card matters most, and then how many of the optional features it has. With the same score, the first one wins.
		score := 1 // such as a driver that draws with the processor
		#partial switch properties.deviceType {
		case .DISCRETE_GPU:   score = 3 if desc.power == .Fast      else 2
		case .INTEGRATED_GPU: score = 3 if desc.power == .Low_Power else 2
		}
		score = score * (len(Feature) + 1) + card(desc.optional & supported)
		if score > best_score {
			best_score       = score
			best_properties  = properties
			d.physical       = physical
			d.queue_family   = queues.index
			d.timestamp_bits = queues.timestamp_bits
			device.features  = (desc.required | desc.optional) & supported
		}
	}
	if best_score == 0 {
		if wanted != "" && len(usable) > 0 {
			log.errorf("FORGE_GPU_CARD is %q, but the graphics cards that can run this are %q", wanted, usable[:])
		} else {
			log.error("No graphics card has all the features we need")
		}
		return .No_Suitable_Device
	}

	if d.timestamp_bits > 0 {
		d.timestamp_period = f64(best_properties.limits.timestampPeriod) * 1e-9
	}

	vk.GetPhysicalDeviceMemoryProperties(d.physical, &d.memory)
	device.name = strings.clone_from_cstring(cstring(&best_properties.deviceName[0]), device.allocator)
	return nil
}

// A queue family is a set of queues which accept the same kinds of work.
@(private="file")
_Queues :: struct {
	index:          u32,
	timestamp_bits: uint,
}

@(private="file")
_check_physical :: proc(physical: vk.PhysicalDevice, properties: vk.PhysicalDeviceProperties) -> (queues: _Queues, supported: Features, ok: bool) {
	if properties.apiVersion < vk.API_VERSION_1_3 {
		return
	}

	features: _Features
	_features_chain(&features)
	vk.GetPhysicalDeviceFeatures2(physical, &features.base)
	if !features.v12.bufferDeviceAddress || !features.v12.timelineSemaphore || !features.v12.scalarBlockLayout ||
	   !features.v12.runtimeDescriptorArray || !features.v12.shaderSampledImageArrayNonUniformIndexing ||
	   !features.v12.descriptorBindingPartiallyBound || !features.v12.descriptorBindingSampledImageUpdateAfterBind ||
	   !features.v12.descriptorBindingUpdateUnusedWhilePending ||
	   !features.v13.dynamicRendering || !features.v13.synchronization2 ||
	   !features.base.features.shaderInt64 {
		return
	}
	if features.base.features.textureCompressionBC { supported += {.Compressed_Textures} }
	if features.base.features.samplerAnisotropy    { supported += {.Sharp_Textures} }

	extensions, err := _list(vk.EnumerateDeviceExtensionProperties, vk.ExtensionProperties, physical, cstring(nil))
	if err != nil || !_has_extension(extensions, vk.KHR_SWAPCHAIN_EXTENSION_NAME) {
		return
	}

	// The first family that can draw can also compute and copy, on every desktop driver.
	count: u32
	vk.GetPhysicalDeviceQueueFamilyProperties(physical, &count, nil)
	families := make([]vk.QueueFamilyProperties, count, context.temp_allocator)
	vk.GetPhysicalDeviceQueueFamilyProperties(physical, &count, raw_data(families))
	for family, i in families {
		if .GRAPHICS in family.queueFlags && .COMPUTE in family.queueFlags {
			return {u32(i), uint(family.timestampValidBits)}, supported, true
		}
	}
	return
}

@(private="file")
_create_logical :: proc(device: ^Device) -> Error {
	d := &device.backend

	features: _Features
	_features_chain(&features)
	features.base.features.shaderInt64          = true // for doing arithmetic on GPU pointers
	features.base.features.textureCompressionBC = .Compressed_Textures in device.features
	features.base.features.samplerAnisotropy    = .Sharp_Textures in device.features

	features.v12.bufferDeviceAddress = true // GPU pointers
	features.v12.timelineSemaphore   = true // see _Swapchain.timeline
	features.v12.scalarBlockLayout   = true // structs have the same layout in shaders and in Odin

	// For the array of textures, see vulkan_bindless.odin.
	features.v12.runtimeDescriptorArray                       = true
	features.v12.shaderSampledImageArrayNonUniformIndexing    = true
	features.v12.descriptorBindingPartiallyBound              = true
	features.v12.descriptorBindingSampledImageUpdateAfterBind = true
	features.v12.descriptorBindingUpdateUnusedWhilePending    = true

	features.v13.dynamicRendering               = true
	features.v13.synchronization2               = true
	features.v13.shaderDemoteToHelperInvocation = true // `discard` in shaders. Every Vulkan 1.3 driver has it.

	priority: f32 = 1
	extensions := []cstring{vk.KHR_SWAPCHAIN_EXTENSION_NAME}
	_check(vk.CreateDevice(d.physical, &vk.DeviceCreateInfo{
		sType                   = .DEVICE_CREATE_INFO,
		pNext                   = &features.base,
		queueCreateInfoCount    = 1,
		pQueueCreateInfos       = &vk.DeviceQueueCreateInfo{
			sType            = .DEVICE_QUEUE_CREATE_INFO,
			queueFamilyIndex = d.queue_family,
			queueCount       = 1,
			pQueuePriorities = &priority,
		},
		enabledExtensionCount   = u32(len(extensions)),
		ppEnabledExtensionNames = raw_data(extensions),
	}, nil, &d.logical)) or_return

	// Skips the loader's dispatch between devices, so every call goes directly to the driver.
	vk.load_proc_addresses_device(d.logical)
	vk.GetDeviceQueue(d.logical, d.queue_family, 0, &d.queue)
	return nil
}

@(private="file")
_Features :: struct {
	base: vk.PhysicalDeviceFeatures2,
	v12:  vk.PhysicalDeviceVulkan12Features,
	v13:  vk.PhysicalDeviceVulkan13Features,
}

// Vulkan structs are extended by linking others to them through `pNext`.
@(private="file")
_features_chain :: proc(features: ^_Features) {
	features.base.sType = .PHYSICAL_DEVICE_FEATURES_2
	features.base.pNext = &features.v12
	features.v12.sType  = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
	features.v12.pNext  = &features.v13
	features.v13.sType  = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
}

@(private="file")
_has_extension :: proc(extensions: []vk.ExtensionProperties, name: cstring) -> bool {
	for &extension in extensions {
		if cstring(&extension.extensionName[0]) == name { return true }
	}
	return false
}

@(private="file")
_has_validation_layer :: proc() -> bool {
	layers, _ := _list(vk.EnumerateInstanceLayerProperties, vk.LayerProperties)
	for &layer in layers {
		if cstring(&layer.layerName[0]) == VALIDATION_LAYER { return true }
	}
	return false
}

@(private="file")
_on_validation_message :: proc "system" (
	severity: vk.DebugUtilsMessageSeverityFlagsEXT,
	types:    vk.DebugUtilsMessageTypeFlagsEXT,
	data:     ^vk.DebugUtilsMessengerCallbackDataEXT,
	user:     rawptr,
) -> b32 {
	context = (^Device)(user).backend.ctx
	level: log.Level = .Error if .ERROR in severity else .Warning
	log.logf(level, "Vulkan: %s", data.pMessage)
	return false // don't abort the call
}

// Turns a Vulkan result into our error, and logs it with the line of the call that failed.
@(private)
_check :: proc(result: vk.Result, loc := #caller_location) -> Error {
	// Positive values are not errors, but extra information such as SUBOPTIMAL_KHR.
	if i32(result) >= 0 {
		return nil
	}
	log.error("Vulkan call failed:", result, location = loc)
	#partial switch result {
	case .ERROR_OUT_OF_HOST_MEMORY, .ERROR_OUT_OF_DEVICE_MEMORY: return .Out_Of_Memory
	case .ERROR_DEVICE_LOST:                                     return .Device_Lost
	case .ERROR_INVALID_SHADER_NV:                               return .Invalid_Shader
	case .ERROR_INCOMPATIBLE_DRIVER:                             return .Backend_Unavailable
	}
	return .Unknown
}

// Vulkan gives a list in two calls of the same procedure: first how long it is, and then what is in it. These do both, for
// procedures with 0, 1 or 2 parameters before that. `T` is what the list has. The list is in the temporary allocator.
@(private)
_list :: proc{_list_0, _list_1, _list_2}

@(private="file")
_list_0 :: proc(call: $P, $T: typeid, loc := #caller_location) -> (items: []T, err: Error) {
	count: u32
	_check(call(&count, nil), loc) or_return
	items = make([]T, count, context.temp_allocator)
	_check(call(&count, raw_data(items)), loc) or_return
	return items[:count], nil
}

@(private="file")
_list_1 :: proc(call: $P, $T: typeid, a: $A, loc := #caller_location) -> (items: []T, err: Error) {
	count: u32
	_check(call(a, &count, nil), loc) or_return
	items = make([]T, count, context.temp_allocator)
	_check(call(a, &count, raw_data(items)), loc) or_return
	return items[:count], nil
}

@(private="file")
_list_2 :: proc(call: $P, $T: typeid, a: $A, b: $B, loc := #caller_location) -> (items: []T, err: Error) {
	count: u32
	_check(call(a, b, &count, nil), loc) or_return
	items = make([]T, count, context.temp_allocator)
	_check(call(a, b, &count, raw_data(items)), loc) or_return
	return items[:count], nil
}

@(private)
_FORMATS := [Format]vk.Format{
	.Unknown      = .UNDEFINED,
	.BGRA8_Unorm  = .B8G8R8A8_UNORM,
	.BGRA8_Srgb   = .B8G8R8A8_SRGB,
	.RGBA8_Unorm  = .R8G8B8A8_UNORM,
	.RGBA8_Srgb   = .R8G8B8A8_SRGB,
	.R8_Unorm     = .R8_UNORM,
	.BC1_Srgb     = .BC1_RGB_SRGB_BLOCK,
	.BC1_Unorm    = .BC1_RGB_UNORM_BLOCK,
	.BC3_Srgb     = .BC3_SRGB_BLOCK,
	.BC5_Unorm    = .BC5_UNORM_BLOCK,
	.RGBA16_Float = .R16G16B16A16_SFLOAT,
	.RGBA32_Float = .R32G32B32A32_SFLOAT,
	.R32_Float    = .R32_SFLOAT,
	.RG32_Float   = .R32G32_SFLOAT,
	.D32_Float    = .D32_SFLOAT,
}

@(private)
_format_from_vk :: proc(format: vk.Format) -> Format {
	index, _ := slice.linear_search(slice.enumerated_array(&_FORMATS), format)
	return Format(max(index, 0))
}

}
