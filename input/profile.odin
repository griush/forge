package input

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "forge:platform"

/*
Everything about one type of device. As a file:

	# Anything after this sign is a comment.
	[device]
	name = DualSense
	id   = 054c:0ce6            # USB numbers. Several types that are alike can share a file: a:b, c:d
	                            # The keyboard and mouse have "keyboard" instead.
	[parts]                     # Only names. Without one, parts are called axis_0, button_0, hat_0_x and hat_0_y.
	left_y = axis_1 inverted    # up and right should be positive
	l2     = axis_2 one_sided   # rests at one end, instead of in the middle
	south  = button_0

	[parts windows]             # Only there, instead of those above. Systems don't agree on the numbers of some devices.
	south  = button_1

	[bindings]                  # An action can have several.
	Pitch    = left_y inverted deadzone 0.05 curve 1.5
	Yaw      = r2 - l2          # one part for each direction
	Throttle = r1 - l1 rate 0.4 # doesn't set the action, but changes it by this much per second
	Roll     = D - A speed 3    # keys. Moves there at this speed, instead of at once.
*/
Profile :: struct {
	name:     string,
	ids:      [MAX_IDS]Device_Id,
	id_count: int,
	parts:    [dynamic]Named_Part,
	bindings: [dynamic]Binding,
}

MAX_IDS :: 8

Device_Id :: struct { maker, product: u16 } // {} is the keyboard and mouse

Named_Part :: struct {
	name: string,
	part: Part,
}

Part :: struct {
	kind:      enum u8 { Axis, Button, Hat_X, Hat_Y },
	index:     int,
	inverted:  bool,
	one_sided: bool,
}

Source :: union {
	platform.Key,
	platform.Mouse_Button,
	Part,
}

Binding :: struct {
	action:             int,
	positive, negative: Source, // the second is optional
	inverted:           bool,
	deadzone:           f64,
	curve:              f64,
	speed:              f64, // per second, or 0 for at once
	rate:               bool,
}

@(private)
_profile_make :: proc(allocator: runtime.Allocator) -> Profile {
	return {parts = make([dynamic]Named_Part, allocator), bindings = make([dynamic]Binding, allocator)}
}

@(private)
_profile_destroy :: proc(profile: ^Profile) {
	allocator := profile.bindings.allocator
	delete(profile.name, allocator)
	for part in profile.parts { delete(part.name, allocator) }
	delete(profile.parts)
	delete(profile.bindings)
}

// Reads a profile. If we already have one for any of its devices, it replaces that one, also if it's plugged in. `error` says
// what is wrong, for whoever wrote the file, and is in the temporary allocator. "" is fine. With `skip_unknown`, actions that
// don't exist are no mistake, as extra ones come and go.
@(require_results)
profile_add :: proc(input: ^State, text: string, skip_unknown := false) -> (error: string) {
	profile := _profile_make(input.allocator)
	defer if error != "" { _profile_destroy(&profile) }

	section: string
	number := 0
	text := text
	for full_line in strings.split_lines_iterator(&text) {
		number += 1
		line := full_line
		if comment := strings.index_byte(line, '#'); comment >= 0 { line = line[:comment] }
		line = strings.trim_space(line)
		if line == "" { continue }
		if line[0] == '[' {
			section = line
			continue
		}

		equals := strings.index_byte(line, '=')
		if equals < 0 { return fmt.tprintf("line %d: expected `name = something`", number) }
		name, rest := strings.trim_space(line[:equals]), strings.trim_space(line[equals + 1:])

		problem: string
		switch section {
		case "[device]":   problem = _parse_device(&profile, name, rest)
		case "[parts]":    problem = _parse_part(&profile, name, rest)
		case "[parts windows]": when ODIN_OS == .Windows { problem = _parse_part(&profile, name, rest) }
		case "[parts linux]":   when ODIN_OS == .Linux   { problem = _parse_part(&profile, name, rest) }
		case "[bindings]":
			if skip_unknown && _action_for(input, name) < 0 { continue }
			problem = _parse_binding(input, &profile, name, rest)
		case:              problem = "expected [device], [parts], [parts windows], [parts linux] or [bindings] before this"
		}
		if problem != "" { return fmt.tprintf("line %d: %s", number, problem) }
	}
	if profile.id_count == 0 { return "it has no id" }

	for &old, i in input.profiles {
		for id in profile.ids[:profile.id_count] {
			if !slice.contains(old.ids[:old.id_count], id) { continue }
			_profile_destroy(&old)
			old = profile
			profile_changed(input, i)
			return
		}
	}
	append(&input.profiles, profile)
	return
}

// The first id in the text of a profile.
@(require_results)
profile_id :: proc(text: string) -> Device_Id {
	profile := _profile_make(context.temp_allocator)
	text := text
	for line in strings.split_lines_iterator(&text) {
		name, _, rest := strings.partition(line, "=")
		if strings.trim_space(name) != "id" { continue }
		rest, _, _ = strings.partition(rest, "#")
		_ = _parse_device(&profile, "id", strings.trim_space(rest))
		break
	}
	return profile.ids[0]
}

// Adds a binding, written as in a profile, such as "Page_Up - Page_Down rate 0.5". {} is the keyboard and mouse. `problem` is like `error`
// in `profile_add`.
@(require_results)
bind_text :: proc(input: ^State, id: Device_Id, action, text: string) -> (problem: string) {
	index := _profile_for(input, id.maker, id.product, "keyboard" if id == {} else "")
	problem = _parse_binding(input, &input.profiles[index], action, text)
	profile_changed(input, index)
	return
}

// Call after changing the bindings of a profile.
profile_changed :: proc(input: ^State, profile: int) {
	for &slot, s in input.slots {
		if slot.profile != profile { continue }
		_let_go(input, s)
		_reset_references(input, s)
	}
}

// The opposite of `profile_add`. Without `extra`, bindings of the extra actions are left out.
@(require_results)
profile_text :: proc(input: ^State, profile: Profile, allocator := context.allocator, extra := true) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "[device]\nname = %s\nid = ", profile.name)
	for id, i in profile.ids {
		if i == profile.id_count { break }
		if i > 0 { strings.write_string(&b, ", ") }
		if id == {} { strings.write_string(&b, "keyboard") } else { fmt.sbprintf(&b, "%04x:%04x", id.maker, id.product) }
	}
	strings.write_string(&b, "\n\n[parts]\n")
	for named in profile.parts {
		fmt.sbprintf(&b, "%s = %s%s%s\n", named.name, _plain_name(named.part),
			" inverted" if named.part.inverted else "", " one_sided" if named.part.one_sided else "")
	}
	strings.write_string(&b, "\n[bindings]\n")
	for binding in profile.bindings {
		if binding.action >= input.fixed && !extra { continue }
		fmt.sbprintf(&b, "%s = %s", input.actions[binding.action].name, binding_sources(profile, binding))
		if binding.deadzone != 0 { fmt.sbprintf(&b, " deadzone %.3f", binding.deadzone) }
		if binding.curve != 1    { fmt.sbprintf(&b, " curve %.3f", binding.curve) }
		if binding.speed != 0    { fmt.sbprintf(&b, " %s %.3f", "rate" if binding.rate else "speed", binding.speed) }
		strings.write_string(&b, "\n")
	}
	return strings.to_string(b)
}

// Such as "r2 - l2". In the temporary allocator.
@(require_results)
binding_sources :: proc(profile: Profile, binding: Binding) -> string {
	text := source_name(profile, binding.positive)
	if binding.negative != nil { text = fmt.tprintf("%s - %s", text, source_name(profile, binding.negative)) }
	if binding.inverted { text = fmt.tprintf("%s inverted", text) }
	return text
}

@(require_results)
source_name :: proc(profile: Profile, source: Source) -> string {
	switch s in source {
	case platform.Key:          return fmt.tprint(s)
	case platform.Mouse_Button: return fmt.tprintf("Mouse_%v", s)
	case Part:                  return part_name(profile, s)
	}
	return ""
}

// The name from the profile if it has one, or else a number, like "axis_0". In the temporary allocator.
@(require_results)
part_name :: proc(profile: Profile, part: Part) -> string {
	for named in profile.parts {
		if named.part.kind == part.kind && named.part.index == part.index { return named.name }
	}
	return _plain_name(part)
}

@(private)
_plain_name :: proc(part: Part) -> string {
	switch part.kind {
	case .Axis:   return fmt.tprintf("axis_%d", part.index)
	case .Button: return fmt.tprintf("button_%d", part.index)
	case .Hat_X:  return fmt.tprintf("hat_%d_x", part.index)
	case .Hat_Y:  return fmt.tprintf("hat_%d_y", part.index)
	}
	return ""
}

@(private="file")
_parse_device :: proc(profile: ^Profile, name, rest: string) -> (problem: string) {
	switch name {
	case "name":
		delete(profile.name, profile.bindings.allocator)
		profile.name = strings.clone(rest, profile.bindings.allocator)
	case "id":
		ids := rest
		for text in strings.split_iterator(&ids, ",") {
			if profile.id_count == MAX_IDS { return "too many ids" }
			id: Device_Id
			if t := strings.trim_space(text); t != "keyboard" {
				if len(t) != 9 || t[4] != ':' { return "an id looks like 054c:0ce6" }
				maker, maker_ok     := strconv.parse_uint(t[:4], 16)
				product, product_ok := strconv.parse_uint(t[5:], 16)
				if !maker_ok || !product_ok { return "an id looks like 054c:0ce6" }
				id = {u16(maker), u16(product)}
			}
			profile.ids[profile.id_count] = id
			profile.id_count += 1
		}
	case:
		return fmt.tprintf("a device has a name and an id, but no `%s`", name)
	}
	return
}

@(private="file")
_parse_part :: proc(profile: ^Profile, name, rest: string) -> (problem: string) {
	words := strings.fields(rest, context.temp_allocator)
	if len(words) == 0 { return "expected something like axis_0" }
	part, ok := _parse_plain_name(words[0])
	if !ok { return fmt.tprintf("`%s` is not like axis_0, button_0, hat_0_x or hat_0_y", words[0]) }
	for word in words[1:] {
		switch word {
		case "inverted":  part.inverted  = true
		case "one_sided": part.one_sided = true
		case:             return fmt.tprintf("`%s` is not `inverted` or `one_sided`", word)
		}
	}
	for &known in profile.parts {
		if known.name == name {
			known.part = part
			return
		}
	}
	append(&profile.parts, Named_Part{strings.clone(name, profile.bindings.allocator), part})
	return
}

@(private="file")
_parse_plain_name :: proc(name: string) -> (part: Part, ok: bool) {
	rest, limit := name, 0
	switch {
	case strings.has_prefix(name, "axis_"):   part.kind, rest, limit = .Axis,   name[5:], platform.MAX_AXES
	case strings.has_prefix(name, "button_"): part.kind, rest, limit = .Button, name[7:], platform.MAX_BUTTONS
	case strings.has_prefix(name, "hat_") && strings.has_suffix(name, "_x") && len(name) > 6:
		part.kind, rest, limit = .Hat_X, name[4:len(name) - 2], platform.MAX_HATS
	case strings.has_prefix(name, "hat_") && strings.has_suffix(name, "_y") && len(name) > 6:
		part.kind, rest, limit = .Hat_Y, name[4:len(name) - 2], platform.MAX_HATS
	case: return
	}
	part.index = strconv.parse_int(rest, 10) or_return
	return part, part.index >= 0 && part.index < limit
}

@(private="file")
_parse_source :: proc(profile: Profile, name: string) -> (source: Source, ok: bool) {
	if profile.id_count > 0 && profile.ids[0] == {} {
		if strings.has_prefix(name, "Mouse_") {
			return reflect.enum_from_name(platform.Mouse_Button, name[len("Mouse_"):])
		}
		return reflect.enum_from_name(platform.Key, name)
	}
	for named in profile.parts {
		if named.name == name { return named.part, true }
	}
	return _parse_plain_name(name)
}

@(private="file")
_action_for :: proc(input: ^State, name: string) -> int {
	for action, i in input.actions { if action.name == name { return i } }
	return -1
}

@(private="file")
_parse_binding :: proc(input: ^State, profile: ^Profile, name, rest: string) -> (problem: string) {
	binding := Binding{action = _action_for(input, name), curve = 1}
	if binding.action < 0 { return fmt.tprintf("there is no action `%s`", name) }

	words := strings.fields(rest, context.temp_allocator)
	if len(words) == 0 { return "expected a part or key" }
	ok: bool
	if binding.positive, ok = _parse_source(profile^, words[0]); !ok { return fmt.tprintf("unknown part or key `%s`", words[0]) }

	for i := 1; i < len(words); i += 1 {
		word := words[i]
		if word == "inverted" {
			binding.inverted = true
			continue
		}
		i += 1
		if i == len(words) { return fmt.tprintf("expected something after `%s`", word) }
		if word == "-" {
			if binding.negative, ok = _parse_source(profile^, words[i]); !ok { return fmt.tprintf("unknown part or key `%s`", words[i]) }
			continue
		}
		number, is_number := strconv.parse_f64(words[i])
		if !is_number || !(number >= 0 && number <= 1000) { return fmt.tprintf("`%s` is not a good number", words[i]) }
		switch word {
		case "deadzone":
			if number > 0.9 { return "a deadzone is at most 0.9" }
			binding.deadzone = number
		case "curve":
			if number < 0.1 || number > 10 { return "a curve is from 0.1 to 10" }
			binding.curve = number
		case "speed": binding.speed = number
		case "rate":  binding.speed, binding.rate = number, true
		case:         return fmt.tprintf("`%s` is not inverted, deadzone, curve, speed or rate", word)
		}
	}
	append(&profile.bindings, binding)
	return
}
