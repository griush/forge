package platform

import win32 "core:sys/windows"
import "vendor:glfw"

when FORGE_PLATFORM == "glfw" {

@(private)
_native_window :: proc(window: ^Window) -> Native_Window {
	return Win32_Window{rawptr(win32.GetModuleHandleW(nil)), rawptr(glfw.GetWin32Window(window.backend.handle))}
}

}
