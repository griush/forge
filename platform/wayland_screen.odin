#+build linux
package platform

import "core:dynlib"
import "core:log"

/*
Asks a Wayland desktop to not lock or turn off the screen, with its protocol "idle-inhibit". GLFW doesn't do that for normal windows.

Wayland is a list of messages between programs and the desktop. Its library sends them, but it only knows the most common ones by itself:
others must be described with the structs below. Usually a tool generates that from a file, but we only need two messages.

The library comes from `dynlib` instead of the linker, as GLFW does, so that the same game also runs where there is no Wayland.
*/
@(private="file")
Wayland :: struct {
	display_create_queue:     proc "c" (display: rawptr) -> rawptr,
	event_queue_destroy:      proc "c" (queue: rawptr),
	display_roundtrip_queue:  proc "c" (display, queue: rawptr) -> i32,
	display_flush:            proc "c" (display: rawptr) -> i32,
	proxy_create_wrapper:     proc "c" (proxy: rawptr) -> rawptr,
	proxy_wrapper_destroy:    proc "c" (wrapper: rawptr),
	proxy_set_queue:          proc "c" (proxy, queue: rawptr),
	proxy_add_listener:       proc "c" (proxy, listener, data: rawptr) -> i32,
	proxy_marshal_array_flags: proc "c" (proxy: rawptr, message: u32, interface: ^Interface, version, flags: u32, args: [^]Argument) -> rawptr,
	proxy_destroy:            proc "c" (proxy: rawptr),
	registry_interface:       ^Interface,
	surface_interface:        ^Interface,

	library: dynlib.Library,
}

// These four are the structs of wayland-util.h.
@(private="file")
Interface :: struct {
	name:         cstring,
	version:      i32,
	method_count: i32,
	methods:      [^]Message,
	event_count:  i32,
	events:       [^]Message,
}

@(private="file")
Message :: struct {
	name:      cstring,
	signature: cstring, // a letter for each argument: n is a new object, o an object, s a string and u a number
	types:     [^]^Interface,
}

@(private="file")
Argument :: struct #raw_union {
	number: u32,
	text:   cstring,
	object: rawptr,
}

@(private="file")
Registry_Listener :: struct {
	global:        proc "c" (data, registry: rawptr, name: u32, interface: cstring, version: u32),
	global_remove: proc "c" (data, registry: rawptr, name: u32),
}

@(private="file") DESTROY :: 1 // flag: this message ends the object

@(private="file")
_screen: struct {
	using wayland: Wayland,
	tried:         bool,
	queue:         rawptr, // our own, as GLFW reads the normal one
	registry:      rawptr,
	manager:       rawptr, // nil if the desktop doesn't have this protocol
	manager_name:  u32,
	listener:      Registry_Listener,

	inhibitor_interface, manager_interface: Interface,
	inhibitor_methods: [1]Message,
	manager_methods:   [2]Message,
	create_types:      [2]^Interface,
}

@(private="file")
_connect :: proc(display: rawptr) {
	s := &_screen
	if s.tried { return }
	s.tried = true
	if _, ok := dynlib.initialize_symbols(&s.wayland, "libwayland-client.so.0", "wl_", "library"); !ok {
		log.warnf("Cannot keep the screen on, as libwayland-client is missing or too old: %s", dynlib.last_error())
		return
	}

	s.inhibitor_methods   = {{"destroy", "", nil}}
	s.inhibitor_interface = {name = "zwp_idle_inhibitor_v1", version = 1, method_count = 1, methods = &s.inhibitor_methods[0]}
	s.create_types        = {&s.inhibitor_interface, s.surface_interface}
	s.manager_methods     = {{"destroy", "", nil}, {"create_inhibitor", "no", &s.create_types[0]}}
	s.manager_interface   = {name = "zwp_idle_inhibit_manager_v1", version = 1, method_count = 2, methods = &s.manager_methods[0]}

	// Ask for the list of everything that this desktop can do, and wait for it.
	s.queue = s.display_create_queue(display)
	wrapper := s.proxy_create_wrapper(display)
	s.proxy_set_queue(wrapper, s.queue)
	GET_REGISTRY :: 1
	args: [4]Argument
	s.registry = s.proxy_marshal_array_flags(wrapper, GET_REGISTRY, s.registry_interface, 1, 0, &args[0])
	s.proxy_wrapper_destroy(wrapper)
	s.listener = {
		global = proc "c" (data, registry: rawptr, name: u32, interface: cstring, version: u32) {
			if interface == "zwp_idle_inhibit_manager_v1" { _screen.manager_name = name }
		},
		global_remove = proc "c" (data, registry: rawptr, name: u32) {},
	}
	s.proxy_add_listener(s.registry, &s.listener, nil)
	s.display_roundtrip_queue(display, s.queue)
	if s.manager_name == 0 {
		log.warn("Cannot keep the screen on, as this desktop has no way to ask for it")
		return
	}
	BIND :: 0
	args = {{number = s.manager_name}, {text = s.manager_interface.name}, {number = 1}, {}}
	s.manager = s.proxy_marshal_array_flags(s.registry, BIND, &s.manager_interface, 1, 0, &args[0])
}

// Returns something to give to `_wayland_screen_free`, or nil if it's not possible.
@(private)
_wayland_screen_keep :: proc(window: Wayland_Window) -> (inhibitor: rawptr) {
	_connect(window.display)
	s := &_screen
	if s.manager == nil { return nil }
	CREATE_INHIBITOR :: 1
	args := [2]Argument{{}, {object = window.surface}}
	inhibitor = s.proxy_marshal_array_flags(s.manager, CREATE_INHIBITOR, &s.inhibitor_interface, 1, 0, &args[0])
	s.display_flush(window.display)
	return
}

@(private)
_wayland_screen_free :: proc(window: Wayland_Window, inhibitor: rawptr) {
	if inhibitor == nil { return }
	_screen.proxy_marshal_array_flags(inhibitor, 0, nil, 1, DESTROY, nil)
	_screen.display_flush(window.display)
}

// Before the connection to the desktop closes.
@(private)
_wayland_screen_shutdown :: proc() {
	s := &_screen
	if s.manager  != nil { s.proxy_marshal_array_flags(s.manager, 0, nil, 1, DESTROY, nil) }
	if s.registry != nil { s.proxy_destroy(s.registry) }
	if s.queue    != nil { s.event_queue_destroy(s.queue) }
	if s.library  != nil { dynlib.unload_library(s.library) }
	_screen = {}
}
