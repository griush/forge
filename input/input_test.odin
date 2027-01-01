package input

import "core:testing"
import "forge:platform"

@(private="file")
Test_Action :: enum { Roll, Throttle, Fire }

@(private="file")
STICK :: `
[device]
name = Test stick
id   = 1234:abcd, 1234:abce
[parts]
x     = axis_0
lever = axis_1 inverted one_sided
[bindings]
Roll     = x deadzone 0.1    # comment
Throttle = lever
Fire     = button_3
`

@(private="file")
KEYS :: `
[device]
name = Keyboard
id   = keyboard
[bindings]
Roll     = D - A speed 4
Throttle = Left_Shift - Left_Control rate 0.5
Fire     = Space
`

@(private="file")
Test :: struct {
	input:   ^State,
	window:  platform.Window,
	devices: [platform.MAX_DEVICES]platform.Device,
}

@(private="file")
start :: proc(t: ^testing.T, test: ^Test) {
	test.input = create([Test_Action]Kind{.Roll = .Axis, .Throttle = .Lever, .Fire = .Button})
	testing.expect_value(t, profile_add(test.input, STICK), "")
	testing.expect_value(t, profile_add(test.input, KEYS), "")
	test.devices[2] = {connected = true, connection = 1, maker = 0x1234, product = 0xabce, axis_count = 2, button_count = 8}
}

@(private="file")
tick :: proc(test: ^Test, dt := 0.1, keyboard := true) {
	no_keys := bit_set[Test_Action]{} if keyboard else ~bit_set[Test_Action]{}
	update(test.input, &test.window, test.devices[:], dt, no_keys)
	test.window.keys.pressed = {}
}

@(private="file")
near :: proc(t: ^testing.T, value, expected: f64, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) < 1e-6, "expected %v, got %v", expected, value, loc = loc)
}

@(test)
shape_has_a_dead_middle_and_full_ends :: proc(t: ^testing.T) {
	near(t, shape(0.09, 0.1, 1), 0)
	near(t, shape(-0.1, 0.1, 2), 0)
	near(t, shape(0.55, 0.1, 1), 0.5)
	near(t, shape(-0.55, 0.1, 2), -0.25)
	near(t, shape(1, 0.1, 2), 1)
	near(t, shape(-1, 0.3, 1.5), -1)
	testing.expect(t, shape(0.1001, 0.1, 1) < 0.001, "it must not jump after the dead zone")
}

@(test)
last_one_touched_wins :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	stick := &test.devices[2]

	// The lever says "full", but nobody touched it yet.
	stick.axes[1] = -1
	set_lever(test.input, Test_Action.Throttle, 0.6)
	tick(&test)
	near(t, value(test.input, Test_Action.Throttle), 0.6)

	stick.axes = {0 = 0.55, 1 = 0.5}
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 0.5)
	near(t, value(test.input, Test_Action.Throttle), 0.25)

	// The keyboard takes over, and a stick that shakes a bit doesn't get it back.
	test.window.keys.down = {.A, .Left_Shift}
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 0.1)
	near(t, value(test.input, Test_Action.Throttle), 0.3)
	stick.axes = {0 = 0.52, 1 = 0.48}
	test.window.keys.down = {}
	for _ in 0..<5 { tick(&test) }
	near(t, value(test.input, Test_Action.Roll), 0)
	near(t, value(test.input, Test_Action.Throttle), 0.3)

	// Letting go of the stick is not touching it, but moving it is.
	stick.axes[0] = 0
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 0)
	stick.axes[0] = -1
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), -1)

	// Unplugged while it was at the end, and while waiting for something to bind.
	listen(test.input, int(Test_Action.Fire))
	stick^ = {}
	tick(&test)
	testing.expect_value(t, test.input.actions[Test_Action.Roll].owner, nil)
	listen_cancel(test.input)
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 0)
}

@(test)
buttons_are_pressed_once :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	tick(&test)
	test.devices[2].buttons = {3}
	tick(&test)
	testing.expect(t, pressed(test.input, Test_Action.Fire) && down(test.input, Test_Action.Fire))
	tick(&test)
	testing.expect(t, !pressed(test.input, Test_Action.Fire) && down(test.input, Test_Action.Fire))
	test.devices[2].buttons = {}
	tick(&test)
	testing.expect(t, !down(test.input, Test_Action.Fire))

	// A tap that was over before we looked, and then the same while typing.
	test.window.keys.pressed = {.Space}
	tick(&test)
	testing.expect(t, pressed(test.input, Test_Action.Fire))
	tick(&test)
	test.window.keys.pressed = {.Space}
	tick(&test, keyboard = false)
	testing.expect(t, !pressed(test.input, Test_Action.Fire))
}

@(test)
listening_binds_what_moves :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	stick := &test.devices[2]
	tick(&test)

	// A stick, of which left is positive.
	listen(test.input, int(Test_Action.Roll))
	tick(&test)
	stick.axes[0] = -0.8
	tick(&test)
	testing.expect_value(t, test.input.listening.stage, Listening_Stage.No)
	stick.axes[0] = 0
	tick(&test)
	stick.axes[0] = -1
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 1)

	// Two buttons.
	listen(test.input, int(Test_Action.Roll))
	stick.buttons = {5}
	tick(&test)
	testing.expect_value(t, test.input.listening.stage, Listening_Stage.Negative)
	stick.buttons = {}
	tick(&test)
	stick.buttons = {6}
	tick(&test)
	tick(&test)
	stick.buttons = {}
	tick(&test)
	stick.buttons = {6}
	for _ in 0..<10 { tick(&test) }
	near(t, value(test.input, Test_Action.Roll), -1)

	profile := test.input.profiles[test.input.slots[3].profile]
	count := 0
	for binding in profile.bindings { if binding.action == int(Test_Action.Roll) { count += 1 } }
	testing.expect_value(t, count, 1)
}

@(test)
profiles_can_be_saved_and_loaded :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	before: [2]string
	for &text, i in before { text = profile_text(test.input, test.input.profiles[i], context.temp_allocator) }
	for text in before { testing.expect_value(t, profile_add(test.input, text), "") }
	testing.expect_value(t, len(test.input.profiles), 2)
	for text, i in before {
		testing.expect_value(t, profile_text(test.input, test.input.profiles[i], context.temp_allocator), text)
	}
}

// A device can be the first in one file, and the second in another.
@(test)
profiles_replace_those_of_the_same_device :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	tick(&test)
	testing.expect_value(t, profile_add(test.input, "[device]\nname = Mine\nid = 1234:0001, 1234:abce\n[bindings]\nRoll = axis_1"), "")
	testing.expect_value(t, len(test.input.profiles), 2)
	testing.expect_value(t, test.input.profiles[0].name, "Mine")

	// Also the one that is plugged in.
	test.devices[2].axes[1] = 1
	tick(&test)
	near(t, value(test.input, Test_Action.Roll), 1)
}

@(test)
mistakes_in_profiles_are_explained :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	HEAD :: "[device]\nid = 1111:2222\n"
	for text in ([]string{
		"", "Roll = x", "[device]\nid = 1111", "[device]\nid = 1111:zzzz", "[device]\ncolor = red", HEAD + "nonsense",
		HEAD + "[parts]\nx = axis_99", HEAD + "[parts]\nx = axis_-1", HEAD + "[parts]\nx =", HEAD + "[parts]\nx = hat_x",
		HEAD + "[bindings]\nJump = axis_0", HEAD + "[bindings]\nRoll = wheel", HEAD + "[bindings]\nRoll = axis_0 deadzone",
		HEAD + "[bindings]\nRoll = axis_0 deadzone 1", HEAD + "[bindings]\nRoll = axis_0 curve nan",
		HEAD + "[bindings]\nRoll = axis_0 -", HEAD + "[bindings]\nRoll =",
	}) {
		testing.expectf(t, profile_add(test.input, text) != "", "no complaint about %q", text)
	}
	testing.expect_value(t, len(test.input.profiles), 2)
}

// Each system has its own numbers for some devices.
@(test)
parts_of_this_system :: proc(t: ^testing.T) {
	input := create([Test_Action]Kind{.Roll = .Axis, .Throttle = .Lever, .Fire = .Button})
	defer destroy(input)
	error := profile_add(input, "[device]\nid = 1234:0001\n[parts]\na = button_0\n[parts linux]\na = button_1\n[parts windows]\na = button_2\n")
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(input.profiles[0].parts), 1)
	testing.expect_value(t, input.profiles[0].parts[0].part.index, 2 when ODIN_OS == .Windows else 1)
}

@(test)
actions_can_be_added_while_running :: proc(t: ^testing.T) {
	test: Test
	start(t, &test)
	defer destroy(test.input)
	tick(&test)
	before := profile_text(test.input, test.input.profiles[1], context.temp_allocator)
	set_extra(test.input, {{"door", .Button}, {"heat", .Lever}})
	testing.expect_value(t, bind_text(test.input, {}, "door", "K"), "")
	testing.expect_value(t, bind_text(test.input, {}, "heat", "P - O rate 1"), "")
	testing.expect(t, bind_text(test.input, {}, "window", "L") != "")
	testing.expect(t, bind_text(test.input, {}, "door", "Nothing") != "")
	set_extra_lever(test.input, 1, 0.5)
	near(t, extra_value(test.input, 1), 0.5)

	test.window.keys.down = {.K, .P}
	tick(&test)
	testing.expect(t, extra_pressed(test.input, 0) && extra_down(test.input, 0))
	near(t, extra_value(test.input, 1), 0.6)
	update(test.input, &test.window, test.devices[:], 0.1, bit_set[Test_Action]{}, no_extra_keys = true)
	testing.expect(t, !extra_down(test.input, 0))
	test.window.keys.down = {}

	// The general file doesn't have them, and the full one can be read after they are gone.
	full := profile_text(test.input, test.input.profiles[1], context.temp_allocator)
	testing.expect_value(t, profile_text(test.input, test.input.profiles[1], context.temp_allocator, extra = false), before)
	set_extra(test.input, {})
	testing.expect_value(t, profile_text(test.input, test.input.profiles[1], context.temp_allocator), before)
	testing.expect(t, profile_add(test.input, full) != "")
	testing.expect_value(t, profile_add(test.input, full, skip_unknown = true), "")
	testing.expect_value(t, profile_text(test.input, test.input.profiles[1], context.temp_allocator), before)
	tick(&test)
}
