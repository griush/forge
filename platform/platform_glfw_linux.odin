package platform

import "vendor:glfw"

when FORGE_PLATFORM == "glfw" {

@(private)
_native_window :: proc(window: ^Window) -> Native_Window {
	switch glfw.GetPlatform() {
	case glfw.PLATFORM_WAYLAND:
		return Wayland_Window{glfw.GetWaylandDisplay(), glfw.GetWaylandWindow(window.backend.handle)}
	case glfw.PLATFORM_X11:
		return Xlib_Window{glfw.GetX11Display(), uint(glfw.GetX11Window(window.backend.handle))}
	}
	return nil
}

}
