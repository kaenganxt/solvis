extends Node3D
class_name CameraRig
## M7 camera rig (docs/architecture.md §5 "Cameras"): owns the scene's cameras and drives
## the camera-relative rendering anchor from `SolarSystem3D`.
##
## Two camera *modes* (one node each, from CameraRig.tscn):
##   - FollowCamera ("Camera"): rides a catalog body. The camera springs
##     smoothly toward `body_pos + view_dir * distance` (critically damped,
##     semi-implicit Euler — no overshoot when the distance slider jumps), so
##     it tracks bodies that move with the sim clock. Switching bodies with
##     `animated` runs a smoothstep focus *transition* (TRANSITION_SECS) from
##     the current viewpoint; the spring takes over when it lands.
##   - FreeCamera ("FreeCamera"): first-person FLIGHT camera built on the
##     SCENE's ecliptic frame — the solar system's plane is the scene X–Y
##     plane (z = out-of-plane), so "up" = scene +Z (NOT Godot's +Y, which
##     lies IN the ecliptic here — the old +Y rig is the tilt the users
##     reported). Mouse yaw spins about the ecliptic normal, pitch tilts
##     toward it, and WASD flies along the view direction in full 3D —
##     pitched up, W climbs out of the ecliptic (flight camera, not a
##     floor-walk). ESC hands control back to follow mode.
##
## Scene coupling (one-way, both directions):
##   - rig → scene: `camera_moved(pos)` fires whenever the active camera's
##     position actually changes; SolarSystem3D re-anchors the camera-relative
##     scheme (UniverseRoot, body local positions, orbit-line offsets).
##   - scene → rig: `bind_body_provider(Callable)` injects an `(id) -> Vector3`
##     body-position lookup (SolarSystem3D passes its `_state_units`); the rig
##     pulls fresh positions every frame, so it never needs to know about
##     ephemeris/time. The harness binds a fake provider.
##
## Probes behind the numbers (game/probes history; AGENTS.md §3 W3):
##   - The scene's ecliptic IS the scene X–Y plane (mock orbits live in it;
##     z = out-of-plane), while Godot's up convention is +Y — a direction IN
##     that plane. Using Vector3.UP for camera aim/orientation tilts every
##     view; all camera orientation here uses ECLIPTIC_UP (scene +Z) instead.
##   - `Node3D.look_at` FAILS when position == target or the direction is
##     parallel to up — every aim is guarded (_aim_at_body).
##   - `Input.mouse_mode` is a no-op under the headless dummy display server
##     (setter reads back VISIBLE) — capture state is not assertable there;
##     the logic still sets it for real X11/editor runs.

const MODE_FOLLOW := "follow"
const MODE_FREE := "free"

## Parked-state sentinel for `follow_id`: compared with ==/!=, NEVER < 0 —
## catalog ids can be negative (mock Voyager 1 = -31), and the old `< 0`
## checks treated that as "parked": the spring never tracked the body and
## the HUD read "no target" (user-reported).
const NO_FOLLOW_TARGET := -1

## Follow-distance range (units; 1 u = 100 000 km). The UI slider spans
## 1…10 000 u on a log10 scale; focus snaps ride at distance 0.
const MIN_FOLLOW_DISTANCE := 0.0
const MAX_FOLLOW_DISTANCE := 10000.0
const DEFAULT_FOLLOW_DISTANCE := 100.0

## Spring: critically damped, omega = 8 rad/s. Settles a 100-unit jump in
## ~0.5 s; semi-implicit Euler stays stable for dt ≤ 2/omega (the _process
## dt is clamped to 1/30 s, so frame hitches cannot destabilise it).
const SPRING_OMEGA := 8.0
const DT_CLAMP := 1.0 / 30.0

## Animated focus transitions: smoothstep ease over TRANSITION_SECS.
const TRANSITION_SECS := 0.8

## Free camera: base speed 60 u/s (Shift ×10 → 600 u/s crosses an AU in ~10 s),
## mouse look 0.0025 rad/px, pitch clamped to ±89° (look_at-style gimbal guard).
## Movement is full 3D flight: WASD follows the view direction, pitched up or
## down — no floor projection (D72).
const FREE_MOVE_SPEED := 60.0
const FREE_SHIFT_MULT := 10.0
const MOUSE_LOOK_SENSITIVITY := 0.0025
const MAX_PITCH := deg_to_rad(89.0)

## The ecliptic frame: the scene's orbital plane IS the scene X–Y plane, so
## the "floor" normal is scene +Z — while Godot's up convention (+Y) is a
## direction IN that plane. Every camera orientation therefore uses
## ECLIPTIC_UP as its up reference, never Vector3.UP.
const ECLIPTIC_UP := Vector3(0.0, 0.0, 1.0)

## Follow cameras hold a CONSTANT elevation above the ecliptic floor (the
## "same viewing angle" the users asked for): every follow session's view
## direction is snapped to this elevation, azimuth preserved.
const FOLLOW_ELEVATION_DEG := 35.0

## View direction used when the camera sits exactly on the body (focus snap
## before any zoom): a flat ecliptic azimuth echoing the scene's opening
## framing, snapped up to FOLLOW_ELEVATION_DEG. Pre-normalized literal —
## `.normalized()` is NOT a constant expression in this build (parse error,
## probe-verified): (0.35, 0.25, 0)/|(0.35, 0.25, 0)| = (0.8137, 0.5813, 0)
## rotated up by 35°: (cos35°·0.8137, cos35°·0.5813, sin35°).
const DEFAULT_VIEW_DIR := Vector3(0.6666, 0.4762, 0.5736)

## Fired whenever the active camera's position changes (suppressed while the
## camera is parked). SolarSystem3D connects this to its re-anchor step.
signal camera_moved(pos: Vector3)
## Fired on mode switch (follow ↔ free) and on follow-state changes
## (target/distance), so the camera HUD can sync.
signal mode_changed(new_mode: String)
signal follow_changed(id: int, distance: float)
## Fired when mouse look changes the free camera's ORIENTATION (yaw/pitch)
## without moving it — SolarSystem3D connects this to its label re-placement:
## the labels ride screen-up of the camera basis, and `camera_moved`'s
## position guard never fires for a pure rotation (user report 2026-12-30:
## mouse look left the planet labels stuck while WASD moved them).
signal camera_rotated()

var mode := MODE_FOLLOW
var follow_id := NO_FOLLOW_TARGET # parked (no body tracked)
var follow_distance := DEFAULT_FOLLOW_DISTANCE

var _camera: Camera3D # the follow camera ("Camera" in CameraRig.tscn)
var _free_camera: Camera3D
var _body_provider := Callable() # injected (id: int) -> Vector3 (units)
var _offset_dir := DEFAULT_VIEW_DIR # fixed per follow session: body → camera
var _spring_pos := Vector3.ZERO
var _spring_vel := Vector3.ZERO
var _transition_active := false
var _transition_t := 0.0
var _transition_from := Vector3.ZERO
var _transition_id := -1
var _yaw := 0.0
var _pitch := 0.0
var _last_announced := Vector3.ZERO

func _ready() -> void:
	_camera = get_node("Camera")
	_free_camera = get_node("FreeCamera")
	# Opening state: follow camera is the viewport's current camera; nothing is
	# tracked yet (SolarSystem3D parks the camera on the opening framing).
	_camera.current = true
	_free_camera.current = false
	_spring_pos = _camera.position
	_last_announced = _camera.position

## Inject the body-position lookup: `(id: int) -> Vector3` in render units.
## SolarSystem3D passes Callable(self, "_state_units"); m7_check binds a fake.
func bind_body_provider(provider: Callable) -> void:
	_body_provider = provider

func body_position(id: int) -> Vector3:
	if not _body_provider.is_valid():
		print("CameraRig: no body provider bound — body_position(%d) returns ZERO" % id)
		return Vector3.ZERO
	var p = _body_provider.call(id) # untyped: dynamic dispatch; := cannot infer
	return Vector3(p.x, p.y, p.z)

func active_camera() -> Camera3D:
	return _camera if mode == MODE_FOLLOW else _free_camera

## --- mode switching ------------------------------------------------------------

func set_mode(new_mode: String) -> void:
	if new_mode != MODE_FOLLOW and new_mode != MODE_FREE:
		print("CameraRig: unknown mode '%s' — ignored" % new_mode)
		return
	if new_mode == mode:
		return
	var previous := active_camera() # the camera the viewport renders *now*
	mode = new_mode
	_transition_active = false # a half-finished transition dies with the switch
	if mode == MODE_FREE:
		# Continuity: the free camera inherits the previous camera's spot and
		# orientation, so the view does not jump when modes flip. The old
		# +Y-based get_euler decomposition tilted the view (Godot's up is IN
		# the ecliptic here); instead extract the forward axis and re-express
		# it as ecliptic yaw (about the +Z normal) + pitch (toward +Z).
		var fwd: Vector3 = previous.basis * Vector3(0.0, 0.0, -1.0)
		_yaw = atan2(fwd.y, fwd.x)
		_pitch = clampf(asin(clampf(fwd.z, -1.0, 1.0)), -MAX_PITCH, MAX_PITCH)
		_free_camera.position = previous.position
		_free_camera.basis = _free_basis()
		_free_camera.current = true
		_camera.current = false
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED # no-op headless (probe-verified)
	else:
		# Back to follow: resume from wherever free-roam left the camera and
		# re-derive the view direction from there (the spring does the glide).
		_camera.position = _free_camera.position
		_spring_pos = _camera.position
		_spring_vel = Vector3.ZERO
		_camera.current = true
		_free_camera.current = false
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		if follow_id != NO_FOLLOW_TARGET:
			_offset_dir = _view_direction_from(_camera.position, body_position(follow_id))
		_announce()
	mode_changed.emit(mode)

## --- follow mode -----------------------------------------------------------------

## Point the camera at body `id` (guarded: look_at fails on position == target
## or a direction parallel to up — both happen at distance 0 / straight above).
## "Up" is the ECLIPTIC normal (scene +Z), never Godot's +Y: with +Y as up the
## camera basis tilts against the orbital plane (the reported tilt bug).
func _aim_at_body(id: int) -> void:
	var body := body_position(id)
	var dir := body - active_camera().position
	if dir.length() < 1e-3:
		return # camera rides the body: keep the current orientation
	if absf(dir.normalized().dot(ECLIPTIC_UP)) > 0.999:
		return # parallel to the ecliptic normal: look_at would spin arbitrarily
	active_camera().look_at(body, ECLIPTIC_UP)

## View direction body → camera for a new follow session: approach from
## wherever the camera currently is, but ALWAYS snapped to the constant
## FOLLOW_ELEVATION_DEG above the ecliptic floor (azimuth preserved) — every
## follow session views bodies at the same angle. Falls back to
## DEFAULT_VIEW_DIR (already elevation-snapped) on a degenerate difference.
func _view_direction_from(from: Vector3, to: Vector3) -> Vector3:
	var d := from - to
	if d.length() < 1e-3 or not is_finite(d.x) or not is_finite(d.y) or not is_finite(d.z):
		return DEFAULT_VIEW_DIR
	return _snap_to_follow_elevation(d.normalized())

## Re-elevate a unit direction to FOLLOW_ELEVATION_DEG over the ecliptic
## (X–Y) plane, keeping its azimuth about the +Z normal. A direction straight
## along the normal has no azimuth; atan2(0, 0) = 0 pins it to +X (guarded,
## never NaN).
func _snap_to_follow_elevation(dir: Vector3) -> Vector3:
	var az := atan2(dir.y, dir.x)
	var el := deg_to_rad(FOLLOW_ELEVATION_DEG)
	return Vector3(cos(el) * cos(az), cos(el) * sin(az), sin(el))

## Follow `id` at `distance` units. `animated` runs the smoothstep transition
## (only meaningful with distance > 0 — a snap to distance 0 *is* the focus
## landing). Distance is clamped to [0, MAX_FOLLOW_DISTANCE]; 0 means the
## camera rides the body (kept for the slider's lower edge and the harnesses —
## scene focus_body() lands at a size-appropriate distance instead). The view
## direction is elevation-snapped to FOLLOW_ELEVATION_DEG over the ecliptic.
func follow_body(id: int, distance: float, animated: bool) -> void:
	# Focusing is a follow-mode operation: if free-roam has the viewport, hand
	# it back to the follow camera first (which resumes from its spot).
	if mode != MODE_FOLLOW:
		set_mode(MODE_FOLLOW)
	follow_id = id
	follow_distance = clampf(distance, MIN_FOLLOW_DISTANCE, MAX_FOLLOW_DISTANCE)
	var body := body_position(id)
	_offset_dir = _view_direction_from(active_camera().position, body)
	var target := body + _offset_dir * follow_distance
	if animated and follow_distance > 1e-6:
		_transition_active = true
		_transition_t = 0.0
		_transition_from = active_camera().position
		_transition_id = id
	else:
		_transition_active = false
		_camera.position = target
		_spring_pos = target
		_spring_vel = Vector3.ZERO
		_aim_at_body(id)
	_announce()
	follow_changed.emit(follow_id, follow_distance)

## Distance slider entry point (UI-facing; the slider itself enforces the
## 1…10 000 u log range — this clamp is defence in depth).
func set_follow_distance(distance: float) -> void:
	follow_distance = clampf(distance, MIN_FOLLOW_DISTANCE, MAX_FOLLOW_DISTANCE)
	_announce()
	follow_changed.emit(follow_id, follow_distance)

## Park the camera at `pos` (no body tracked, spring idle). This is what
## SolarSystem3D._set_camera_position_units drives — the external-placement
## hook the harnesses and the scene's opening framing use.
func snap_camera_to(pos: Vector3) -> void:
	# Parking is a follow-mode operation (the viewport renders the follow camera).
	if mode != MODE_FOLLOW:
		set_mode(MODE_FOLLOW)
	_transition_active = false
	follow_id = NO_FOLLOW_TARGET
	_camera.position = pos
	_spring_pos = pos
	_spring_vel = Vector3.ZERO
	_announce()

## One spring tick toward the follow target (deterministic step for the
## harness; _process drives it at frame delta).
func step_follow(dt: float) -> void:
	if follow_id == NO_FOLLOW_TARGET or _transition_active:
		return
	var target := body_position(follow_id) + _offset_dir * follow_distance
	var accel := SPRING_OMEGA * SPRING_OMEGA * (target - _spring_pos) - 2.0 * SPRING_OMEGA * _spring_vel
	_spring_vel += accel * dt
	_spring_pos += _spring_vel * dt
	_camera.position = _spring_pos
	_aim_at_body(follow_id)
	_announce()

## One transition tick: smoothstep-interpolate from the launch point toward
## the (moving) follow target; on completion hand the camera to the spring.
func step_transition(dt: float) -> void:
	if not _transition_active:
		return
	_transition_t += dt
	var u := clampf(_transition_t / TRANSITION_SECS, 0.0, 1.0)
	var ease := u * u * (3.0 - 2.0 * u) # smoothstep
	var target := body_position(_transition_id) + _offset_dir * follow_distance
	_camera.position = _transition_from.lerp(target, ease)
	_aim_at_body(_transition_id)
	_announce()
	if u >= 1.0:
		_transition_active = false
		_spring_pos = _camera.position
		_spring_vel = Vector3.ZERO

## --- free camera -------------------------------------------------------------------

## Mouse-look delta in pixels (screen y grows downward; yaw positive spins the
## forward axis counter-clockwise about the ecliptic normal — dragging right
## (screen +x) therefore DEcreases yaw, same sign convention as the old rig).
func apply_look(dx: float, dy: float) -> void:
	var prev_yaw := _yaw
	var prev_pitch := _pitch
	_yaw -= dx * MOUSE_LOOK_SENSITIVITY
	_pitch = clampf(_pitch - dy * MOUSE_LOOK_SENSITIVITY, -MAX_PITCH, MAX_PITCH)
	_free_camera.basis = _free_basis()
	if _yaw != prev_yaw or _pitch != prev_pitch:
		camera_rotated.emit() # orientation changed without position (D90)

## The free camera's basis in the ecliptic frame: yaw about scene +Z, pitch
## toward scene +Z. Hand-derived orthonormal right-handed basis (the camera
## looks along local -Z, up along +Y, right along +X):
##   fwd   = (cos p·cos y, cos p·sin y, sin p)
##   up    = (-sin p·cos y, -sin p·sin y, cos p)
##   right = fwd × up = (sin y, -cos y, 0)   (always in the ecliptic plane)
##   basis = Basis(right, up, -fwd)          (det +1; Godot camera looks -Z)
func _free_basis() -> Basis:
	var cy := cos(_yaw)
	var sy := sin(_yaw)
	var cp := cos(_pitch)
	var sp := sin(_pitch)
	var fwd := Vector3(cp * cy, cp * sy, sp)
	var up := Vector3(-sp * cy, -sp * sy, cp)
	var right := Vector3(sy, -cy, 0.0)
	return Basis(right, up, -fwd)

## One free-camera movement tick: `input` is a local-space vector (±1 axes:
## W/S = ∓Z, A/D = ∓X), rotated into world space by the camera basis —
## FULL 3D flight: the camera moves along the view direction in all three
## axes, so a pitched-up W climbs out of the ecliptic plane (flight camera,
## not a floor-walk — supersedes D68's floor projection).
func move_free(input: Vector3, dt: float) -> void:
	if input == Vector3.ZERO:
		return
	var speed := FREE_MOVE_SPEED * (FREE_SHIFT_MULT if Input.is_key_pressed(KEY_SHIFT) else 1.0)
	var delta := _free_camera.basis * input # world-space flight direction
	_free_camera.position += delta * speed * dt
	_announce()

func _unhandled_input(event: InputEvent) -> void:
	if mode != MODE_FREE:
		return
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		var m := event as InputEventMouseMotion
		apply_look(m.relative.x, m.relative.y) # relative is Vector2 (probe-verified)
	elif event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_ESCAPE:
		set_mode(MODE_FOLLOW) # release hatch: ESC hands control back

## --- per-frame driving -------------------------------------------------------------

func _process(delta: float) -> void:
	var dt := minf(delta, DT_CLAMP)
	if mode == MODE_FREE:
		var input := Vector3.ZERO
		if Input.is_key_pressed(KEY_W):
			input.z -= 1.0
		if Input.is_key_pressed(KEY_S):
			input.z += 1.0
		if Input.is_key_pressed(KEY_A):
			input.x -= 1.0
		if Input.is_key_pressed(KEY_D):
			input.x += 1.0
		move_free(input, dt)
		return
	if _transition_active:
		step_transition(dt)
	elif follow_id != NO_FOLLOW_TARGET:
		step_follow(dt)

## Announce a camera move — but only when it actually moved (a parked camera
## stays silent, keeping the scene frame-stable, D55 discipline).
func _announce() -> void:
	var pos := active_camera().position
	if pos.distance_to(_last_announced) < 1e-6:
		return
	_last_announced = pos
	camera_moved.emit(pos)
