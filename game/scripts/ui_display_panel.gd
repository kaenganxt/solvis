extends CanvasLayer
class_name UiDisplayPanel
## M10 display-options HUD (D83; docs/architecture.md §5 "UI" — the "size /
## label / orbit display options" sketch item): a CanvasLayer companion to
## ui_time_panel.gd / ui_camera_panel.gd / ui_object_panel.gd — same pattern
## (the scene is injected as an untyped var BEFORE add_child; the harness
## reaches the widgets through the `_`-prefixed members). Three sections:
##
##   - size    HSlider 1–200 (step 1): the TOTAL size factor on the rendered
##             body radii (scene.set_size_multiplier — D90: 1x = true
##             real-world size, 50x = the opening default, 200x = the
##             ceiling). The scene's factor-scaled visibility floor and MAX
##             radius clamps stay in force, so tiny bodies never vanish and
##             the Sun never dwarfs the inner orbits at any setting.
##   - labels  CheckBox, default ON: shows/hides every body label
##             (scene.set_labels_visible), composed with the per-layer
##             visibility the object panel owns.
##   - orbits  CheckBox, default ON: shows/hides every orbit line
##             (scene.set_orbits_visible), likewise composed with layer
##             visibility.
##
## Anchor discipline (D78): anchored rects, not one-shot `position` — the
## top-right corner is the only free one (time owns top-left, camera
## bottom-left, object bottom-right). A TOP-anchored container's top edge
## stays pinned and it grows downward with content, so no re-pin loop is
## needed here (that was the bottom-anchored trap, probes/anchor_probe.gd).
##
## Sync discipline (D56/D67): the slider value and both checkboxes are
## pinned to their defaults BEFORE their signals are connected — in this
## build value_changed/toggled DO fire on programmatic sets, so a pinned-
## first build keeps the opening frame signal-free and the widgets the
## source of truth afterwards (nothing writes back into them).

## Set by the owner (SolarSystem3D) BEFORE add_child — _ready() builds against it.
var scene # untyped: dynamic dispatch (SolarSystem3D instance)

## Fixed panel rect: ~224px wide (slider + checkboxes fit), 150px tall
## (three rows + margins). The top edge pins at 16px below the viewport top.
const PANEL_WIDTH := 224.0
const PANEL_HEIGHT := 150.0
const MARGIN := 16.0

## Size-factor slider bounds (D90: the value IS the total factor — 1x = true
## real-world size, 50x = the opening default, 200x = the old effective
## ceiling 50×4.0). The scene clamps the RESULT radius between its
## factor-scaled visibility floor and MAX_RADIUS_UNITS regardless.
const SIZE_MIN := 1.0
const SIZE_MAX := 200.0
const SIZE_STEP := 1.0
const SIZE_DEFAULT := 50.0

var _root: VBoxContainer
var _size_slider: HSlider
var _size_label: Label
var _labels_check: CheckBox
var _orbits_check: CheckBox

func _ready() -> void:
	if scene == null:
		print("UiDisplayPanel: no scene attached — panel not built")
		return
	_build()
	# Top-right anchored rect (D78): left edge at viewport_width - PANEL_WIDTH,
	# right edge MARGIN in, top edge MARGIN down, height PANEL_HEIGHT.
	_root.anchor_left = 1.0
	_root.anchor_right = 1.0
	_root.anchor_top = 0.0
	_root.anchor_bottom = 0.0
	_root.offset_left = -PANEL_WIDTH
	_root.offset_right = -MARGIN
	_root.offset_top = MARGIN
	_root.offset_bottom = MARGIN + PANEL_HEIGHT
	_sync_widgets()

func _build() -> void:
	_root = VBoxContainer.new()
	_root.name = "DisplayControls"
	add_child(_root)

	# --- size factor (D90: the value IS the total factor) ----------------------
	_size_slider = HSlider.new()
	_size_slider.name = "SizeSlider"
	_size_slider.min_value = SIZE_MIN
	_size_slider.max_value = SIZE_MAX
	_size_slider.step = SIZE_STEP
	_size_slider.value = SIZE_DEFAULT
	_root.add_child(_size_slider)

	_size_label = Label.new()
	_size_label.name = "SizeLabel"
	# %.0f is in this build's safe format family (AGENTS.md §4: %e/.3e are
	# parse errors; %f-variants and %d/%s are fine). The slider steps by 1,
	# so whole-number factors read cleanly.
	_size_label.text = "Body size ×%.0f" % SIZE_DEFAULT
	_root.add_child(_size_label)

	# --- label / orbit toggles -------------------------------------------------
	# CheckBox: toggle_mode defaults true but button_pressed starts FALSE
	# (D67) — pin ON (the M5/M7/M8 visual baseline) BEFORE connecting.
	_labels_check = CheckBox.new()
	_labels_check.name = "LabelsCheck"
	_labels_check.text = "Body labels"
	_labels_check.button_pressed = true
	_root.add_child(_labels_check)

	_orbits_check = CheckBox.new()
	_orbits_check.name = "OrbitsCheck"
	_orbits_check.text = "Orbit lines"
	_orbits_check.button_pressed = true
	_root.add_child(_orbits_check)

## Push the pinned defaults into the scene and wire the signals — called
## after _build() so the widget states exist before anything listens.
func _sync_widgets() -> void:
	scene.set_size_multiplier(_size_slider.value)
	scene.set_labels_visible(_labels_check.button_pressed)
	scene.set_orbits_visible(_orbits_check.button_pressed)
	# Connect AFTER pinning: value_changed/toggled fire on programmatic sets
	# in this build (D56), so a post-pin connect keeps startup silent.
	_size_slider.value_changed.connect(_on_size_changed)
	_labels_check.toggled.connect(_on_labels_toggled)
	_orbits_check.toggled.connect(_on_orbits_toggled)

# --- handlers -------------------------------------------------------------------

func _on_size_changed(value: float) -> void:
	scene.set_size_multiplier(value)
	_size_label.text = "Body size ×%.0f" % value

func _on_labels_toggled(on: bool) -> void:
	scene.set_labels_visible(on)

func _on_orbits_toggled(on: bool) -> void:
	scene.set_orbits_visible(on)