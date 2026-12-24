#!/bin/sh
# Usage: ./build.sh          (compiles the shaders that Forge's own packages use)
#        ./build.sh test
set -eu
cd "$(dirname "$0")"

if [ "${1:-}" = test ]; then
	mkdir -p build
	exec odin test input -collection:forge=. -out:build/input_test -vet -strict-style
fi

if [ $# -gt 0 ]; then
	echo "unknown argument: $1" >&2
	exit 1
fi

# Each next to its source, where the packages load them from.
for shader in debug_ui/debug_ui debug_draw/debug_draw; do
	# Scalar layout packs structs the same way as Odin does for GPU data.
	# Without entrypoint-name, Slang would rename the entry points to "main".
	# The -I is for `import`. Warning 41012 is about using any texture at all in a fragment shader.
	slangc "$shader.slang" -o "$shader.spv" -I gpu \
		-target spirv -profile spirv_1_6 \
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major \
		-warnings-as-errors all -warnings-disable 41012
done
