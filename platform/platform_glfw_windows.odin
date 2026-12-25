package platform

import win32 "core:sys/windows"
import "vendor:glfw"

when FORGE_PLATFORM == "glfw" {

@(private)
_native_window :: proc(window: ^Window) -> Native_Window {
	return Win32_Window{rawptr(win32.GetModuleHandleW(nil)), rawptr(glfw.GetWin32Window(window.backend.handle))}
}

// For the whole program, until it ends.
@(private)
_window_keep_screen_on :: proc(window: ^Window, on: bool) {
	win32.SetThreadExecutionState({.Continuous, .System_Required, .Display_Required} if on else {.Continuous})
}

@(private)
_shutdown_os :: proc() {}

}
