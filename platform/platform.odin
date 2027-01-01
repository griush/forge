/*
Abstracts the OS: windows, keyboard, mouse, and devices such as joysticks and gamepads.

This file is the whole public API, plus all logic that does not depend on a backend.
A backend is one or more files implementing these private procs and types:

	_Window                                      backend part of a Window
	_init, _shutdown                             process-wide setup
	_window_create, _window_destroy, _window_set_title
	_poll_events                                 calls _push_event for everything that happened
	_poll_devices                                calls _device_connect, and fills in the state
	_mouse_set_captured, _cursor_set
	_window_keep_screen_on
	_clipboard, _clipboard_set
	_native_window                               raw OS handles, for whoever draws in the window

Which backend is compiled is chosen with `-define:FORGE_PLATFORM=<name>`.

All procs must be called from the main thread, as most OSes require it.
*/
package platform

import "base:runtime"

FORGE_PLATFORM :: #config(FORGE_PLATFORM, "glfw")

Error :: enum {
	None,
	Init_Failed,
	Window_Creation_Failed,
	Out_Of_Memory,
}

Window :: struct {
	// Size of the drawable area in pixels. Zero while the window is minimized.
	size:             [2]int,
	// Pixels per logical unit, more than 1 on high density screens.
	pixel_scale:      [2]f64,
	should_close:     bool,
	focused:          bool,

	// Input state, updated by `poll_events`. Prefer the `key_*` and `mouse_*` procs.
	keys:             Input_State(Key),
	mouse_buttons:    Input_State(Mouse_Button),
	mouse_position:   [2]f64, // logical units (not pixels) from the top left corner
	mouse_delta:      [2]f64, // movement during the last poll, x goes right and y goes *down*
	mouse_captured:   bool,
	cursor:           Cursor,
	screen_kept_on:   bool,
	scroll_delta:     [2]f64, // scrolling during the last poll

	events:           [dynamic]Event,
	has_mouse_moved:  bool,   // the first position we get has no previous one to compare with
	ctx:              runtime.Context, // for backend callbacks, which are called from C
	allocator:        runtime.Allocator,
	backend:          _Window,
}

/*
`pressed` and `released` are accumulated from events rather than by comparing `down` between frames,
so a tap that starts and ends within a single frame is not lost.
*/
Input_State :: struct($T: typeid) {
	down, pressed, released: bit_set[T; u128],
}

Event :: union {
	Event_Close,
	Event_Resize,
	Event_Focus,
	Event_Key,
	Event_Mouse_Button,
	Event_Mouse_Move,
	Event_Scroll,
	Event_Text,
}

Event_Close        :: struct {}
Event_Resize       :: struct { size: [2]int }
Event_Focus        :: struct { focused: bool }
Event_Key          :: struct { key: Key, action: Action }
Event_Mouse_Button :: struct { button: Mouse_Button, action: Action }
Event_Mouse_Move   :: struct { position: [2]f64 }
Event_Scroll       :: struct { delta: [2]f64 }
// A typed character, after applying the keyboard layout, Shift and so on. For text, instead of keys.
Event_Text         :: struct { character: rune }

Action :: enum {
	Press,
	Release,
	Repeat, // sent by the OS while a key is held, useful for text editing
}

Mouse_Button :: enum { Left, Right, Middle, Extra_1, Extra_2, Extra_3, Extra_4, Extra_5 }

// Shapes that every OS has, in the style of its desktop.
Cursor :: enum {
	Arrow,
	Hand, // over things that can be clicked
	Up, // arrows, over things that a click moves in this direction
	Down,
	Left,
	Right,
}

// Physical keys, named after the US layout. `.Q` is the key right of Tab, whatever is printed on it.
Key :: enum {
	Unknown,

	A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
	Num_0, Num_1, Num_2, Num_3, Num_4, Num_5, Num_6, Num_7, Num_8, Num_9,
	F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12,

	Space, Apostrophe, Comma, Minus, Period, Slash, Semicolon, Equal,
	Left_Bracket, Backslash, Right_Bracket, Grave, World_1, World_2,

	Escape, Enter, Tab, Backspace, Insert, Delete,
	Right, Left, Down, Up, Page_Up, Page_Down, Home, End,
	Caps_Lock, Scroll_Lock, Num_Lock, Print_Screen, Pause, Menu,

	Keypad_0, Keypad_1, Keypad_2, Keypad_3, Keypad_4,
	Keypad_5, Keypad_6, Keypad_7, Keypad_8, Keypad_9,
	Keypad_Decimal, Keypad_Divide, Keypad_Multiply, Keypad_Subtract,
	Keypad_Add, Keypad_Enter, Keypad_Equal,

	Left_Shift, Left_Control, Left_Alt, Left_Super,
	Right_Shift, Right_Control, Right_Alt, Right_Super,
}

/*
A joystick, gamepad, throttle, pedals... exactly as the OS reports it: numbered axes, buttons and hats, without saying
what they are. That depends on the device, and package input knows how to deal with it.

Axes are from -1 to 1. Some devices only send their position when it changes, so until something moves, axes may be
wrong.
*/
Device :: struct {
	connected:    bool,
	connection:   int, // another number each time something is plugged in
	name:         string,
	maker:        u16, // USB numbers, which are the same for every device of this type
	product:      u16,
	axes:         [MAX_AXES]f32,
	axis_count:   int,
	buttons:      bit_set[0..<MAX_BUTTONS; u128], // that are down
	button_count: int,
	hats:         [MAX_HATS][2]i8, // x is 1 for right, y is 1 for up
	hat_count:    int,
	name_buffer:  [128]u8,
}

MAX_DEVICES :: 16
MAX_AXES    :: 16
MAX_BUTTONS :: 128
MAX_HATS    :: 4

/*
Raw OS handles of a window. This is how a renderer finds where to draw,
without platform knowing which renderer (or graphics API) is used.
*/
Native_Window :: union {
	Wayland_Window,
	Xlib_Window,
	Win32_Window,
}

Wayland_Window :: struct {
	display: rawptr, // struct wl_display *
	surface: rawptr, // struct wl_surface *
}

Xlib_Window :: struct {
	display: rawptr, // Display *
	window:  uint,
}

Win32_Window :: struct {
	instance: rawptr, // HINSTANCE, the program
	window:   rawptr, // HWND
}

@(require_results)
init :: proc() -> Error {
	return _init()
}

shutdown :: proc() {
	_shutdown()
}

// `size` is a request in logical units; tiling window managers ignore it. Read `Window.size` for the actual size.
@(require_results)
window_create :: proc(title: string, size: [2]int, allocator := context.allocator) -> (window: ^Window, err: Error) {
	assert(size.x > 0 && size.y > 0, "window size must be positive")

	// Allocated because the backend keeps a pointer to it, so it must not move.
	w, alloc_err := new(Window, allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	w.allocator = allocator
	w.ctx       = context
	w.events    = make([dynamic]Event, 0, 64, allocator)

	if err = _window_create(w, title, size); err != nil {
		delete(w.events)
		free(w, allocator)
		return nil, err
	}
	return w, nil
}

window_destroy :: proc(window: ^Window) {
	if window == nil { return }
	window_keep_screen_on(window, false)
	_window_destroy(window)
	delete(window.events)
	free(window, window.allocator)
}

window_set_title :: proc(window: ^Window, title: string) {
	_window_set_title(window, title)
}

@(require_results)
native_window :: proc(window: ^Window) -> Native_Window {
	return _native_window(window)
}

// Call once per frame. Updates the input state and returns what happened, valid until the next call.
poll_events :: proc(window: ^Window) -> []Event {
	clear(&window.events)
	window.keys.pressed           = {}
	window.keys.released          = {}
	window.mouse_buttons.pressed  = {}
	window.mouse_buttons.released = {}
	window.mouse_delta            = {}
	window.scroll_delta           = {}

	_poll_events(window)
	return window.events[:]
}

// Call once per frame, after `poll_events`. A device keeps its place in the result until it's unplugged.
@(require_results)
poll_devices :: proc() -> []Device {
	_poll_devices(_devices[:])
	return _devices[:]
}

// Is it held right now?
@(require_results)
key_down :: proc(window: ^Window, key: Key) -> bool { return key in window.keys.down }

// Did it go down since the last poll?
@(require_results)
key_pressed :: proc(window: ^Window, key: Key) -> bool { return key in window.keys.pressed }

// Did it go up since the last poll?
@(require_results)
key_released :: proc(window: ^Window, key: Key) -> bool { return key in window.keys.released }

@(require_results)
mouse_down :: proc(window: ^Window, button: Mouse_Button) -> bool { return button in window.mouse_buttons.down }

@(require_results)
mouse_pressed :: proc(window: ^Window, button: Mouse_Button) -> bool { return button in window.mouse_buttons.pressed }

@(require_results)
mouse_released :: proc(window: ^Window, button: Mouse_Button) -> bool { return button in window.mouse_buttons.released }

/*
Hides the cursor and lets it move endlessly, for looking around with `mouse_delta`.
`mouse_position` is meaningless meanwhile. The cursor reappears where it was.
*/
mouse_set_captured :: proc(window: ^Window, captured: bool) {
	if window.mouse_captured == captured { return }
	_mouse_set_captured(window, captured)
	window.mouse_captured  = captured
	window.has_mouse_moved = false // the position may jump, which is not a movement
}

// The cursor of this window. You can call it in every frame. While the mouse is captured there is none, and this is for when it reappears.
cursor_set :: proc(window: ^Window, cursor: Cursor) {
	if window.cursor == cursor { return }
	_cursor_set(window, cursor)
	window.cursor = cursor
}

/*
While `on`, the computer doesn't lock, turn off the screen or go to sleep because nobody uses it. The OS only notices the keyboard and the
mouse, so games need this for people who play with a joystick, or just watch. Turn it off in pauses, as people may walk away then.

You can call it in every frame. On Linux it needs Wayland, and a desktop with the protocol "idle-inhibit". There it only counts while the
window is visible.
*/
window_keep_screen_on :: proc(window: ^Window, on: bool) {
	if window.screen_kept_on == on { return }
	window.screen_kept_on = on
	_window_keep_screen_on(window, on)
}

// The text in the clipboard, or "" if there is none. Copy it if you need it for long: it's only valid
// until the clipboard is used again.
@(require_results)
clipboard :: proc(window: ^Window) -> string {
	return _clipboard(window)
}

clipboard_set :: proc(window: ^Window, text: string) {
	_clipboard_set(window, text)
}

@(private)
_devices: [MAX_DEVICES]Device

@(private)
_device_connect :: proc(device: ^Device, name: string, maker, product: u16) {
	@(static) connections: int
	connections += 1
	device^ = {connected = true, connection = connections, maker = maker, product = product}
	size := copy(device.name_buffer[:], name)
	device.name = string(device.name_buffer[:size])
}

// The single entry point for backends to report events: keeps state and events consistent.
@(private)
_push_event :: proc(window: ^Window, event: Event) {
	switch e in event {
	case Event_Close:
		window.should_close = true
	case Event_Resize:
		window.size = e.size
	case Event_Focus:
		window.focused = e.focused
	case Event_Key:
		_apply_action(&window.keys, e.key, e.action)
	case Event_Mouse_Button:
		_apply_action(&window.mouse_buttons, e.button, e.action)
	case Event_Mouse_Move:
		if window.has_mouse_moved {
			window.mouse_delta += e.position - window.mouse_position
		}
		window.mouse_position  = e.position
		window.has_mouse_moved = true
	case Event_Scroll:
		window.scroll_delta += e.delta
	case Event_Text:
	}
	append(&window.events, event)
}

@(private)
_apply_action :: proc(state: ^Input_State($T), input: T, action: Action) {
	switch action {
	case .Press:
		state.down    += {input}
		state.pressed += {input}
	case .Release:
		state.down     -= {input}
		state.released += {input}
	case .Repeat:
	}
}
