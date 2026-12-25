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

@(private)
_window_keep_screen_on :: proc(window: ^Window, on: bool) {
	wayland, is_wayland := _native_window(window).(Wayland_Window)
	if !is_wayland { return }
	if on {
		window.backend.screen_keeper = _wayland_screen_keep(wayland)
	} else {
		_wayland_screen_free(wayland, window.backend.screen_keeper)
		window.backend.screen_keeper = nil
	}
}

@(private)
_shutdown_os :: proc() { _wayland_screen_shutdown() }

}
