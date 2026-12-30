extends CanvasLayer
class_name UiCameraPanel
## M7 camera HUD (docs/architecture.md §5 "UI"): a CanvasLayer companion to
## ui_time_panel.gd (same pattern — the rig/controller is injected as an
## untyped var BEFORE add_child; the harness reaches the widgets through the
## `_`-prefixed members). Controls:
##
##   - mode toggle    "Free camera" toggle button (unchecked = follow mode);
##                    flips CameraRig.set_mode() and locks the distance
##                    slider (editable=false) while free-roaming (WASD/mouse
##                    has no distance — the value stays code-set only).
##   - distance slider  log10 scale, 0…4 → 1…10 000 render units (1 u =
##                    100 000 km). Dragging re-targets the spring, which glides
##                    the camera out/in smoothly (no snapping).
##   - target readout  "Following Earth — at 100 u" / "riding body (0 u)" /
##                    "parked" / free-camera hint.
##
## Sync discipline (D56): this build fires Range.value_changed AND
## Button.toggled on PROGRAMMATIC sets, so every widget update from a rig
## signal goes through set_value_no_signal()/set_pressed_no_signal() — a
## plain assignment would re-enter the handler and fight the rig.
##
## The slider cannot express distance 0 (the focus-snap "ride the body" state
## — log10 0 is undefined); it parks at 0 (= 1 u) while the readout says
## "riding body". Any drag restores a real distance.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const CameraRigScript := preload("res://scripts/camera_rig.gd")

const LN10 := 2.3025850929933682 # log10(x) = ln(x) / LN10 (no log10 builtin)
const SLIDER_MAX := 4.0 # 10^4 = 10 000 u — the rig's MAX_FOLLOW_DISTANCE

## Set by the owner (SolarSystem3D) BEFORE add_child — _ready() builds against it.
var rig # untyped: dynamic dispatch (CameraRig instance)

var _root: VBoxContainer
var _mode_button: Button
var _distance_slider: HSlider
var _target_label: Label

func _ready() -> void:
	if rig == null:
		print("UiCameraPanel: no rig attached — panel not built")
		return
	_build()
	# Pin to the viewport's BOTTOM-LEFT corner (the time panel owns the top-left).
	# anchor_top/bottom = 1 anchors both edges to the viewport bottom: offset_bottom
	# 0 puts the bottom edge flush with it, and offset_top -150 lifts the top edge
	# to viewport_height - 150 (the panel's height). anchor_left/right stay 0, so
	# the width remains content-driven. Because these are anchors — not a one-shot
	# `position` computed from the startup viewport height — the panel re-resolves
	# to the corner on every resize (probe-verified: probes/anchor_probe.gd).
	_root.anchor_top = 1.0
	_root.anchor_bottom = 1.0
	_root.offset_left = 16.0
	_root.offset_top = -150.0
	_root.offset_bottom = 0.0
	_sync_from_rig()
	rig.mode_changed.connect(_on_mode_changed)
	rig.follow_changed.connect(_on_follow_changed)

func _build() -> void:
	_root = VBoxContainer.new()
	_root.name = "CameraControls"
	add_child(_root)

	_mode_button = Button.new()
	_mode_button.name = "ModeButton"
	_mode_button.text = "Free camera"
	_mode_button.toggle_mode = true
	# toggled(toggled_on) carries the new state (BaseButton docs).
	_mode_button.toggled.connect(_on_mode_toggled)
	_root.add_child(_mode_button)

	_distance_slider = HSlider.new()
	_distance_slider.name = "DistanceSlider"
	_distance_slider.min_value = 0.0
	_distance_slider.max_value = SLIDER_MAX
	_distance_slider.step = 0.01
	_distance_slider.custom_minimum_size = Vector2(240.0, 20.0)
	_distance_slider.value_changed.connect(_on_distance_changed)
	_root.add_child(_distance_slider)

	_target_label = Label.new()
	_target_label.name = "TargetLabel"
	_root.add_child(_target_label)

## --- signal handlers -------------------------------------------------------------

func _on_mode_toggled(on: bool) -> void:
	var m: String = CameraRigScript.MODE_FREE if on else CameraRigScript.MODE_FOLLOW
	rig.set_mode(m) # rig is untyped -> dynamic dispatch; := cannot infer

func _on_mode_changed(new_mode: String) -> void:
	# The button already shows the user's click; sync only the dependent
	# widgets (no-signal setter: .pressed = would re-enter _on_mode_toggled).
	var free := new_mode == CameraRigScript.MODE_FREE
	_mode_button.set_pressed_no_signal(free)
	# HSlider has no `disabled` in this build (probe-verified — Control lacks
	# it; only BaseButton does). Slider.editable is the Range-family switch:
	# false = user cannot drag, code can still set the value.
	_distance_slider.editable = not free
	_sync_target_label()

func _on_distance_changed(value: float) -> void:
	rig.set_follow_distance(pow(10.0, value)) # 1…10 000 u; rig clamps (defence)

func _on_follow_changed(_id: int, distance: float) -> void:
	# no-signal: value_changed fires on programmatic sets in this build (D56).
	_distance_slider.set_value_no_signal(clampf(log(maxf(distance, 1.0)) / LN10, 0.0, SLIDER_MAX))
	_sync_target_label()

func _sync_from_rig() -> void:
	_mode_button.set_pressed_no_signal(rig.mode == CameraRigScript.MODE_FREE)
	_distance_slider.editable = rig.mode != CameraRigScript.MODE_FREE
	_distance_slider.set_value_no_signal(clampf(log(maxf(float(rig.follow_distance), 1.0)) / LN10, 0.0, SLIDER_MAX))
	_sync_target_label()

func _sync_target_label() -> void:
	if rig.mode == CameraRigScript.MODE_FREE:
		_target_label.text = "Free camera — WASD + mouse (ESC returns to follow)"
		return
	if int(rig.follow_id) == int(CameraRigScript.NO_FOLLOW_TARGET):
		_target_label.text = "Follow camera — parked (no target)"
		return
	var d := float(rig.follow_distance)
	var dist_str := "riding body (0 u)" if d < 1.0 else "at %s u" % str(d)
	_target_label.text = "Following %s — %s" % [Mock.body_name(int(rig.follow_id)), dist_str]
