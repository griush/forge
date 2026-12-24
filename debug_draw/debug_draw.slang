/*
GPUs can draw lines, but only 1 pixel wide on many of them. So each line is a rectangle that we build here, on
the screen instead of in the world, which makes it equally thick at any distance. Arrows get a triangle at the end.
*/

// Structs must match those with the same names in debug_draw.odin.
struct Gpu_Piece {
	float3 corners[3]; // relative to the camera
	float3 color;
	float  opacity;
	float  width; // pixels
	Kind   kind;
};

enum Kind : uint { Line, Arrow, Point, Triangle };

struct Constants {
	float4x4   camera;
	Gpu_Piece *pieces;
	float2     screen_size;
	float      opacity;
};

[[vk::push_constant]] ConstantBuffer<Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float4 color    : COLOR;
	// Pixels from the middle of the line or point. It's flat on the screen, so it must not be corrected for perspective.
	noperspective float2 from_middle : FROM_MIDDLE;
	nointerpolation float half_width : HALF_WIDTH; // or a large number, for what has no soft sides
};

static const float HEAD_LENGTH = 5; // times the width of the line
static const float HEAD_WIDTH  = 2; // to each side, times the width of the line

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Gpu_Piece piece  = constants.pieces[index / 9];
	uint      corner = index % 9;

	// A rectangle around a line or point. x goes along the line, and y across.
	static const float2 corners[6] = {
		float2(0, -1), float2(1, -1), float2(1, 1),
		float2(0, -1), float2(1, 1), float2(0, 1),
	};
	float4 a = mul(constants.camera, float4(piece.corners[0], 1));
	float4 b = mul(constants.camera, float4(piece.corners[1], 1));

	Varyings output;
	output.color       = float4(piece.color, piece.opacity * constants.opacity);
	output.from_middle = 0;
	output.half_width  = 0;
	output.position    = float4(0, 0, -1, 1); // outside of the screen: not drawn

	float2 to_pixels = constants.screen_size / 2;

	if (piece.kind == Kind.Triangle) {
		if (corner >= 3) return output;
		output.position   = mul(constants.camera, float4(piece.corners[corner], 1));
		output.half_width = 1e6;
		return output;
	}
	if (piece.kind == Kind.Point) {
		if (corner >= 6 || a.w < a.z) return output;
		output.half_width  = piece.width / 2;
		output.from_middle = float2(corners[corner].x * 2 - 1, corners[corner].y) * (output.half_width + 0.5);
		output.position    = a;
		output.position.xy += output.from_middle / to_pixels * a.w;
		return output;
	}

	// w is the distance in front of the camera, and z that of the near plane. What is behind the camera has no
	// place on the screen, so cut it off first.
	float near = a.z;
	if (a.w < near && b.w < near) return output;
	bool tip_is_cut = b.w < near;
	if (a.w < near)      a = lerp(a, b, (near - a.w) / (b.w - a.w));
	else if (tip_is_cut) b = lerp(b, a, (near - b.w) / (a.w - b.w));

	float2 along     = (b.xy / b.w - a.xy / a.w) * to_pixels;
	float  size      = length(along);
	// Pointing straight at us, any direction will do.
	float2 direction = size > 0.001 ? along / size : float2(1, 0);
	float2 side      = float2(-direction.y, direction.x);

	bool  has_head = piece.kind == Kind.Arrow && !tip_is_cut;
	float head     = has_head ? min(piece.width * HEAD_LENGTH, size * 0.6) : 0;

	// Where the head starts. Halfway on the screen is not halfway in the world, as far things look smaller.
	float  on_screen = size > 0.001 ? 1 - head / size : 1;
	float  in_world  = on_screen * a.w / (b.w + on_screen * (a.w - b.w));
	float4 neck      = lerp(a, b, in_world);

	float4 position;
	float  offset;
	if (corner < 6) {
		position             = corners[corner].x == 0 ? a : neck;
		output.half_width    = piece.width / 2;
		offset               = corners[corner].y * (output.half_width + 0.5); // half a pixel for the soft edge
		output.from_middle.y = offset;
	} else {
		if (!has_head) return output;
		// A short arrow gets a smaller head, but as wide as it's long at most.
		float half_width  = min(piece.width * HEAD_WIDTH, head);
		position          = corner == 8 ? b : neck;
		offset            = corner == 6 ? -half_width : corner == 7 ? half_width : 0;
		output.half_width = 1e6;
	}
	// The GPU will divide by w, so multiply by it to move by whole pixels.
	position.xy    += side * offset / to_pixels * position.w;
	output.position = position;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	// How much of the pixel is covered: without it, lines look like stairs.
	float coverage = saturate(input.half_width + 0.5 - length(input.from_middle));
	return float4(input.color.rgb, input.color.a * coverage);
}
