## Platform-independent Model-View-Update state and stepping.
import Layout
import LayoutTypes
import Renderer
import Element
import Event
import Drag
import Geom exposing [Bounds, Pos, Size]
import rr.App
import rr.Devices
import rr.Draw as Drawing
import rr.Font
import rr.Window
import rr.Keys
import rr.Mouse
import rr.Texture

EventBindings(msg) : Dict(U64, List(Event.Handler(msg)))

ScrollState : {
	## Current horizontal and vertical content displacement.
	position : Pos,

	## Horizontal and vertical velocity retained for inertial scrolling.
	momentum : { x : F32, y : F32 },

	## Whether pointer-driven scrolling is currently active.
	pointer_active : Bool,

	## Pointer position captured when the current drag began.
	pointer_origin : Pos,

	## Scroll position captured when the current drag began.
	scroll_origin : Pos,

	## Time associated with the current inertial scroll motion.
	momentum_time : F32,
}

default_scroll_state : ScrollState
default_scroll_state = {
	position: Pos.{ x: 0, y: 0 },
	momentum: { x: 0, y: 0 },
	pointer_active: Bool.False,
	pointer_origin: Pos.{ x: 0, y: 0 },
	scroll_origin: Pos.{ x: 0, y: 0 },
	momentum_time: 0,
}

Program :: [].{

	## Closed set of leaf payloads supported by the program renderer.
	Payload : [Canvas(Box(CanvasDraw)), Image(Texture)]

	## A synchronous custom drawing callback over resolved canvas bounds.
	CanvasDraw : Drawing.Frame, Bounds => Try({}, Renderer.ScopeError)

	## Application-facing view specialized to the standard program payload.
	View(msg) : Element.View(msg, Payload)

	State(model, msg) : {
		model : model,
		layout : Layout(Payload),
		event_bindings : EventBindings(msg),
		hovered : List(U64),
		focused : U64,
		scroll : Dict(U64, ScrollState),
		drag : Drag.DragState,
		screen : Size,
	}

	## Adapt an argv-aware configure function and effectful application
	## init/update/view functions to RocRay's program contract. The application
	## update callback receives one message at a time.
	new = |configure, init!, update!, view| {
		run! : startup => Try(State(model, msg), [Exit(I64), ..errors])
			where [startup.load_default_font! : startup => Try(Font, App.DefaultFontError)]
		run! = |startup| {
			font = startup.load_default_font!().map_err(|_| Exit(1))?
			model = init!(startup)?
			Ok({
				model,
				layout: Layout.new(font),
				event_bindings: Dict.empty(),
				hovered: [],
				focused: 0,
				scroll: Dict.empty(),
				drag: Idle,
				screen: Size.{ w: 0, h: 0 },
			})
		}

		update_! : State(model, msg), App.Input(msg), App.Io => Try(State(model, msg), [Exit(I64)])
		update_! = |state, program_input, io| {
			input = program_input.fields()
			{ mouse, .. } = input.devices
			task_messages = input.messages
			screen = Size.{ w: input.window.size.width.to_f32(), h: input.window.size.height.to_f32() }

			scroll = update_scroll_containers(state.layout, state.scroll, mouse.position(), mouse.wheel_delta()).map_err(|_| Exit(1))?
			{ messages: event_messages, hovered, focused, drag } = handle_events(state.layout, state.event_bindings, input.devices, state.hovered, state.focused, state.drag).map_err(|_| Exit(1))?
			var $model = state.model
			for message in task_messages {
				$model = update!($model, message, io, program_input)
			}
			for message in event_messages {
				$model = update!($model, message, io, program_input)
			}

			var $layout = state.layout.clear()
			empty_bindings : EventBindings(msg)
			empty_bindings = Dict.empty()
			var $event_bindings = empty_bindings
			for element_op in view($model) {
				($layout, node) = $layout.update(
					element_op,
					|node_id| get_box_status(node_id, hovered, focused, mouse),
					|node_id| scroll.get(node_id).map_ok(|item| { x: item.position.x, y: item.position.y }).ok_or({ x: 0, y: 0 }),
				).map_err(|_| Exit(1))?
				$event_bindings = match node {
					Node(node_id, Events(events)) => $event_bindings.insert(node_id, events)
					_ => $event_bindings
				}
			}

			$layout = $layout.solve({ w: screen.w, h: screen.h }).map_err(|_| Exit(1))?
			cursor = hovered_cursor($layout, hovered)
			_ = Mouse.set_cursor!(cursor)
			Ok({
				model: $model,
				layout: $layout,
				event_bindings: $event_bindings,
				hovered,
				focused,
				scroll,
				drag,
				screen,
			})
		}

		render! = |state, frame| {
			_ = Renderer.draw!(frame, state.layout, state.screen, draw_payload!)
			# _ = frame.fps!({ pos: { x: 10, y: 10 }, size: 20, color: { r: 0, g: 228, b: 48, a: 255 } })
			Ok({})
		}

		{
			init!: { config: configure, run! },
			update!: update_!,
			render!,
		}
	}
}

draw_payload! : Drawing.Frame, Bounds, Program.Payload => Try({}, Renderer.ScopeError)
draw_payload! = |frame, bounds, payload| match payload {
	Canvas(draw) => (Box.unbox(draw))(frame, bounds)
	Image(texture) => {
		frame.texture!({
			texture,
			placement: Into({ x: bounds.position.x, y: bounds.position.y, width: bounds.size.w, height: bounds.size.h }),
		})
		Ok({})
	}
}

## Return whether an overflow mode permits user scrolling.
scrolls_axis : Element.Overflow -> Bool
scrolls_axis = |mode| match mode {
	Visible => Bool.False
	Hidden => Bool.False
	Scroll => Bool.True
}

## Clamp one retained scroll axis to its valid content range.
clamp_scroll_axis : Element.Overflow, F32, F32, F32 -> F32
clamp_scroll_axis = |mode, current, content, viewport| {
	if scrolls_axis(mode) {
		minimum = 0 - F32.max(content - viewport, 0)
		F32.min(0, F32.max(minimum, current))
	} else {
		0
	}
}

## Clamp retained state and apply each wheel axis to the deepest hovered
## container that scrolls on that axis.
update_scroll_containers : Layout(payload), Dict(U64, ScrollState), { x : F32, y : F32 }, { x : F32, y : F32 } -> Try(Dict(U64, ScrollState), Layout.LayoutError)
update_scroll_containers = |layout, scroll, pointer, wheel| {
	hovered = layout.hover_path(pointer)?
	containers = layout.scroll_containers()
	var $scroll = scroll
	for node in containers {
		{
			current = $scroll.get(node.id).ok_or(default_scroll_state)
			base_x = clamp_scroll_axis(node.overflow.x, current.position.x, node.content_dimensions.w, node.scroll_container_dimensions.w)
			base_y = clamp_scroll_axis(node.overflow.y, current.position.y, node.content_dimensions.h, node.scroll_container_dimensions.h)
			position = Pos.{ x: base_x, y: base_y }
			$scroll = $scroll.insert(node.id, { ..current, position })
		}
	}
	if wheel.x != 0 {
		match deepest_scroll_target(containers, hovered, XAxis) {
			ScrollTarget(node_id) => {
				data = layout.get_scroll_container_data(node_id)
				current = $scroll.get(node_id).ok_or(default_scroll_state)
				next_x = clamp_scroll_axis(data.overflow.x, current.position.x + wheel.x * 10, data.content_dimensions.w, data.scroll_container_dimensions.w)
				$scroll = $scroll.insert(node_id, { ..current, position: Pos.{ x: next_x, y: current.position.y } })
			}
			NoScrollTarget => {}
		}
	}
	if wheel.y != 0 {
		match deepest_scroll_target(containers, hovered, YAxis) {
			ScrollTarget(node_id) => {
				data = layout.get_scroll_container_data(node_id)
				current = $scroll.get(node_id).ok_or(default_scroll_state)
				next_y = clamp_scroll_axis(data.overflow.y, current.position.y + wheel.y * 10, data.content_dimensions.h, data.scroll_container_dimensions.h)
				$scroll = $scroll.insert(node_id, { ..current, position: Pos.{ x: current.position.x, y: next_y } })
			}
			NoScrollTarget => {}
		}
	}
	Ok($scroll)
}

ScrollCandidate : {
	id : U64,
	scroll_container_dimensions : Size,
	content_dimensions : Size,
	overflow : { x : Element.Overflow, y : Element.Overflow },
	scroll_position : Pos,
}

## Select the deepest hovered container that can scroll on an axis.
deepest_scroll_target : List(ScrollCandidate), List(U64), LayoutTypes.Axis -> [ScrollTarget(U64), NoScrollTarget]
deepest_scroll_target = |containers, hovered, axis| {
	var $target = NoScrollTarget
	for node_id in hovered {
		if $target == NoScrollTarget {
			for data in containers {
				overflow = match axis {
					XAxis => data.overflow.x
					YAxis => data.overflow.y
				}
				if data.id == node_id and scrolls_axis(overflow) {
					$target = ScrollTarget(node_id)
				}
			}
		}
	}
	$target
}

default_box_status : Element.BoxStatus
default_box_status = { hovered: Bool.False, pressed: Bool.False, focused: Bool.False, disabled: Bool.False }

get_box_status : U64, List(U64), U64, Mouse.Snapshot -> Element.BoxStatus
get_box_status = |node_index, prev_hovered, focused, mouse| {
	hovered = prev_hovered.contains(node_index)
	{ hovered, pressed: hovered and mouse.is_button_down(Left), focused: node_index == focused, disabled: Bool.False }
}

## Deepest hovered box that specifies a non-Default cursor, or Default if none do.
hovered_cursor : Layout(payload), List(U64) -> Mouse.Cursor
hovered_cursor = |layout, hovered| {
	var $cursor = Default
	for node_id in hovered {
		if $cursor == Default {
			c = layout.cursor_for(node_id)
			if c != Default {
				$cursor = c
			}
		}
	}
	$cursor
}

handle_events : Layout(payload), EventBindings(msg), Devices.Snapshot, List(U64), U64, Drag.DragState -> Try({ messages : List(msg), hovered : List(U64), focused : U64, drag : Drag.DragState }, Layout.LayoutError)
handle_events = |layout, event_bindings, devices, prev_hovered, prev_focused, prev_drag| {
	mouse = devices.mouse

	root_index = 0
	pointer = mouse.position()
	hovered = layout.hover_path(pointer)?

	# OnPointerEnter/OnPointerLeave/OnHover
	var $msgs = get_pointer_enter_events(event_bindings, prev_hovered, hovered)
	$msgs = $msgs.concat(get_pointer_leave_events(event_bindings, prev_hovered, hovered))
	$msgs = $msgs.concat(get_hover_events(event_bindings, hovered))
	$msgs = $msgs.concat(get_pointer_events(layout, event_bindings, hovered, mouse)?)

	# Targeted pointer button events. OnClick retains its current primary-button
	# press behavior; the explicit phase handlers expose every mouse button.
	if mouse.is_button_pressed(Left) and hovered.len() > 0 {
		node_index = hovered.get(0)?
		$msgs = $msgs.concat(get_click_events(event_bindings, node_index))
	}
	if hovered.len() > 0 {
		node_index = hovered.get(0)?
		$msgs = $msgs.concat(get_pointer_button_events(event_bindings, node_index, mouse))
	}

	focused = if mouse.is_button_pressed(Left) {
		focus_target(event_bindings, hovered, root_index)
	} else {
		prev_focused
	}

	# Key events
	$msgs = $msgs.concat(get_input_events(layout, event_bindings, focused, devices)?)
	$msgs = $msgs.concat(get_key_events(event_bindings, focused, devices))
	$msgs = $msgs.concat(get_text_input_events(event_bindings, focused, devices))

	# Drag gestures
	{ drag, messages: drag_msgs } = Drag.advance(layout, event_bindings, hovered, prev_drag, mouse)?
	$msgs = $msgs.concat(drag_msgs)

	Ok({ messages: $msgs, hovered, focused, drag })
}

## Pick the deepest hovered node that is focusable (aka has key event bindings).
focus_target : EventBindings(msg), List(U64), U64 -> U64
focus_target = |bindings, hovered, root_index| {
	is_focusable = |event| match event {
		OnKeyPressed(_, _) | OnKeyDown(_, _) | OnKeyReleased(_, _) | OnTextInput(_) => Bool.True
		_ => Bool.False
	}
	hovered
		.find_last(
			|node_id|
				bindings
					.get(node_id)
					.ok_or([])
					.fold(Bool.False, |focusable, event| focusable or is_focusable(event)),
		)
		.ok_or(root_index)
}

pointer_event : Layout(payload), U64, Mouse.Snapshot -> Try(Event.PointerEvent, Layout.LayoutError)
pointer_event = |layout, node_id, mouse| {
	Ok({
		position: mouse.position(),
		mouse,
		target: {
			id: node_id,
			bounds: layout.node_bounds(node_id)?,
		},
	})
}

get_pointer_enter_events : EventBindings(msg), List(U64), List(U64) -> List(msg)
get_pointer_enter_events = |bindings, prev_hovered, next_hovered| {
	next_hovered
		.iter()
		.keep_if(|node_index| !prev_hovered.contains(node_index))
		.fold(
			[],
			|msgs, node_index| {
				bindings
					.get(node_index)
					.ok_or([])
					.iter()
					.fold(
						msgs,
						|event_msgs, event| {
							match event {
								OnPointerEnter(msg) => event_msgs.append(msg)
								_ => event_msgs
							}
						},
					)
			},
		)
}

get_pointer_leave_events : EventBindings(msg), List(U64), List(U64) -> List(msg)
get_pointer_leave_events = |bindings, prev_hovered, next_hovered| {
	prev_hovered
		.iter()
		.keep_if(|node_index| !next_hovered.contains(node_index))
		.fold(
			[],
			|msgs, node_index| {
				bindings
					.get(node_index)
					.ok_or([])
					.iter()
					.fold(
						msgs,
						|event_msgs, event| {
							match event {
								OnPointerLeave(msg) => event_msgs.append(msg)
								_ => event_msgs
							}
						},
					)
			},
		)
}

get_hover_events : EventBindings(msg), List(U64) -> List(msg)
get_hover_events = |bindings, hovered| {
	hovered
		.iter()
		.fold(
			[],
			|msgs, node_index| {
				bindings
					.get(node_index)
					.ok_or([])
					.iter()
					.fold(
						msgs,
						|event_msgs, event| {
							match event {
								OnHover(msg) => event_msgs.append(msg)
								_ => event_msgs
							}
						},
					)
			},
		)
}

get_pointer_events : Layout(payload), EventBindings(msg), List(U64), Mouse.Snapshot -> Try(List(msg), Layout.LayoutError)
get_pointer_events = |layout, bindings, hovered, mouse| {
	var $msgs = []
	for node_index in hovered {
		event = pointer_event(layout, node_index, mouse)?
		$msgs = $msgs.concat(
			bindings
				.get(node_index)
				.ok_or([])
				.iter()
				.fold(
					[],
					|event_msgs, binding| {
						match binding {
							OnPointer(callback) => event_msgs.append((Box.unbox(callback))(event))
							_ => event_msgs
						}
					},
				),
		)
	}
	Ok($msgs)
}

get_pointer_button_events : EventBindings(msg), U64, Mouse.Snapshot -> List(msg)
get_pointer_button_events = |bindings, node_index, mouse| {
	bindings
		.get(node_index)
		.ok_or([])
		.iter()
		.fold(
			[],
			|msgs, event| {
				match event {
					OnPointerPressed(button, msg) => if (mouse.is_button_pressed(button)) msgs.append(msg) else msgs
					OnPointerDown(button, msg) => if (mouse.is_button_down(button)) msgs.append(msg) else msgs
					OnPointerReleased(button, msg) => if (mouse.is_button_released(button)) msgs.append(msg) else msgs
					_ => msgs
				}
			},
		)
}

get_click_events : EventBindings(msg), U64 -> List(msg)
get_click_events = |bindings, node_index| {
	bindings
		.get(node_index)
		.ok_or([])
		.iter()
		.fold(
			[],
			|msgs, event| {
				match event {
					OnClick(msg) => msgs.append(msg)
					_ => msgs
				}
			},
		)
}

get_key_events : EventBindings(msg), U64, Devices.Snapshot -> List(msg)
get_key_events = |bindings, focused, devices| {
	bindings
		.get(focused)
		.ok_or([])
		.iter()
		.fold(
			[],
			|msgs, binding| {
				match binding {
					OnKeyPressed(key, msg) => if devices.is_key_pressed(key) {
						msgs.append(msg)
					} else {
						msgs
					}
					OnKeyDown(key, msg) => if devices.is_key_down(key) {
						msgs.append(msg)
					} else {
						msgs
					}
					OnKeyReleased(key, msg) => if devices.is_key_released(key) {
						msgs.append(msg)
					} else {
						msgs
					}
					_ => msgs
				}
			},
		)
}

get_input_events : Layout(payload), EventBindings(msg), U64, Devices.Snapshot -> Try(List(msg), Layout.LayoutError)
get_input_events = |layout, bindings, focused, input| {
	var $messages = []
	for entry in bindings.to_list() {
		(node_id, handlers) = entry
		has_input = handlers.fold(
			Bool.False,
			|found, handler| found or match handler {
				OnInput(_) => True
				_ => False
			},
		)
		if has_input {
			bounds = layout.node_bounds(node_id)?
			context : Event.InputContext
			context = { bounds, focused: node_id == focused }
			$messages = $messages.concat(get_input_events_for_node(handlers, input, context))
		}
	}
	Ok($messages)
}

get_input_events_for_node : List(Event.Handler(msg)), Devices.Snapshot, Event.InputContext -> List(msg)
get_input_events_for_node = |handlers, input, context| {
	handlers.fold(
		[],
		|msgs, handler| match handler {
			OnInput(callback) => msgs.concat((Box.unbox(callback))(input, context))
			_ => msgs
		},
	)
}

get_text_control_keys : Devices.Snapshot -> List(Event.TextControlKey)
get_text_control_keys = |devices| {
	var $control_keys = []
	if devices.is_key_pressed(KeyLeft) {
		$control_keys = $control_keys.append(KeyLeft)
	}
	if devices.is_key_pressed(KeyRight) {
		$control_keys = $control_keys.append(KeyRight)
	}
	if devices.is_key_pressed(KeyHome) {
		$control_keys = $control_keys.append(KeyHome)
	}
	if devices.is_key_pressed(KeyEnd) {
		$control_keys = $control_keys.append(KeyEnd)
	}
	if devices.is_key_pressed(KeyBackspace) {
		$control_keys = $control_keys.append(KeyBackspace)
	}
	if devices.is_key_pressed(KeyDelete) {
		$control_keys = $control_keys.append(KeyDelete)
	}
	$control_keys
}

utf8_to_codepoints : Str -> List(U32)
utf8_to_codepoints = |text| {
	bytes = text.to_utf8()
	len = bytes.len()
	var $i = 0
	var $codepoints = []
	while $i < len {
		b0 = bytes.get($i).ok_or(0).to_u32()
		if b0 < 0x80 {
			$codepoints = $codepoints.append(b0)
			$i = $i + 1
		} else if b0 < 0xE0 and $i + 1 < len {
			b1 = bytes.get($i + 1).ok_or(0).to_u32()
			cp = (b0 - 0xC0) * 64 + (b1 - 0x80)
			$codepoints = $codepoints.append(cp)
			$i = $i + 2
		} else if b0 < 0xF0 and $i + 2 < len {
			b1 = bytes.get($i + 1).ok_or(0).to_u32()
			b2 = bytes.get($i + 2).ok_or(0).to_u32()
			cp = (b0 - 0xE0) * 4096 + (b1 - 0x80) * 64 + (b2 - 0x80)
			$codepoints = $codepoints.append(cp)
			$i = $i + 3
		} else if $i + 3 < len {
			b1 = bytes.get($i + 1).ok_or(0).to_u32()
			b2 = bytes.get($i + 2).ok_or(0).to_u32()
			b3 = bytes.get($i + 3).ok_or(0).to_u32()
			cp = (b0 - 0xF0) * 262144 + (b1 - 0x80) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
			$codepoints = $codepoints.append(cp)
			$i = $i + 4
		} else {
			$i = $i + 1
		}
	}
	$codepoints
}

get_text_input_events : EventBindings(msg), U64, Devices.Snapshot -> List(msg)
get_text_input_events = |bindings, focused, devices| {
	control_keys = get_text_control_keys(devices)
	codepoints = utf8_to_codepoints(devices.text_input)
	if codepoints.is_empty() and control_keys.is_empty() {
		[]
	} else {
		bindings
			.get(focused)
			.ok_or([])
			.iter()
			.fold(
				[],
				|msgs, binding| {
					match binding {
						OnTextInput(callback) => msgs.append((Box.unbox(callback))({ codepoints, keys: control_keys }))
						_ => msgs
					}
				},
			)
	}
}

expect {
	bindings =
		Dict.empty()
			.insert(1, [OnPointerEnter("enter-one")])
			.insert(2, [OnPointerEnter("enter-two")])

	get_pointer_enter_events(bindings, [1], [2, 1]) == ["enter-two"]
}

## Scroll positions clamp at the top and bottom limits.
expect {
	clamp_scroll_axis(Scroll, 15, 140, 60) == 0
		and clamp_scroll_axis(Scroll, -200, 140, 60) == -80
}

## A retained position is clamped upward when content shrinks.
expect {
	clamp_scroll_axis(Scroll, -80, 90, 60) == -30
}

## Scroll overflow stays clamped when content fits and moves when it overflows.
expect {
	scrolls_axis(Scroll)
		and clamp_scroll_axis(Scroll, -20, 60, 60) == 0
		and scrolls_axis(Scroll)
		and clamp_scroll_axis(Scroll, -20, 100, 60) == -20
}

## The deepest hovered scrollable container wins wheel routing.
expect {
	outer = {
		id: 1,
		scroll_container_dimensions: { w: 100, h: 100 },
		content_dimensions: { w: 100, h: 300 },
		overflow: { x: Hidden, y: Scroll },
		scroll_position: { x: 0, y: 0 },
	}
	inner = {
		id: 2,
		scroll_container_dimensions: { w: 80, h: 80 },
		content_dimensions: { w: 80, h: 200 },
		overflow: { x: Hidden, y: Scroll },
		scroll_position: { x: 0, y: 0 },
	}
	deepest_scroll_target([outer, inner], [2, 1], YAxis) == ScrollTarget(2)
}

## Wheel routing selects independently by axis.
expect {
	horizontal = {
		id: 3,
		scroll_container_dimensions: { w: 100, h: 100 },
		content_dimensions: { w: 300, h: 100 },
		overflow: { x: Scroll, y: Hidden },
		scroll_position: { x: 0, y: 0 },
	}
	deepest_scroll_target([horizontal], [3], XAxis) == ScrollTarget(3)
		and deepest_scroll_target([horizontal], [3], YAxis) == NoScrollTarget
}

## Packed key bits are queried directly through Devices.Snapshot.
expect {
	bindings = Dict.empty().insert(
		1,
		[
			OnKeyPressed(KeyA, "pressed"),
			OnKeyDown(KeyA, "down"),
			OnKeyReleased(KeyB, "released"),
		],
	)
	devices = Devices.none.with_key_pressed(KeyA).with_key_released(KeyB)
	get_key_events(bindings, 1, devices) == ["pressed", "down", "released"]
}

## Input handlers receive the frame snapshot and their own resolved bounds.
expect {
	handlers = [
		OnInput(Box.box(|input, context| if (input.is_key_pressed(KeyP)) ["open:${context.bounds.width.to_str()}:${if (context.focused) "focused" else "blurred"}"] else [])),
	]
	input = Devices.none.with_key_pressed(KeyP)
	context : Event.InputContext
	context = { bounds: { x: 0, y: 0, width: 640, height: 480 }, focused: Bool.True }
	get_input_events_for_node(handlers, input, context) == ["open:640:focused"]
		and get_input_events_for_node(handlers, Devices.none, context) == []
}

## Committed text is batched once for the focused text-input handler.
expect {
	bindings = Dict.empty().insert(
		1,
		[OnTextInput(Box.box(|event| event))],
	)
	key_devices = Devices.none.with_key_pressed(KeyLeft).with_key_pressed(KeyBackspace)
	text_devices = Devices.none.with_text_input("é🐦")
	get_text_input_events(bindings, 1, text_devices) == [{ codepoints: [0xE9, 0x1F426], keys: [] }]
		and get_text_input_events(bindings, 1, key_devices) == [{ codepoints: [], keys: [KeyLeft, KeyBackspace] }]
		and get_text_input_events(bindings, 1, Devices.none) == []
		and get_text_input_events(bindings, 2, Devices.none.with_text_input("A")) == []
}

pointer_button_test_mouse : Mouse.Snapshot
pointer_button_test_mouse =
	Devices.none
		.with_mouse_position({ x: 10, y: 20 })
		.with_mouse_delta({ x: 2, y: 3 })
		.with_mouse_button_down(Left)
		.with_mouse_button_pressed(Left)
		.with_mouse_button_released(Right)
		.mouse

## Pointer phase handlers share RocRay's packed mouse-button semantics.
expect {
	bindings = Dict.empty().insert(
		1,
		[
			OnPointerPressed(Left, "left-pressed"),
			OnPointerDown(Left, "left-down"),
			OnPointerReleased(Right, "right-released"),
			OnPointerReleased(Left, "left-released"),
		],
	)
	get_pointer_button_events(bindings, 1, pointer_button_test_mouse) == ["left-pressed", "left-down", "right-released"]
}

expect {
	bindings =
		Dict.empty()
			.insert(1, [OnPointerLeave("leave-one")])
			.insert(2, [OnPointerLeave("leave-two")])

	get_pointer_leave_events(bindings, [2, 1], [1]) == ["leave-two"]
}
