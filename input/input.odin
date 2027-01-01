/*
What the player means, instead of which key or button it was.

A game has actions, and a "profile" for each type of device says how it controls them. The keyboard and mouse
together are one too. Profiles are text files, see profile.odin.

	Action :: enum { Steer, Gas, Jump }

	controls := input.create([Action]input.Kind{.Steer = .Axis, .Gas = .Lever, .Jump = .Button})
	error    := input.profile_add(controls, #load("gamepad.ini", string))
	...
	platform.poll_events(window)
	input.update(controls, window, platform.poll_devices(), dt, bit_set[Action]{})
	steer := input.value(controls, Action.Steer)
	if input.pressed(controls, Action.Jump) { ... }

When several devices control the same action, the one that was touched last has it. So a joystick that lies on the
table does not disturb the keyboard, and nothing jumps when you plug something in.
*/
package input

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:reflect"
import "core:slice"
import "core:strings"
import "forge:platform"

Kind :: enum {
	Button, // 0 or 1
	Axis,   // from -1 to 1, and 0 when nobody touches it: a stick, or pedals
	Lever,  // from 0 to 1, and stays where you leave it
}

State :: struct {
	actions:   []Action, // those of the enum, and then the extra ones
	fixed:     int,      // how many are of the enum
	profiles:  [dynamic]Profile,
	slots:     [1 + platform.MAX_DEVICES]Slot, // the first is the keyboard and mouse
	window:    ^platform.Window,               // only during `update`
	listening: Listening,
	allocator: runtime.Allocator,
}

Action :: struct {
	name:    string,
	kind:    Kind,
	no_keys: bool,         // ignores the keyboard and mouse for now
	value:   f64,
	down:    bool,
	pressed: bool,
	owner:   Maybe(Owner), // who has it
}

Owner :: struct {
	slot, binding: int,
}

// Something that is plugged in.
Slot :: struct {
	device:     platform.Device,
	profile:    int,            // -1 if there is nothing here
	references: [dynamic]f64,   // for each binding: only when it's far from this, someone moved it
}

KEYBOARD :: 0 // the slot

// Moving something this much takes over an action. More than how much a joystick shakes on its own.
TAKE_OVER :: 0.1

@(require_results)
create :: proc(kinds: [$A]Kind, allocator := context.allocator) -> ^State where intrinsics.type_is_enum(A) {
	input := new(State, allocator)
	input.allocator = allocator
	input.actions   = make([]Action, len(A), allocator)
	input.fixed     = len(A)
	input.profiles  = make([dynamic]Profile, allocator)
	for kind, action in kinds {
		name, _ := reflect.enum_name_from_value(action)
		input.actions[int(action)] = {name = name, kind = kind}
	}
	for &slot in input.slots {
		slot.profile    = -1
		slot.references = make([dynamic]f64, allocator)
	}
	return input
}

destroy :: proc(input: ^State) {
	for &profile in input.profiles { _profile_destroy(&profile) }
	delete(input.profiles)
	for slot in input.slots { delete(slot.references) }
	for action in input.actions[input.fixed:] { delete(action.name, input.allocator) }
	delete(input.actions, input.allocator)
	free(input, input.allocator)
}

@(require_results)
value :: proc(input: ^State, action: $A) -> f64 where intrinsics.type_is_enum(A) {
	return input.actions[int(action)].value
}

// Is it held right now?
@(require_results)
down :: proc(input: ^State, action: $A) -> bool where intrinsics.type_is_enum(A) {
	return input.actions[int(action)].down
}

// Did it go down since the last update?
@(require_results)
pressed :: proc(input: ^State, action: $A) -> bool where intrinsics.type_is_enum(A) {
	return input.actions[int(action)].pressed
}

// Puts a lever somewhere, such as when the game starts. If a real lever has it, that one wins.
set_lever :: proc(input: ^State, action: $A, value: f64) where intrinsics.type_is_enum(A) {
	input.actions[int(action)].value = clamp(value, 0, 1)
}

// An action that is only known while the game runs, like those of a mod.
Extra :: struct {
	name: string, // in profiles: one word, and not one of the enum
	kind: Kind,
}

// Replaces all extra actions, and removes what was bound to the old ones. Their number is that in `extra`. The names are copied.
set_extra :: proc(input: ^State, extra: []Extra) {
	listen_cancel(input)
	for &profile, p in input.profiles {
		#reverse for binding, b in profile.bindings {
			if binding.action >= input.fixed { ordered_remove(&profile.bindings, b) }
		}
		profile_changed(input, p)
	}
	actions := make([]Action, input.fixed + len(extra), input.allocator)
	copy(actions, input.actions[:input.fixed])
	for e, i in extra { actions[input.fixed + i] = {name = strings.clone(e.name, input.allocator), kind = e.kind} }
	for action in input.actions[input.fixed:] { delete(action.name, input.allocator) }
	delete(input.actions, input.allocator)
	input.actions = actions
}

@(require_results)
extra_value :: proc(input: ^State, number: int) -> f64 { return input.actions[input.fixed + number].value }

@(require_results)
extra_down :: proc(input: ^State, number: int) -> bool { return input.actions[input.fixed + number].down }

@(require_results)
extra_pressed :: proc(input: ^State, number: int) -> bool { return input.actions[input.fixed + number].pressed }

set_extra_lever :: proc(input: ^State, number: int, value: f64) { input.actions[input.fixed + number].value = clamp(value, 0, 1) }

/*
Call once per frame. For the actions in `no_keys`, it's as if nobody touches the keyboard and mouse. Use it when those
are for something else, like typing text: `~bit_set[Action]{}` is all of them. `no_extra_keys` is the same for the extra ones.
*/
update :: proc(
	input: ^State, window: ^platform.Window, devices: []platform.Device, dt: f64, no_keys: bit_set[$A], no_extra_keys := false,
) where intrinsics.type_is_enum(A) {
	for &action, i in input.actions { action.no_keys = A(i) in no_keys if i < input.fixed else no_extra_keys }
	_update(input, window, devices, dt)
}

@(private)
_update :: proc(input: ^State, window: ^platform.Window, devices: []platform.Device, dt: f64) {
	input.window = window
	defer input.window = nil
	_update_slots(input, devices)
	if _listen(input) { return }

	for &action, index in input.actions {
		is_down := false
		for &slot, s in input.slots {
			if slot.profile < 0 { continue }
			for binding, b in input.profiles[slot.profile].bindings {
				if binding.action != index { continue }
				raw := _read_binding(input, slot, binding)
				if action.kind == .Button {
					// Before it was moved, an axis may say anything.
					if _moved(&slot.references[b], raw, binding) && abs(raw) > 0.5 { is_down = true }
					continue
				}
				me := Owner{s, b}
				if action.owner == me { continue }
				if !_moved(&slot.references[b], raw, binding) { continue }
				if old, owned := action.owner.?; owned {
					was := &input.slots[old.slot]
					was.references[old.binding] = _read_binding(input, was^, input.profiles[was.profile].bindings[old.binding])
				}
				action.owner = me
			}
		}

		if action.kind == .Button {
			action.pressed = is_down && !action.down
			action.down    = is_down
			action.value   = 1 if is_down else 0
			continue
		}

		owner, owned := action.owner.?
		if !owned {
			if action.kind == .Axis { action.value = 0 }
			continue
		}
		slot    := input.slots[owner.slot]
		binding := input.profiles[slot.profile].bindings[owner.binding]
		target  := shape(_read_binding(input, slot, binding), binding.deadzone, binding.curve)
		low     := -1.0 if action.kind == .Axis else 0.0
		switch {
		case binding.rate:
			action.value += target * binding.speed * dt
		case:
			// A stick can also be a lever: all the way down is 0.
			if action.kind == .Lever && !_one_sided(binding) { target = (target + 1) / 2 }
			step := binding.speed * dt if binding.speed > 0 else math.INF_F64
			action.value += clamp(target - action.value, -step, step)
		}
		action.value = clamp(action.value, low, 1)
	}
}

/*
From how far something moved to how much it should do. Works for both directions.

	deadzone: moving less than this does nothing, as most sticks don't return exactly to the middle. After it,
	          the result starts from 0, without a jump.
	curve:    1 is a straight line. With more, small movements do less, to steer precisely around the middle,
	          and the end is still the end.
*/
@(require_results)
shape :: proc(value, deadzone, curve: f64) -> f64 {
	size := clamp((abs(value) - deadzone) / (1 - deadzone), 0, 1)
	return math.copy_sign(math.pow(size, curve), value)
}

// Has it been moved on purpose? Letting go doesn't count, or it would take over from whoever has it now.
@(private)
_moved :: proc(reference: ^f64, raw: f64, binding: Binding) -> bool {
	if !_is_lever(binding) && abs(raw) < abs(reference^) { reference^ = raw }
	return abs(raw - reference^) > TAKE_OVER
}

// Keys and buttons are one-sided too, but go back when you let go.
@(private)
_is_lever :: proc(binding: Binding) -> bool {
	part, _ := binding.positive.(Part)
	return part.kind == .Axis && part.one_sided && binding.negative == nil
}

@(private)
_one_sided :: proc(binding: Binding) -> bool {
	if binding.negative != nil { return false }
	part, is_part := binding.positive.(Part)
	return !is_part || part.kind == .Button || part.one_sided
}

@(private)
_read_binding :: proc(input: ^State, slot: Slot, binding: Binding) -> f64 {
	if _, is_part := binding.positive.(Part); !is_part && input.actions[binding.action].no_keys { return 0 }
	raw := _read(input, slot, binding.positive) - _read(input, slot, binding.negative)
	return -raw if binding.inverted else raw
}

@(private)
_read :: proc(input: ^State, slot: Slot, source: Source) -> f64 {
	switch s in source {
	case platform.Key:
		// Also when it already went up again, or a short tap would be lost.
		w := input.window
		return 1 if w != nil && (platform.key_down(w, s) || platform.key_pressed(w, s)) else 0
	case platform.Mouse_Button:
		w := input.window
		return 1 if w != nil && (platform.mouse_down(w, s) || platform.mouse_pressed(w, s)) else 0
	case Part:
		return part_value(slot.device, s)
	}
	return 0
}

// From -1 to 1, or 0 to 1 if it's one-sided. Parts that the device doesn't have are 0.
@(require_results)
part_value :: proc(device: platform.Device, part: Part) -> (value: f64) {
	switch part.kind {
	case .Axis:
		if part.index >= device.axis_count { return 0 }
		value = f64(device.axes[part.index])
	case .Button:
		if part.index >= device.button_count { return 0 }
		return 1 if part.index in device.buttons else 0
	case .Hat_X, .Hat_Y:
		if part.index >= device.hat_count { return 0 }
		value = f64(device.hats[part.index][0 if part.kind == .Hat_X else 1])
	}
	if part.inverted  { value = -value }
	if part.one_sided { value = (value + 1) / 2 }
	return
}

@(private)
_update_slots :: proc(input: ^State, devices: []platform.Device) {
	if input.slots[KEYBOARD].profile < 0 {
		input.slots[KEYBOARD].profile = _profile_for(input, 0, 0, "keyboard")
		_reset_references(input, KEYBOARD)
	}
	for device, i in devices {
		slot := &input.slots[i + 1]
		new_one := device.connected && slot.device.connection != device.connection
		slot.device = device
		slot.device.name = {} // it points into `devices`: use that of the profile
		if !device.connected { slot.profile = -1 }
		if new_one || !device.connected {
			_let_go(input, i + 1)
		}
		if new_one {
			slot.profile = _profile_for(input, device.maker, device.product, device.name)
			_reset_references(input, i + 1)
		}
	}
}

// The device in this slot no longer has any action.
@(private)
_let_go :: proc(input: ^State, slot: int) {
	for &action in input.actions {
		if owner, owned := action.owner.?; owned && owner.slot == slot { action.owner = nil }
	}
}

// Everything counts as untouched. Also needed when the bindings of its profile change.
@(private)
_reset_references :: proc(input: ^State, slot: int) {
	s := &input.slots[slot]
	clear(&s.references)
	for binding in input.profiles[s.profile].bindings { append(&s.references, _read_binding(input, s^, binding)) }
}

// The number of the profile for this type of device. If we don't know it, that's a new one without bindings.
@(private)
_profile_for :: proc(input: ^State, maker, product: u16, name: string) -> int {
	id := Device_Id{maker, product}
	for &profile, i in input.profiles {
		if slice.contains(profile.ids[:profile.id_count], id) { return i }
	}
	profile := _profile_make(input.allocator)
	profile.name     = strings.clone(name, input.allocator)
	profile.ids[0]   = id
	profile.id_count = 1
	append(&input.profiles, profile)
	return len(input.profiles) - 1
}
