import bindless;

// Structs must match those with the same names in debug_ui.odin.
struct Quad {
	float2 position; // pixels
	float2 size;
	float2 atlas_position; // pixels in the atlas
	float2 atlas_size;
	uint   color; // one byte each for red, green, blue and alpha
	uint   texture; // NO_TEXTURE for the atlas
};

static const uint NO_TEXTURE = 0xffffffff;

struct Constants {
	Quad  *quads;
	float2 screen_size;
	float2 atlas_size;
	uint   atlas;
};

[[vk::push_constant]] ConstantBuffer<Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 uv       : UV;
	float4 color    : COLOR;
	nointerpolation uint texture : TEXTURE;
};

// Colors are chosen by how they look on a screen, but blending needs actual amounts of light.
float3 linear_from_srgb(float3 c) {
	return select(c <= 0.04045, c / 12.92, pow((c + 0.055) / 1.055, 2.4));
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	static const float2 corners[6] = {
		float2(0, 0), float2(1, 0), float2(1, 1),
		float2(0, 0), float2(1, 1), float2(0, 1),
	};
	Quad   quad   = constants.quads[index / 6];
	float2 corner = corners[index % 6];

	// From pixels, y down, to -1..1, y up.
	float2 position = (quad.position + corner * quad.size) / constants.screen_size * 2 - 1;

	float4 color = float4(quad.color & 0xff, (quad.color >> 8) & 0xff, (quad.color >> 16) & 0xff, quad.color >> 24) / 255;

	Varyings output;
	output.position = float4(position.x, -position.y, 0, 1);
	output.uv       = (quad.atlas_position + corner * quad.atlas_size) / constants.atlas_size;
	output.color    = float4(linear_from_srgb(color.rgb), color.a);
	output.texture  = quad.texture;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	if (input.texture != NO_TEXTURE) {
		float4 image = sample_texture(input.texture, Sampler.Linear_Clamp, input.uv);
		return float4(image.rgb, max(image.a, input.color.a));
	}
	// The atlas only says how much of each pixel is covered by the letter.
	float coverage = sample_texture(constants.atlas, Sampler.Nearest_Clamp, input.uv).r;
	return float4(input.color.rgb, input.color.a * coverage);
}
