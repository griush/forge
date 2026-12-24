package input

import "forge:platform"

/*
"Press something to bind it". `listen` starts it, and then `update` waits until something moves, and binds that to the
action. Meanwhile no action changes.

A stick needs one movement, in the positive direction. A key or button can only be on or off, so if the action
has two directions, we ask for the other one too.
*/
Listening :: struct {
	stage:    Listening_Stage,
	action:   int,
	slot:     int,    // of `positive`
	positive: Source,
	before:   [1 + platform.MAX_DEVICES]platform.Device, // to see what moved
}

Listening_Stage :: enum {
	No,
	Positive, // waiting for the first one
	Negative, // waiting for the opposite
}

listen :: proc(input: ^State, action: int) {
	input.listening = {stage = .Positive, action = action}
	for slot, i in input.slots { input.listening.before[i] = slot.device }
}

listen_cancel :: proc(input: ^State) {
	input.listening = {}
}

@(private)
_listen :: proc(input: ^State) -> (busy: bool) {
	l := &input.listening
	if l.stage == .No { return false }

	slot, source, inverted, found := _find_movement(input)
	if !found { return true }
	for s, i in input.slots { l.before[i] = s.device }

	kind := input.actions[l.action].kind
	part, is_part := source.(Part)
	digital := !is_part || part.kind == .Button || (part.kind == .Axis && part.one_sided)
	lever   := kind == .Lever && is_part && part.kind == .Axis

	if l.stage == .Positive {
		if digital && !lever && kind != .Button {
			l.stage, l.slot, l.positive = .Negative, slot, source
			return true
		}
		_bind(input, slot, {action = l.action, positive = source, inverted = inverted})
	} else {
		if slot != l.slot || source == l.positive { return true } // both must be on the same device
		_bind(input, slot, {action = l.action, positive = l.positive, negative = source})
	}
	l^ = {}
	return true
}

// Replaces what this device had for the action.
@(private="file")
_bind :: proc(input: ^State, slot: int, binding: Binding) {
	binding := binding
	index   := input.slots[slot].profile
	profile := &input.profiles[index]
	kind    := input.actions[binding.action].kind

	binding.curve = 1
	part, is_part := binding.positive.(Part)
	switch {
	case kind == .Button:
	case is_part && part.kind == .Axis:
		if kind == .Axis { binding.deadzone, binding.curve = 0.05, 1.5 }
	case kind == .Lever:
		binding.speed, binding.rate = 0.4, true
	case:
		binding.speed = 3 // a third of a second from the middle to the end
	}

	unbind(input, index, binding.action)
	append(&profile.bindings, binding)
	profile_changed(input, index)
}

// Removes all bindings of an action from a profile.
unbind :: proc(input: ^State, profile, action: int) {
	bindings := &input.profiles[profile].bindings
	#reverse for binding, i in bindings {
		if binding.action == action { ordered_remove(bindings, i) }
	}
	profile_changed(input, profile)
}

@(private="file")
_find_movement :: proc(input: ^State) -> (slot: int, source: Source, inverted, found: bool) {
	if w := input.window; w != nil {
		for key in w.keys.pressed {
			if key != .Unknown { return KEYBOARD, key, false, true }
		}
		// Not the left button, which is for the user interface.
		for button in w.mouse_buttons.pressed {
			if button != .Left { return KEYBOARD, button, false, true }
		}
	}

	for s, i in input.slots {
		if i == KEYBOARD || s.profile < 0 { continue }
		before := &input.listening.before[i]
		now    := s.device
		if before.connection != now.connection {
			before^ = now
			continue
		}
		for button in now.buttons - before.buttons { return i, Part{kind = .Button, index = button}, false, true }
		before.buttons = now.buttons // so that it can go up and down again
		for hat in 0..<now.hat_count {
			if x := now.hats[hat].x; x != 0 && x != before.hats[hat].x { return i, Part{kind = .Hat_X, index = hat}, x < 0, true }
			if y := now.hats[hat].y; y != 0 && y != before.hats[hat].y { return i, Part{kind = .Hat_Y, index = hat}, y < 0, true }
		}
		for axis in 0..<now.axis_count {
			// If the profile knows this axis, it also knows its direction, and whether it's one-sided.
			part := Part{kind = .Axis, index = axis}
			for named in input.profiles[s.profile].parts {
				if named.part.kind == .Axis && named.part.index == axis { part = named.part }
			}
			moved := part_value(now, part) - part_value(before^, part)
			if abs(moved) > 0.4 { return i, part, moved < 0, true }
		}
	}
	return
}
