/*
Windows, buttons and sliders for developers, using vendor:microui. Not meant for menus that players see:
it has a single small font without accents, and no styling to speak of.

microui is an "immediate mode" UI. There are no button objects: you call mu.button every frame, which both
draws it and tells you if it was clicked. This package gives it input and draws the result, and you use
microui directly for everything in between:

	ctx := debug_ui.begin(ui, window)
	if mu.window(ctx, "Hello", {40, 40, 300, 200}) {
		if .SUBMIT in mu.button(ctx, "Click me") { ... }
	}
	debug_ui.end(ui)
	...
	debug_ui.draw(ui, frame) // last, so that it ends up on top

Always call begin and end, also when there is nothing to show.
*/
package debug_ui

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:unicode/utf8"
import "forge:gpu"
import "forge:platform"
import mu "vendor:microui"

// Every letter is one. Anything beyond this is not drawn.
MAX_QUADS :: 16384

SCROLL_SPEED :: 30 // UI units per step of the wheel

NAME_WIDTH :: 120 // UI units, the first column of `value` and `slider`

State :: struct {
	ctx:          mu.Context,
	device:       ^gpu.Device,
	pipeline:     gpu.Pipeline,
	atlas:        gpu.Texture, // all letters and icons in one image
	quads:        [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	window:       ^platform.Window,
	scale:        int, // pixels per UI unit. Whole numbers only, as the font would get blurry.
	slider_value: f32, // see `slider`
	allocator:    runtime.Allocator,
}

// Structs from here to `create` must match those with the same names in debug_ui.slang.
@(private)
Quad :: struct {
	position:       [2]f32, // pixels
	size:           [2]f32,
	atlas_position: [2]f32, // pixels in the atlas
	atlas_size:     [2]f32,
	color:          mu.Color,
	texture:        u32, // instead of the atlas, see `image`. Then alpha is the least that every pixel has.
}

@(private) NO_TEXTURE :: max(u32)
// microui can't draw images, but it has icons with numbers. From here on, those are textures.
@(private) FIRST_TEXTURE :: 1000

@(private)
Constants :: struct {
	quads:       gpu.Address,
	screen_size: [2]f32,
	atlas_size:  [2]f32,
	atlas:       u32,
}

// `color_format` is that of the targets it will draw to.
@(require_results)
create :: proc(device: ^gpu.Device, color_format: gpu.Format, allocator := context.allocator) -> (ui: ^State, err: gpu.Error) {
	// Allocated, because microui's context is hundreds of kilobytes: too large for the stack.
	state, alloc_err := new(State, allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	defer if err != nil { destroy(state) }
	state.device    = device
	state.allocator = allocator
	state.scale     = 1

	mu.init(&state.ctx, _set_clipboard, _get_clipboard, state)
	state.ctx.text_width  = mu.default_atlas_text_width
	state.ctx.text_height = mu.default_atlas_text_height

	state.atlas = gpu.texture_create(device, {
		size   = {mu.DEFAULT_ATLAS_WIDTH, mu.DEFAULT_ATLAS_HEIGHT},
		format = .R8_Unorm,
		pixels = mu.default_atlas_alpha[:],
	}) or_return

	state.pipeline = gpu.pipeline_create(device, {
		shader        = #load("debug_ui.spv", []u32), // compiled from debug_ui.slang by build.sh
		color_formats = {color_format},
		blend         = .Alpha,
	}) or_return

	for &buffer in state.quads {
		buffer = gpu.buffer_create(device, MAX_QUADS * size_of(Quad)) or_return
	}
	return state, nil
}

// The device must be done with it: call gpu.device_wait_idle first.
destroy :: proc(ui: ^State) {
	if ui == nil { return }
	if ui.pipeline != {} { gpu.pipeline_destroy(ui.device, ui.pipeline) }
	if ui.atlas    != {} { gpu.texture_destroy(ui.device, ui.atlas) }
	for buffer in ui.quads {
		if buffer != {} { gpu.buffer_destroy(ui.device, buffer) }
	}
	free(ui, ui.allocator)
}

// Call after platform.poll_events.
@(require_results)
begin :: proc(ui: ^State, window: ^platform.Window) -> ^mu.Context {
	ui.window = window
	ui.scale  = max(1, int(math.round(window.pixel_scale.y)))
	_feed_input(ui, window)
	mu.begin(&ui.ctx)
	return &ui.ctx
}

end :: proc(ui: ^State) {
	mu.end(&ui.ctx)
}

// Is the mouse over a window, or dragging something? Then the game should ignore it.
@(require_results)
wants_mouse :: proc(ui: ^State) -> bool {
	return ui.ctx.hover_root != nil || (ui.ctx.focus_id != 0 && ui.ctx.mouse_down_bits != {})
}

// Is someone typing in a text field? Then the game should ignore the keyboard.
@(require_results)
wants_keyboard :: proc(ui: ^State) -> bool {
	return ui.ctx.focus_id != 0 && ui.ctx.textbox_state.id == u64(ui.ctx.focus_id)
}

// Helpers. Each makes its own row, and what comes after it gets the full width again.

// A row with a name and a value: debug_ui.value(ui, "Airspeed", "%.1f m/s", airspeed)
value :: proc(ui: ^State, name, format: string, args: ..any) {
	mu.layout_row(&ui.ctx, {NAME_WIDTH, -1})
	mu.label(&ui.ctx, name)
	mu.label(&ui.ctx, fmt.tprintf(format, ..args))
	mu.layout_row(&ui.ctx, {-1})
}

/*
An image, in the next place of the current row and as large as fits there. `texture` is from gpu.texture_index. It must stay until the
frame is drawn. Its alpha is ignored, unless it's `transparent`.
*/
image :: proc(ui: ^State, texture: u32, size: [2]int, transparent := false) {
	rect  := mu.layout_next(&ui.ctx)
	scale := min(f32(rect.w) / f32(size.x), f32(rect.h) / f32(size.y))
	fits  := mu.Rect{rect.x, rect.y, i32(f32(size.x) * scale), i32(f32(size.y) * scale)}
	mu.draw_icon(&ui.ctx, mu.Icon(FIRST_TEXTURE + texture), fits, {255, 255, 255, 0 if transparent else 255})
}

// A number as a bar that starts at 0. Unlike the other helpers, this takes one place in the current row.
bar :: proc(ui: ^State, value, low, high: f64) {
	rect := mu.layout_next(&ui.ctx)
	mu.draw_rect(&ui.ctx, rect, ui.ctx.style.colors[.BASE])

	zero := clamp(0, low, high)
	from := (min(value, zero) - low) / (high - low)
	to   := (max(value, zero) - low) / (high - low)
	from, to = clamp(from, 0, 1), clamp(to, 0, 1)
	mu.draw_rect(&ui.ctx, {
		rect.x + i32(from * f64(rect.w)), rect.y + 2, max(i32((to - from) * f64(rect.w)), 2), rect.h - 4,
	}, {90, 160, 220, 255})
	mu.draw_control_text(&ui.ctx, fmt.tprintf("%.2f", value), rect, .TEXT, {.ALIGN_CENTER})
}

/*
A row with a name and a slider: debug_ui.slider(ui, "Mass", &params.mass, 500, 2000)
Shift + click to type a number. Unlike mu.slider, it works with f64. With `scale` it shows another unit than that of
the value, and `low` and `high` are in that one too: math.DEG_PER_RAD to show radians as degrees.

microui recognizes a slider by the address of its value. Ours always has the same one, as microui only sees
a copy in f32, so we add the address of the real value.
*/
slider :: proc(ui: ^State, name: string, value: ^f64, low, high: f64, format := "%.3f", scale := 1.0) -> (result: mu.Result_Set) {
	mu.layout_row(&ui.ctx, {NAME_WIDTH, -1})
	mu.label(&ui.ctx, name)

	mu.push_id(&ui.ctx, uintptr(value))
	defer mu.pop_id(&ui.ctx)

	// microui moves values from outside into the range, and calls that a change. But only the user may change it.
	ui.slider_value = clamp(f32(value^ * scale), f32(low), f32(high))
	result = mu.slider(&ui.ctx, &ui.slider_value, f32(low), f32(high), 0, format)
	if .CHANGE in result {
		value^ = f64(ui.slider_value) / scale // only then, or it would lose precision just by being shown
	}
	mu.layout_row(&ui.ctx, {-1})
	return
}

/*
A row with a name and a button that opens a list to choose from. Returns true when something else was chosen:
debug_ui.dropdown(ui, "Quality", &quality, [Quality]string{.Low = "Low", .High = "High"})
*/
dropdown :: proc(ui: ^State, name: string, value: ^$E, options: [E]string) -> (changed: bool) where intrinsics.type_is_enum(E) {
	ctx := &ui.ctx
	mu.push_id(ctx, name)
	defer mu.pop_id(ctx)

	mu.layout_row(ctx, {NAME_WIDTH, -1})
	mu.label(ctx, name)
	clicked := .SUBMIT in mu.button(ctx, options[value^], opt = {})
	button  := ctx.last_rect
	icon    := mu.Rect{button.x + button.w - button.h, button.y, button.h, button.h}
	mu.draw_icon(ctx, .EXPANDED, icon, ctx.style.colors[.TEXT])
	mu.layout_row(ctx, {-1})

	if clicked {
		mu.open_popup(ctx, "options")
		// microui opens it at the mouse, but a list belongs below its button.
		mu.get_container(ctx, "options").rect = {button.x, button.y + button.h, button.w, 1}
	}
	if mu.popup(ctx, "options") {
		mu.layout_row(ctx, {button.w - 2 * ctx.style.padding})
		for option, e in options {
			if .SUBMIT in mu.button(ctx, option, opt = {}) {
				changed = e != value^
				value^  = e
				mu.get_current_container(ctx).open = false
			}
		}
	}
	return
}

// Call while recording a frame, outside of cmd_begin_rendering and cmd_end_rendering.
draw :: proc(ui: ^State, frame: gpu.Frame) {
	if ui.ctx.root_list.idx == 0 { return } // no windows

	cmd := frame.cmd
	gpu.cmd_begin_rendering(cmd, frame.size, {{texture = frame.target, load_op = .Load}})
	defer gpu.cmd_end_rendering(cmd)
	gpu.cmd_set_pipeline(cmd, ui.pipeline)

	batch := Batch{
		ui        = ui,
		cmd       = cmd,
		address   = gpu.buffer_address(ui.device, ui.quads[frame.index]),
		quads     = ([^]Quad)(raw_data(gpu.buffer_bytes(ui.device, ui.quads[frame.index])))[:MAX_QUADS],
		constants = {
			screen_size = {f32(frame.size.x), f32(frame.size.y)},
			atlas_size  = {mu.DEFAULT_ATLAS_WIDTH, mu.DEFAULT_ATLAS_HEIGHT},
			atlas       = gpu.texture_index(ui.device, ui.atlas),
		},
	}

	command: ^mu.Command
	for variant in mu.next_command_iterator(&ui.ctx, &command) {
		switch c in variant {
		case ^mu.Command_Text:
			position := c.pos
			for character in c.str {
				glyph := mu.default_atlas[mu.DEFAULT_ATLAS_FONT + min(int(character), 127)]
				_push_quad(&batch, {position.x, position.y, glyph.w, glyph.h}, glyph, c.color)
				position.x += glyph.w
			}
		case ^mu.Command_Rect:
			_push_quad(&batch, c.rect, mu.default_atlas[mu.DEFAULT_ATLAS_WHITE], c.color)
		case ^mu.Command_Icon:
			if int(c.id) >= FIRST_TEXTURE {
				_push_quad(&batch, c.rect, {0, 0, mu.DEFAULT_ATLAS_WIDTH, mu.DEFAULT_ATLAS_HEIGHT}, c.color, u32(c.id) - FIRST_TEXTURE)
				continue
			}
			icon := mu.default_atlas[int(c.id)]
			x := c.rect.x + (c.rect.w - icon.w) / 2
			y := c.rect.y + (c.rect.h - icon.h) / 2
			_push_quad(&batch, {x, y, icon.w, icon.h}, icon, c.color)
		case ^mu.Command_Clip:
			// What we have so far was not clipped by this rectangle, so draw it before changing it.
			_flush(&batch)
			gpu.cmd_set_scissor(cmd,
				[2]int{int(c.rect.x), int(c.rect.y)} * ui.scale,
				[2]int{int(c.rect.w), int(c.rect.h)} * ui.scale)
		case ^mu.Command_Jump:
			// Followed by the iterator.
		}
	}
	_flush(&batch)
	if batch.overflowed {
		log.warnf("debug_ui: more than %d letters and rectangles, not all are drawn", MAX_QUADS)
	}
}

@(private)
Batch :: struct {
	ui:         ^State,
	cmd:        ^gpu.Command_Buffer,
	address:    gpu.Address,
	quads:      []Quad,
	count:      int, // written so far
	drawn:      int, // of those, already drawn
	overflowed: bool,
	constants:  Constants,
}

@(private)
_push_quad :: proc(batch: ^Batch, rect, atlas: mu.Rect, color: mu.Color, texture: u32 = NO_TEXTURE) {
	if batch.count == len(batch.quads) {
		batch.overflowed = true
		return
	}
	scale := f32(batch.ui.scale)
	batch.quads[batch.count] = {
		position       = {f32(rect.x), f32(rect.y)} * scale,
		size           = {f32(rect.w), f32(rect.h)} * scale,
		atlas_position = {f32(atlas.x), f32(atlas.y)},
		atlas_size     = {f32(atlas.w), f32(atlas.h)},
		color          = color,
		texture        = texture,
	}
	batch.count += 1
}

@(private)
_flush :: proc(batch: ^Batch) {
	count := batch.count - batch.drawn
	if count == 0 { return }
	batch.constants.quads = batch.address + gpu.Address(batch.drawn * size_of(Quad))
	gpu.cmd_push_constants(batch.cmd, &batch.constants)
	gpu.cmd_draw(batch.cmd, count * 6) // two triangles each
	batch.drawn = batch.count
}

@(private)
_feed_input :: proc(ui: ^State, window: ^platform.Window) {
	ctx := &ui.ctx
	for event in window.events {
		switch e in event {
		case platform.Event_Mouse_Move:
			if !window.mouse_captured {
				p := _to_ui(ui, window, e.position)
				mu.input_mouse_move(ctx, p.x, p.y)
			}
		case platform.Event_Mouse_Button:
			button: mu.Mouse
			#partial switch e.button {
			case .Left:   button = .LEFT
			case .Right:  button = .RIGHT
			case .Middle: button = .MIDDLE
			case:         continue
			}
			// Always pass on releases, or a button could stay down forever.
			if e.action == .Release {
				mu.input_mouse_up(ctx, ctx.mouse_pos.x, ctx.mouse_pos.y, button)
			} else if !window.mouse_captured {
				mu.input_mouse_down(ctx, ctx.mouse_pos.x, ctx.mouse_pos.y, button)
			}
		case platform.Event_Scroll:
			if !window.mouse_captured {
				mu.input_scroll(ctx, i32(e.delta.x * -SCROLL_SPEED), i32(e.delta.y * -SCROLL_SPEED))
			}
		case platform.Event_Key:
			if key, ok := _to_ui_key(e.key); ok {
				if e.action == .Release {
					mu.input_key_up(ctx, key)
				} else {
					mu.input_key_down(ctx, key)
				}
			}
		case platform.Event_Text:
			bytes, size := utf8.encode_rune(e.character)
			mu.input_text(ctx, string(bytes[:size]))
		case platform.Event_Close, platform.Event_Resize, platform.Event_Focus:
		}
	}
}

@(private)
_to_ui :: proc(ui: ^State, window: ^platform.Window, position: [2]f64) -> [2]i32 {
	p := position * window.pixel_scale / f64(ui.scale)
	return {i32(p.x), i32(p.y)}
}

@(private)
_to_ui_key :: proc(key: platform.Key) -> (result: mu.Key, ok: bool) {
	#partial switch key {
	case .Left_Shift,   .Right_Shift:   return .SHIFT,     true
	case .Left_Control, .Right_Control: return .CTRL,      true
	case .Left_Alt,     .Right_Alt:     return .ALT,       true
	case .Enter,        .Keypad_Enter:  return .RETURN,    true
	case .Backspace:                    return .BACKSPACE, true
	case .Delete:                       return .DELETE,    true
	case .Left:                         return .LEFT,      true
	case .Right:                        return .RIGHT,     true
	case .Home:                         return .HOME,      true
	case .End:                          return .END,       true
	case .A:                            return .A,         true
	case .X:                            return .X,         true
	case .C:                            return .C,         true
	case .V:                            return .V,         true
	}
	return
}

@(private)
_set_clipboard :: proc(user_data: rawptr, text: string) -> (ok: bool) {
	platform.clipboard_set((^State)(user_data).window, text)
	return true
}

@(private)
_get_clipboard :: proc(user_data: rawptr) -> (text: string, ok: bool) {
	return platform.clipboard((^State)(user_data).window), true
}
