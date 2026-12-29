extends CanvasLayer
class_name UiTimePanel
## M6 time-control UI (PLAN.md §7 "UI panels: time controls"): a HUD CanvasLayer
## (default layer 1 — drawn above the 3D scene) driving the TimeController:
##
##   - date readout      "YYYY-MM-DD HH:MM:SS UT" (updated on every time change)
##   - Play/Pause        toggle button (text flips with controller state)
##   - speed presets     OptionButton 1× … 10⁷× (PLAN.md §7 ladder)
##   - Realtime toggle   wall-clock mode (D54: UTC ≈ TDB); disables speed/pause
##   - date picker       LineEdit "YYYY-MM-DD" + Go (Enter also submits),
##                       range-validated here — time.rs itself does not validate
##                       month/day ranges, the UI does for UX
##   - "Now" button      one-shot jump to the wall clock
##   - timeline slider   1960 → 2035 (D2 window), day-granular scrub; synced
##                       from the clock with set_value_no_signal() because this
##                       build's Range.value_changed ALSO fires on programmatic
##                       sets (docs-verified) — a plain `value =` would loop.
##
## All cross-script references go through preloads + untyped vars/dynamic calls
## (the global-script-class cache is empty for headless runs — same pattern as
## solar_system.gd's Mock preload). The harness reaches the controls through
## the `_`-prefixed member vars, like m5_check does with scene internals.

const TimeControllerScript := preload("res://scripts/time_controller.gd")

## Speed preset labels, index-aligned with TimeController.SPEED_PRESETS.
const SPEED_LABELS := ["1x", "10x", "100x", "1Kx", "10Kx", "100Kx", "1Mx", "10Mx"]

## Set by the owner (SolarSystem3D) BEFORE add_child — _ready() builds against it.
var controller # untyped: dynamic dispatch (TimeController instance)

var _root: VBoxContainer
var _date_label: Label
var _play_button: Button
var _speed_button: OptionButton
var _realtime_button: Button
var _date_edit: LineEdit
var _go_button: Button
var _now_button: Button
var _timeline: HSlider
var _status_label: Label
var _min_jd := 0.0
var _max_jd := 0.0

func _ready() -> void:
	if controller == null:
		print("UiTimePanel: no controller attached — panel not built")
		return
	_build()
	# Initialize the readout/slider against the current instant (the controller
	# is paused at J2000 by default, so nothing else will announce it yet).
	_on_time_changed(controller.current_jd())

func _build() -> void:
	_min_jd = controller.window_bounds()[0]
	_max_jd = controller.window_bounds()[1]

	_root = VBoxContainer.new()
	_root.name = "TimeControls"
	add_child(_root)
	# Pin to the viewport's TOP-LEFT corner. The default anchors (0,0,0,0) make
	# the offsets relative to the viewport's top-left, so the 16px margin is
	# preserved on resize: an anchored Control re-resolves its rect whenever the
	# viewport changes (probe-verified — probes/anchor_probe.gd: for a Control
	# parented to a CanvasLayer the parent area IS the viewport). A one-shot
	# `position` would instead freeze the panel at its startup coordinates and
	# let it drift when the window is resized.
	_root.offset_left = 16.0
	_root.offset_top = 16.0

	# 1. Sim-time readout.
	_date_label = Label.new()
	_date_label.name = "DateLabel"
	_root.add_child(_date_label)

	# 2. Playback row: play/pause + speed presets + realtime toggle.
	var row := HBoxContainer.new()
	row.name = "ControlsRow"
	_root.add_child(row)

	_play_button = Button.new()
	_play_button.name = "PlayButton"
	# Text reflects the controller's state (paused at build -> "Play").
	_play_button.text = "Pause" if not controller.is_paused() else "Play"
	_play_button.pressed.connect(_on_play_pressed)
	row.add_child(_play_button)

	_speed_button = OptionButton.new()
	_speed_button.name = "SpeedButton"
	for label in SPEED_LABELS:
		_speed_button.add_item(label)
	# item_selected passes the item INDEX in 4.8 (docs-verified — not an id).
	_speed_button.item_selected.connect(_on_speed_selected)
	row.add_child(_speed_button)

	_realtime_button = Button.new()
	_realtime_button.name = "RealtimeButton"
	_realtime_button.text = "Realtime"
	_realtime_button.toggle_mode = true
	# toggled(toggled_on) is the state-carrying signal for toggle_mode buttons
	# (BaseButton docs; `pressed` alone does not tell us the new state).
	_realtime_button.toggled.connect(_on_realtime_toggled)
	row.add_child(_realtime_button)

	# 3. Date-picker row: LineEdit + Go + Now.
	var drow := HBoxContainer.new()
	drow.name = "DateRow"
	_root.add_child(drow)

	_date_edit = LineEdit.new()
	_date_edit.name = "DateEdit"
	_date_edit.placeholder_text = "YYYY-MM-DD"
	# Wide enough for the full placeholder + a typed date (smoke-test frames
	# showed the default width truncating it to "YYYY-M...").
	_date_edit.custom_minimum_size = Vector2(120.0, 0.0)
	# Enter in the LineEdit submits — same handler as the Go button.
	_date_edit.text_submitted.connect(_on_date_text_applied)
	drow.add_child(_date_edit)

	_go_button = Button.new()
	_go_button.name = "GoButton"
	_go_button.text = "Go"
	_go_button.pressed.connect(_on_date_text_applied)
	drow.add_child(_go_button)

	_now_button = Button.new()
	_now_button.name = "NowButton"
	_now_button.text = "Now"
	_now_button.pressed.connect(_on_now_pressed)
	drow.add_child(_now_button)

	# 4. Timeline slider: day-granular scrub across the D2 window. Width needs
	# an explicit floor — a bare HSlider's minimum width is tiny.
	_timeline = HSlider.new()
	_timeline.name = "Timeline"
	_timeline.min_value = 0.0
	_timeline.max_value = _max_jd - _min_jd
	_timeline.step = 1.0
	_timeline.custom_minimum_size = Vector2(420.0, 20.0)
	_timeline.value_changed.connect(_on_timeline_changed)
	_root.add_child(_timeline)

	# 5. Status line (date errors only; hidden until something goes wrong).
	_status_label = Label.new()
	_status_label.name = "StatusLabel"
	_status_label.visible = false
	_root.add_child(_status_label)

	# The clock is the panel's single upstream: every instant change (play,
	# scrub, realtime, jump) refreshes the readout + slider.
	controller.time_changed.connect(_on_time_changed)

# --- signal handlers -----------------------------------------------------------

func _on_play_pressed() -> void:
	var playing: bool = controller.toggle_paused() # controller is untyped -> Variant; `:=` cannot infer
	_play_button.text = "Pause" if playing else "Play"

func _on_speed_selected(index: int) -> void:
	if index < 0 or index >= TimeControllerScript.SPEED_PRESETS.size():
		return
	controller.set_speed(float(TimeControllerScript.SPEED_PRESETS[index]))

func _on_realtime_toggled(on: bool) -> void:
	if on:
		controller.enter_realtime()
		# Speed and pause are meaningless while tracking the wall clock.
		_speed_button.disabled = true
		_play_button.disabled = true
	else:
		controller.exit_realtime()
		_speed_button.disabled = false
		_play_button.disabled = false

func _on_date_text_applied(_text: String = "") -> void:
	# Reached both from the Go button (no argument) and LineEdit.text_submitted
	# (carries the new text) — the handler re-reads the field either way.
	var text := String(_date_edit.text).strip_edges() # String(): _date_edit is untyped (Variant); 4.8 has strip_edges(), not strip()
	var jd = controller.date_to_jd(text) # controller is untyped -> dynamic dispatch; `:=` cannot infer through it
	if jd < 0.0:
		_show_status("Invalid date '%s' — expected YYYY-MM-DD" % text)
		return
	# time.rs does not validate month/day RANGES (backend parity); the UI does,
	# so "2000-13-40" or Feb 30 is rejected here rather than silently mapped.
	var parts := text.split("-")
	var y := int(parts[0])
	var m := int(parts[1])
	var d := int(parts[2])
	if not _valid_ymd(y, m, d):
		_show_status("No such date '%s'" % text)
		return
	controller.set_jd(jd)
	_status_label.visible = false

func _on_now_pressed() -> void:
	controller.jump_to_now()
	_status_label.visible = false

func _on_timeline_changed(value: float) -> void:
	controller.set_jd(_min_jd + value)

func _on_time_changed(jd: float) -> void:
	_date_label.text = controller.format_datetime(jd) + " UT"
	# set_value_no_signal: Range.value_changed ALSO fires on programmatic sets
	# in this build (docs-verified) — a plain assignment here would re-enter
	# _on_timeline_changed and fight the clock.
	_timeline.set_value_no_signal(clampf(jd - _min_jd, 0.0, _max_jd - _min_jd))

# --- helpers ---------------------------------------------------------------------

func _show_status(msg: String) -> void:
	_status_label.text = msg
	_status_label.visible = true

## Gregorian calendar validity (leap years included) — UI-layer UX check on
## top of the backend-parity parse (see _on_date_text_applied).
static func _valid_ymd(y: int, m: int, d: int) -> bool:
	if y < 1 or m < 1 or m > 12 or d < 1 or d > 31:
		return false
	var leap := (y % 4 == 0 and y % 100 != 0) or y % 400 == 0
	var dim := [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
	if leap:
		dim[1] = 29
	return d <= int(dim[m - 1])
