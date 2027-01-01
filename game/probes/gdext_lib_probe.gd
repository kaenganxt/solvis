extends SceneTree
## One-off diagnostic: which GDExtension library does THIS engine binary load?
## The .gdextension [libraries] entries are feature-tag matched (W1:
## gdextension_file.rst — "Every feature tag must match"); this probe answers
## which entry wins for a given binary by toggling library files and checking
## whether SolvisBackend still registers.

func _init():
	var has := ClassDB.class_exists("SolvisBackend")
	print("SOLVISBACKEND_PRESENT: ", has)
	quit(0 if has else 1)
