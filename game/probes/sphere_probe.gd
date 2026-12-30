extends SceneTree
## W3 probe: SphereMesh texture facts the M10 texture/tilt pass depends on:
##   (1) does SphereMesh generate UVs at all (ARRAY_TEX_UV populated)?
##   (2) which local axis carries the texture poles (the spin axis for
##       textured bodies — needed to compose tilt x spin bases)?
##   (3) UV layout: does u run 0..1 around the pole axis (longitude)?
## Run: godot --headless --path game --script res://probes/sphere_probe.gd

func _initialize() -> void:
	var mesh := SphereMesh.new()
	mesh.radius = 2.0
	mesh.height = 4.0
	mesh.radial_segments = 16
	mesh.rings = 8
	var raw = mesh.get_mesh_arrays() # Array indexed by Mesh::ArrayType
	print("slots: %d (ARRAY_MAX=%d)" % [raw.size(), Mesh.ARRAY_MAX])
	var pos = raw[Mesh.ARRAY_VERTEX]
	var uv = raw[Mesh.ARRAY_TEX_UV]
	print("pos: type %d size %d" % [typeof(pos), pos.size()])
	print("uv : type %d size %d" % [typeof(uv), uv.size() if typeof(uv) != TYPE_NIL else -1])
	if typeof(uv) == TYPE_NIL or (typeof(uv) != TYPE_NIL and uv.size() == 0):
		print("NO UVs generated — textures cannot map on SphereMesh as-is")
		quit(0)
		return
	# Pole axis: vertices where |coord| == radius on one axis and the
	# other two are ~0. Count per axis.
	var n: int = pos.size()
	var pole_hits := [0, 0, 0] # x, y, z
	var max_abs := [0.0, 0.0, 0.0]
	for i in n:
		var v = pos[i]
		var c := [v.x, v.y, v.z]
		for ax in 3:
			max_abs[ax] = maxf(max_abs[ax], absf(c[ax]))
			if absf(c[ax]) > 2.0 - 1e-3 and absf(c[(ax + 1) % 3]) < 1e-3 and absf(c[(ax + 2) % 3]) < 1e-3:
				pole_hits[ax] += 1
	print("max |coord| per axis: %.4f %.4f %.4f (radius=2)" % max_abs)
	print("pole-vertex counts x/y/z: %d %d %d" % pole_hits)
	# UV ranges + a sample of pole vertices' UVs.
	var u_min := 1e9
	var u_max := -1e9
	var v_min := 1e9
	var v_max := -1e9
	for i in uv.size():
		var t = uv[i]
		u_min = minf(u_min, float(t.x))
		u_max = maxf(u_max, float(t.x))
		v_min = minf(v_min, float(t.y))
		v_max = maxf(v_max, float(t.y))
	print("u range: %.4f .. %.4f   v range: %.4f .. %.4f" % [u_min, u_max, v_min, v_max])
	# Sample: first 6 vertices — position + uv, to see the ring layout.
	for i in min(6, n):
		var v = pos[i]
		var t = uv[i]
		print("  v[%d] pos=(%.3f, %.3f, %.3f) uv=(%.4f, %.4f)" % [i, v.x, v.y, v.z, t.x, t.y])
	quit(0)