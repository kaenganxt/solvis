extends Node3D
class_name CameraRig
## M7 camera rig (PLAN.md §7 "Cameras"): owns the scene's cameras and drives
## the camera-relative rendering anchor from `SolarSystem3D`.
##
## Two camera *modes* (one node each, from CameraRig.tscn):
##   - FollowCamera ("Camera"): rides a catalog body. The camera springs
##     smoothly toward `body_pos + view_dir * distance` (critically damped,
##     semi-implicit Euler — no overshoot when the distance slider jumps), so
##     it tracks bodies that move with the sim clock. Switching bodies with
##     `animated` runs a smoothstep focus *transition* (TRANSITION_SECS) from
##     the current viewpoint; the spring takes over when it lands.
##   - FreeCamera ("FreeCamera"): Godot-style free look — mouse yaw/pitch
##     under MOUSE_MODE_CAPTURED + polled WASD movement (Shift = ×10 speed).
##     ESC hands control back to follow mode (release hatch for the capture).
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
## Probes behind the numbers (game/probes history, PLAN.md §2 W3):
##   - `Basis.from_euler(Vector3(pitch, yaw, 0))` (default order 2 = intrinsic
##     YXZ) is the FPS convention here: yaw +90° points forward (-Z) at -X,
##     pitch +90° at +Y — hence mouse look is `yaw -= dx`, `pitch -= dy`
##     (screen y grows downward).
##   - `Node3D.look_at` FAILS when position == target or the direction is
##     parallel to up — every aim is guarded (_aim_at_body).
##   - `Input.mouse_mode` is a no-op under the headless dummy display server
##     (setter reads back VISIBLE) — capture state is not assertable there;
##     the logic still sets it for real X11/editor runs.

const MODE_FOLLOW := "follow"
const MODE_FREE := "free"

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
const FREE_MOVE_SPEED := 60.0
const FREE_SHIFT_MULT := 10.0
const MOUSE_LOOK_SENSITIVITY := 0.0025
const MAX_PITCH := deg_to_rad(89.0)

## View direction used when the camera sits exactly on the body (focus snap
## before any zoom): a slightly-elevated +Z view echoing the scene's opening
## framing (0, 600, 1290). Pre-normalized literal — `.normalized()` is NOT a
## constant expression in this build (parse error, probe-verified), so the
## components are (0.35, 0.25, 1.0)/|(0.35, 0.25, 1.0)| baked in.
const DEFAULT_VIEW_DIR := Vector3(0.3215206, 0.2296576, 0.9186304)

## Fired whenever the active camera's position changes (suppressed while the
## camera is parked). SolarSystem3D connects this to its re-anchor step.
signal camera_moved(pos: Vector3)
## Fired on mode switch (follow ↔ free) and on follow-state changes
## (target/distance), so the camera HUD can sync.
signal mode_changed(new_mode: String)
signal follow_changed(id: int, distance: float)

var mode := MODE_FOLLOW
var follow_id := -1 # -1 = parked (no body tracked)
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
		# orientation, so the view does not jump when modes flip.
		var e := previous.basis.get_euler() # YXZ decomposition (matches from_euler)
		_yaw = e.y
		_pitch = clampf(e.x, -MAX_PITCH, MAX_PITCH)
		_free_camera.position = previous.position
		_free_camera.basis = Basis.from_euler(Vector3(_pitch, _yaw, 0.0))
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
		if follow_id >= 0:
			_offset_dir = _view_direction_from(_camera.position, body_position(follow_id))
		_announce()
	mode_changed.emit(mode)

## --- follow mode -----------------------------------------------------------------

## Point the camera at body `id` (guarded: look_at fails on position == target
## or a direction parallel to up — both happen at distance 0 / straight above).
func _aim_at_body(id: int) -> void:
	var body := body_position(id)
	var dir := body - active_camera().position
	if dir.length() < 1e-3:
		return # camera rides the body: keep the current orientation
	if absf(dir.normalized().dot(Vector3.UP)) > 0.999:
		return # parallel to up: look_at would spin around the local Z axis
	active_camera().look_at(body)

## View direction body → camera for a new follow session: approach from
## wherever the camera currently is; fall back to DEFAULT_VIEW_DIR when the
## camera sits on the body (degenerate difference).
func _view_direction_from(from: Vector3, to: Vector3) -> Vector3:
	var d := from - to
	if d.length() < 1e-3 or not is_finite(d.x) or not is_finite(d.y) or not is_finite(d.z):
		return DEFAULT_VIEW_DIR
	return d.normalized()

## Follow `id` at `distance` units. `animated` runs the smoothstep transition
## (only meaningful with distance > 0 — a snap to distance 0 *is* the focus
## landing). Distance is clamped to [0, MAX_FOLLOW_DISTANCE]; 0 means the
## camera rides the body (the m5 focus invariant: camera exactly on the body).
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
	follow_id = -1
	_camera.position = pos
	_spring_pos = pos
	_spring_vel = Vector3.ZERO
	_announce()

## One spring tick toward the follow target (deterministic step for the
## harness; _process drives it at frame delta).
func step_follow(dt: float) -> void:
	if follow_id < 0 or _transition_active:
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

## Mouse-look delta in pixels (screen y grows downward; yaw +90° points the
## forward axis at -X — probe-verified — so both deltas subtract).
func apply_look(dx: float, dy: float) -> void:
	_yaw -= dx * MOUSE_LOOK_SENSITIVITY
	_pitch = clampf(_pitch - dy * MOUSE_LOOK_SENSITIVITY, -MAX_PITCH, MAX_PITCH)
	_free_camera.basis = Basis.from_euler(Vector3(_pitch, _yaw, 0.0))

## One free-camera movement tick: `input` is a local-space vector (±1 axes:
## W/S = ∓Z, A/D = ∓X), rotated into world space by the camera basis.
func move_free(input: Vector3, dt: float) -> void:
	if input == Vector3.ZERO:
		return
	var speed := FREE_MOVE_SPEED * (FREE_SHIFT_MULT if Input.is_key_pressed(KEY_SHIFT) else 1.0)
	_free_camera.position += (_free_camera.basis * input) * speed * dt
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
	elif follow_id >= 0:
		step_follow(dt)

## Announce a camera move — but only when it actually moved (a parked camera
## stays silent, keeping the scene frame-stable, D55 discipline).
func _announce() -> void:
	var pos := active_camera().position
	if pos.distance_to(_last_announced) < 1e-6:
		return
	_last_announced = pos
	camera_moved.emit(pos)
