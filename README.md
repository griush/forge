# Forge

A lean game engine, written in Odin. It only has what almost every game needs. For Linux and Windows.

- `platform`: windows, keyboard, mouse and joysticks, with GLFW
- `gpu`: a thin layer over Vulkan 1.3
- `input`: turns keys and joysticks into actions of the game, with a profile for each type of device
- `debug_ui`: panels to look at things and change them, with microui
- `debug_draw`: lines, arrows and shapes in the world

`platform` and `gpu` don't know about each other: the game passes the window from one to the other.

## Use

Add it to your game, for example as a git submodule, and compile its shaders. Do that again after every update.

```sh
git submodule add git@github.com:griush/forge.git
forge/build.sh                               # build.bat on Windows
odin build . -collection:forge=forge
```

Then `import "forge:gpu"`. Your own shaders can `import bindless;` with `-I forge/gpu`. Compile them with the same options as in `build.sh`.

Needs [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), GLFW (on Windows it comes with Odin) and a GPU with Vulkan 1.3. `./build.sh test` runs the tests.
