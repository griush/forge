#+build linux, windows
package platform

import "base:runtime"
import "core:c"
import "core:log"
import "core:math/linalg"
import "core:strconv"
import "core:strings"
import "vendor:glfw"

when FORGE_PLATFORM == "glfw" {

@(private)
_Window :: struct {
	handle:        glfw.WindowHandle,
	screen_keeper: rawptr, // only for Wayland
	cursors:       [Cursor]glfw.CursorHandle, // created when they are needed. GLFW destroys them at the end.
}

@(private)
_init :: proc() -> Error {
	glfw.InitHint(glfw.JOYSTICK_HAT_BUTTONS, 0) // or hats would also be reported as 4 buttons each
	if !glfw.Init() {
		_log_glfw_error("GLFW failed to initialize")
		return .Init_Failed
	}
	return nil
}

@(private)
_shutdown :: proc() {
	_shutdown_os()
	glfw.Terminate()
}

@(private)
_window_create :: proc(window: ^Window, title: string, size: [2]int) -> Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ctitle := strings.clone_to_cstring(title, context.temp_allocator)

	// By default GLFW creates an OpenGL context. We only want the window.
	glfw.WindowHint(glfw.CLIENT_API, glfw.NO_API)
	// On Windows sizes are in pixels, so on high density screens the window would be small.
	when ODIN_OS == .Windows { glfw.WindowHint(glfw.SCALE_TO_MONITOR, true) }

	handle := glfw.CreateWindow(c.int(size.x), c.int(size.y), ctitle, nil, nil)
	if handle == nil {
		_log_glfw_error("GLFW failed to create a window")
		return .Window_Creation_Failed
	}
	window.backend.handle = handle

	width, height := glfw.GetFramebufferSize(handle)
	window.size = {int(width), int(height)}
	window.pixel_scale = _pixel_scale(handle)

	glfw.SetWindowUserPointer(handle, window)
	glfw.SetWindowCloseCallback(handle, _on_close)
	glfw.SetFramebufferSizeCallback(handle, _on_resize)
	glfw.SetWindowFocusCallback(handle, _on_focus)
	glfw.SetKeyCallback(handle, _on_key)
	glfw.SetMouseButtonCallback(handle, _on_mouse_button)
	glfw.SetCursorPosCallback(handle, _on_mouse_move)
	glfw.SetScrollCallback(handle, _on_scroll)
	glfw.SetCharCallback(handle, _on_text)
	return nil
}

@(private)
_window_destroy :: proc(window: ^Window) {
	glfw.DestroyWindow(window.backend.handle)
}

@(private)
_window_set_title :: proc(window: ^Window, title: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	glfw.SetWindowTitle(window.backend.handle, strings.clone_to_cstring(title, context.temp_allocator))
}

@(private)
_poll_events :: proc(window: ^Window) {
	// The callbacks below run inside this call.
	window.ctx = context
	glfw.PollEvents()
}

@(private)
_poll_devices :: proc(devices: []Device) {
	for &device, i in devices {
		id := c.int(i)
		axes := glfw.GetJoystickAxes(id)
		if !glfw.JoystickPresent(id) { // checked after reading, as that is when GLFW notices that it's gone
			device = {}
			continue
		}

		if !device.connected {
			maker, product := _device_numbers(string(glfw.GetJoystickGUID(id)))
			_device_connect(&device, string(glfw.GetJoystickName(id)), maker, product)
		}

		device.axis_count = copy(device.axes[:], axes)

		buttons := glfw.GetJoystickButtons(id)
		device.button_count = min(len(buttons), MAX_BUTTONS)
		device.buttons      = {}
		for button in 0..<device.button_count {
			if buttons[button] == glfw.PRESS { device.buttons += {button} }
		}

		hats := glfw.GetJoystickHats(id)
		device.hat_count = min(len(hats), MAX_HATS)
		for hat in 0..<device.hat_count {
			h := hats[hat]
			device.hats[hat] = {
				i8(h & glfw.HAT_RIGHT != 0) - i8(h & glfw.HAT_LEFT != 0),
				i8(h & glfw.HAT_UP    != 0) - i8(h & glfw.HAT_DOWN != 0),
			}
		}
	}
}

// GLFW describes the type of a device in hexadecimal: 2 bytes each for the bus, 0, the maker, 0, the product...
@(private="file")
_device_numbers :: proc(guid: string) -> (maker, product: u16) {
	number :: proc(guid: string, at: int) -> u16 {
		if len(guid) < at + 4 { return 0 }
		low  := strconv.parse_uint(guid[at:][:2],     16) or_else 0
		high := strconv.parse_uint(guid[at + 2:][:2], 16) or_else 0
		return u16(high << 8 | low)
	}
	// Windows has a separate way ("XInput") for gamepads like those of the Xbox, which doesn't say what they are. They all have
	// the same buttons, so call them an Xbox 360 controller. This is "xinput" in hexadecimal.
	if strings.has_prefix(guid, "78696e707574") { return 0x045e, 0x028e }
	return number(guid, 8), number(guid, 16)
}

@(private)
_mouse_set_captured :: proc(window: ^Window, captured: bool) {
	handle := window.backend.handle
	glfw.SetInputMode(handle, glfw.CURSOR, glfw.CURSOR_DISABLED if captured else glfw.CURSOR_NORMAL)
	// Raw motion comes without the desktop's pointer acceleration.
	if glfw.RawMouseMotionSupported() {
		glfw.SetInputMode(handle, glfw.RAW_MOUSE_MOTION, i32(captured))
	}
}

@(private)
_cursor_set :: proc(window: ^Window, cursor: Cursor) {
	handle := &window.backend.cursors[cursor]
	switch cursor {
	case .Arrow: // nil, the default
	case .Hand: if handle^ == nil { handle^ = glfw.CreateStandardCursor(glfw.POINTING_HAND_CURSOR) }
	case .Up, .Down, .Left, .Right: if handle^ == nil { handle^ = _arrow_cursor(cursor) } // GLFW has none for a single direction
	}
	glfw.SetCursor(window.backend.handle, handle^) // also the default if the desktop lacks this one
}

// Black with a white border, like most hands.
@(private="file")
_arrow_cursor :: proc(direction: Cursor) -> glfw.CursorHandle {
	SIZE   :: 32
	BORDER :: 2.0
	corners := [?][2]f64{{0, 11}, {9, 1}, {3.5, 1}, {3.5, -10}, {-3.5, -10}, {-3.5, 1}, {-9, 1}} // upwards, from the center
	pixels: [SIZE * SIZE][4]u8
	for &pixel, i in pixels {
		x, y := f64(i % SIZE) + 0.5 - SIZE / 2, SIZE / 2 - f64(i / SIZE) - 0.5
		at: [2]f64
		#partial switch direction {
		case .Up:    at = {x, y}
		case .Down:  at = {x, -y}
		case .Left:  at = {y, -x}
		case .Right: at = {y, x}
		}
		// Distance to the outline, negative inside.
		distance := max(f64)
		inside   := false
		for a, n in corners {
			b     := corners[(n + 1) % len(corners)]
			along := clamp(linalg.dot(at - a, b - a) / linalg.dot(b - a, b - a), 0, 1)
			distance = min(distance, linalg.length(at - a - (b - a) * along))
			if (a.y > at.y) != (b.y > at.y) && at.x < a.x + (b.x - a.x) * (at.y - a.y) / (b.y - a.y) { inside = !inside }
		}
		if inside { distance = -distance }
		white  := u8(255 * clamp(distance + 0.5, 0, 1))
		pixel   = {white, white, white, u8(255 * clamp(BORDER + 0.5 - distance, 0, 1))}
	}
	image := glfw.Image{SIZE, SIZE, &pixels[0][0]}
	return glfw.CreateCursor(&image, SIZE / 2, SIZE / 2)
}

@(private)
_clipboard :: proc(window: ^Window) -> string {
	return glfw.GetClipboardString(window.backend.handle)
}

@(private)
_clipboard_set :: proc(window: ^Window, text: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	glfw.SetClipboardString(window.backend.handle, strings.clone_to_cstring(text, context.temp_allocator))
}

@(private="file")
_pixel_scale :: proc(handle: glfw.WindowHandle) -> [2]f64 {
	units_x, units_y := glfw.GetWindowSize(handle)
	if units_x <= 0 || units_y <= 0 { return 1 } // minimized
	when ODIN_OS == .Windows {
		// There, GLFW's units are always pixels. How large things should be is another number.
		scale_x, scale_y := glfw.GetWindowContentScale(handle)
		return {f64(scale_x), f64(scale_y)}
	}
	pixels_x, pixels_y := glfw.GetFramebufferSize(handle)
	return {f64(pixels_x) / f64(units_x), f64(pixels_y) / f64(units_y)}
}

@(private="file")
_log_glfw_error :: proc(message: string) {
	description, code := glfw.GetError()
	log.errorf("%s: %s (0x%x)", message, description, code)
}

@(private="file")
_window_from_handle :: proc "contextless" (handle: glfw.WindowHandle) -> ^Window {
	return (^Window)(glfw.GetWindowUserPointer(handle))
}

@(private="file")
_on_close :: proc "c" (handle: glfw.WindowHandle) {
	window := _window_from_handle(handle)
	context = window.ctx
	_push_event(window, Event_Close{})
}

@(private="file")
_on_resize :: proc "c" (handle: glfw.WindowHandle, width, height: c.int) {
	window := _window_from_handle(handle)
	context = window.ctx
	window.pixel_scale = _pixel_scale(handle)
	_push_event(window, Event_Resize{{int(width), int(height)}})
}

@(private="file")
_on_focus :: proc "c" (handle: glfw.WindowHandle, focused: c.int) {
	window := _window_from_handle(handle)
	context = window.ctx
	_push_event(window, Event_Focus{focused != 0})
}

@(private="file")
_on_key :: proc "c" (handle: glfw.WindowHandle, key, scancode, action, mods: c.int) {
	window := _window_from_handle(handle)
	context = window.ctx
	_push_event(window, Event_Key{_key_from_glfw(key), _action_from_glfw(action)})
}

@(private="file")
_on_mouse_button :: proc "c" (handle: glfw.WindowHandle, button, action, mods: c.int) {
	if button < 0 || int(button) >= len(Mouse_Button) { return }
	window := _window_from_handle(handle)
	context = window.ctx
	// Our enum has the same order as GLFW's.
	_push_event(window, Event_Mouse_Button{Mouse_Button(button), _action_from_glfw(action)})
}

@(private="file")
_on_mouse_move :: proc "c" (handle: glfw.WindowHandle, x, y: f64) {
	window := _window_from_handle(handle)
	context = window.ctx
	position := [2]f64{x, y}
	// While captured it isn't a place on the screen, but how far the mouse went. That has nothing to do with the screen.
	when ODIN_OS == .Windows { if !window.mouse_captured { position /= window.pixel_scale } }
	_push_event(window, Event_Mouse_Move{position})
}

@(private="file")
_on_scroll :: proc "c" (handle: glfw.WindowHandle, x, y: f64) {
	window := _window_from_handle(handle)
	context = window.ctx
	_push_event(window, Event_Scroll{{x, y}})
}

@(private="file")
_on_text :: proc "c" (handle: glfw.WindowHandle, character: rune) {
	window := _window_from_handle(handle)
	context = window.ctx
	_push_event(window, Event_Text{character})
}

@(private="file")
_action_from_glfw :: proc(action: c.int) -> Action {
	switch action {
	case glfw.PRESS:  return .Press
	case glfw.REPEAT: return .Repeat
	}
	return .Release
}

@(private="file")
_key_from_glfw :: proc(key: c.int) -> Key {
	switch key {
	// These ranges are contiguous in both enums.
	case glfw.KEY_A    ..= glfw.KEY_Z:    return Key(int(Key.A)        + int(key - glfw.KEY_A))
	case glfw.KEY_0    ..= glfw.KEY_9:    return Key(int(Key.Num_0)    + int(key - glfw.KEY_0))
	case glfw.KEY_F1   ..= glfw.KEY_F12:  return Key(int(Key.F1)       + int(key - glfw.KEY_F1))
	case glfw.KEY_KP_0 ..= glfw.KEY_KP_9: return Key(int(Key.Keypad_0) + int(key - glfw.KEY_KP_0))

	case glfw.KEY_SPACE:         return .Space
	case glfw.KEY_APOSTROPHE:    return .Apostrophe
	case glfw.KEY_COMMA:         return .Comma
	case glfw.KEY_MINUS:         return .Minus
	case glfw.KEY_PERIOD:        return .Period
	case glfw.KEY_SLASH:         return .Slash
	case glfw.KEY_SEMICOLON:     return .Semicolon
	case glfw.KEY_EQUAL:         return .Equal
	case glfw.KEY_LEFT_BRACKET:  return .Left_Bracket
	case glfw.KEY_BACKSLASH:     return .Backslash
	case glfw.KEY_RIGHT_BRACKET: return .Right_Bracket
	case glfw.KEY_GRAVE_ACCENT:  return .Grave
	case glfw.KEY_WORLD_1:       return .World_1
	case glfw.KEY_WORLD_2:       return .World_2

	case glfw.KEY_ESCAPE:        return .Escape
	case glfw.KEY_ENTER:         return .Enter
	case glfw.KEY_TAB:           return .Tab
	case glfw.KEY_BACKSPACE:     return .Backspace
	case glfw.KEY_INSERT:        return .Insert
	case glfw.KEY_DELETE:        return .Delete
	case glfw.KEY_RIGHT:         return .Right
	case glfw.KEY_LEFT:          return .Left
	case glfw.KEY_DOWN:          return .Down
	case glfw.KEY_UP:            return .Up
	case glfw.KEY_PAGE_UP:       return .Page_Up
	case glfw.KEY_PAGE_DOWN:     return .Page_Down
	case glfw.KEY_HOME:          return .Home
	case glfw.KEY_END:           return .End
	case glfw.KEY_CAPS_LOCK:     return .Caps_Lock
	case glfw.KEY_SCROLL_LOCK:   return .Scroll_Lock
	case glfw.KEY_NUM_LOCK:      return .Num_Lock
	case glfw.KEY_PRINT_SCREEN:  return .Print_Screen
	case glfw.KEY_PAUSE:         return .Pause
	case glfw.KEY_MENU:          return .Menu

	case glfw.KEY_KP_DECIMAL:    return .Keypad_Decimal
	case glfw.KEY_KP_DIVIDE:     return .Keypad_Divide
	case glfw.KEY_KP_MULTIPLY:   return .Keypad_Multiply
	case glfw.KEY_KP_SUBTRACT:   return .Keypad_Subtract
	case glfw.KEY_KP_ADD:        return .Keypad_Add
	case glfw.KEY_KP_ENTER:      return .Keypad_Enter
	case glfw.KEY_KP_EQUAL:      return .Keypad_Equal

	case glfw.KEY_LEFT_SHIFT:    return .Left_Shift
	case glfw.KEY_LEFT_CONTROL:  return .Left_Control
	case glfw.KEY_LEFT_ALT:      return .Left_Alt
	case glfw.KEY_LEFT_SUPER:    return .Left_Super
	case glfw.KEY_RIGHT_SHIFT:   return .Right_Shift
	case glfw.KEY_RIGHT_CONTROL: return .Right_Control
	case glfw.KEY_RIGHT_ALT:     return .Right_Alt
	case glfw.KEY_RIGHT_SUPER:   return .Right_Super
	}
	return .Unknown
}

}
