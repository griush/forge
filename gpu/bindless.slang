/*
Every texture created with gpu.texture_create, for all shaders. To use it, `import bindless;` and pass
the number from gpu.texture_index to the shader:

	float4 color = sample_texture(constants.texture, Sampler.Linear_Repeat, uv);

`uv` goes from (0, 0) at the top left to (1, 1) at the bottom right.
*/
module bindless;

// Must match gpu.Sampler.
public enum Sampler : uint {
	Nearest_Clamp,
	Linear_Clamp,
	Linear_Repeat,
	Sharp_Repeat,
};

[[vk::binding(0, 0)]] Texture2D<float4> textures[];
[[vk::binding(1, 0)]] SamplerState      samplers[4];
[[vk::binding(2, 0)]] SamplerComparisonState shadow_sampler;
[[vk::binding(3, 0)]] Texture3D<float4> volumes[]; // those with a depth

// GPUs run many pixels at once and assume they all read the same texture. NonUniformResourceIndex
// says that they may not.
public float4 sample_texture(uint texture, Sampler sampler, float2 uv) {
	return textures[NonUniformResourceIndex(texture)].Sample(samplers[uint(sampler)], uv);
}

// For when the GPU can't work out which mipmap to use. 0 is the full size, 1 half of it, and 1.5 a mix of 1 and 2.
public float4 sample_texture_mipmap(uint texture, Sampler sampler, float2 uv, float mipmap) {
	return textures[NonUniformResourceIndex(texture)].SampleLevel(samplers[uint(sampler)], uv, mipmap);
}

// For inside of an `if`: there the GPU can't compare with the neighboring pixels. `dx` and `dy` are ddx(uv) and ddy(uv), from outside.
public float4 sample_texture_gradient(uint texture, Sampler sampler, float2 uv, float2 dx, float2 dy) {
	return textures[NonUniformResourceIndex(texture)].SampleGrad(samplers[uint(sampler)], uv, dx, dy);
}

// For textures with a `depth`: `place` goes from 0 to 1 in all three directions.
public float4 sample_volume(uint texture, Sampler sampler, float3 place, float mipmap) {
	return volumes[NonUniformResourceIndex(texture)].SampleLevel(samplers[uint(sampler)], place, mipmap);
}

/*
For depth textures: 1 if `depth` is at least as near as what is in the texture, and 0 if something covers it. As everywhere
in this package, 1 is near and 0 is far. The card compares the 4 closest pixels, and mixes the results: that is smoother
than mixing 4 depths, and then comparing.
*/
public float sample_shadow(uint texture, float2 uv, float depth) {
	return textures[NonUniformResourceIndex(texture)].SampleCmpLevelZero(shadow_sampler, uv, depth);
}

// In pixels.
public void texture_size(uint texture, out uint2 size) {
	textures[NonUniformResourceIndex(texture)].GetDimensions(size.x, size.y);
}
