extends Node2D

# Controls:
#   Arrow keys: Left/Right turn, Up thrusts (engines needed), Down brakes.
#   W/A/S/D: push the ship up, left, down, right.
#   Hold left mouse button: guns fire toward the mouse cursor.
#   B: toggle build mode. In build mode, left click places the selected block,
#      right click removes a block.
#   1-4: pick a block to build: 1 hull, 2 armor, 3 gun, 4 engine.

const CELL := 32.0
const CENTER := Vector2(1.5, 1.0)  # middle of the block grid, in cell units
const TURN_SPEED := 3.0
const ENGINE_THRUST := 120.0       # thrust from each engine block
const KEY_THRUST := 400.0          # acceleration from W/A/S/D
const FIRE_DELAY := 0.35
const BULLET_SPEED := 600.0
const BULLET_LIFE := 1.5
const ENEMY_SIZE := 24.0
const ENEMY_DAMAGE := 10
const WAVE_PAUSE := 3.0            # seconds between waves

# Each block type has its own color and toughness (hp).
const BLOCK_TYPES := {
	"hull": {"color": Color.WHITE, "hp": 10},
	"armor": {"color": Color(0.45, 0.5, 0.55), "hp": 40},
	"gun": {"color": Color(1.0, 0.6, 0.1), "hp": 10},
	"engine": {"color": Color(0.3, 0.6, 1.0), "hp": 15},
}
const BUILD_TYPES := ["hull", "armor", "gun", "engine"]

var velocity := Vector2.ZERO
var fire_timer := 0.0
var wave := 0
var wave_timer := 1.0
var camera: Camera2D
var grid: Node2D
var build_mode := false
var build_index := 0

# Each bullet: {"pos": world position, "vel": world velocity, "life": seconds left}
var bullets: Array = []
# Each enemy: {"pos": world position, "hp": int, "speed": float}
var enemies: Array = []

# The ship is a set of blocks on a grid. Each block has a cell, a type, and current hp.
var blocks: Array = [
	{"cell": Vector2i(0, 0), "type": "armor"},
	{"cell": Vector2i(1, 0), "type": "hull"},
	{"cell": Vector2i(2, 0), "type": "gun"},
	{"cell": Vector2i(0, 1), "type": "hull"},
	{"cell": Vector2i(1, 1), "type": "gun"},
	{"cell": Vector2i(2, 1), "type": "engine"},
]

func _ready() -> void:
	_setup_move_keys()
	for block in blocks:
		block["hp"] = BLOCK_TYPES[block["type"]]["hp"]
	camera = Camera2D.new()
	camera.top_level = true  # follows the ship but does not rotate with it
	add_child(camera)
	camera.make_current()
	# A grid that stays put in the world, so you can see the ship move.
	grid = Node2D.new()
	grid.top_level = true
	grid.z_index = -1
	add_child(grid)
	grid.draw.connect(_draw_grid)

# Creates the move_* input actions for W/A/S/D in code, so they always exist.
func _setup_move_keys() -> void:
	var keys := {"move_up": KEY_W, "move_left": KEY_A, "move_down": KEY_S, "move_right": KEY_D}
	for action in keys:
		if not InputMap.has_action(action):
			InputMap.add_action(action)
		var ev := InputEventKey.new()
		ev.keycode = keys[action]
		InputMap.action_add_event(action, ev)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode in [KEY_W, KEY_A, KEY_S, KEY_D]:
			print("Move key pressed: ", OS.get_keycode_string(event.keycode))
		if event.keycode == KEY_B:
			build_mode = not build_mode
			print("Build mode: ", build_mode)
		elif event.keycode >= KEY_1 and event.keycode <= KEY_4:
			build_index = event.keycode - KEY_1
			print("Building: ", BUILD_TYPES[build_index])
	elif build_mode and event is InputEventMouseButton and event.pressed:
		var cell := _cell_under_mouse()
		if event.button_index == MOUSE_BUTTON_LEFT:
			place_block(cell)
		elif event.button_index == MOUSE_BUTTON_RIGHT:
			remove_block(cell)

func _process(delta: float) -> void:
	_move_ship(delta)
	_fire(delta)
	_update_bullets(delta)
	_update_waves(delta)
	_update_enemies(delta)
	_check_hits()
	camera.global_position = global_position
	queue_redraw()
	grid.queue_redraw()

# Draws grid lines in world space around the ship.
func _draw_grid() -> void:
	var step := 64
	var span := 1400
	var x0 := int(global_position.x / step) * step - span
	var y0 := int(global_position.y / step) * step - span
	for i in range(0, span * 2 + step, step):
		grid.draw_line(Vector2(x0 + i, y0), Vector2(x0 + i, y0 + span * 2), Color(1, 1, 1, 0.08))
		grid.draw_line(Vector2(x0, y0 + i), Vector2(x0 + span * 2, y0 + i), Color(1, 1, 1, 0.08))

func _move_ship(delta: float) -> void:
	var engines := 0
	for block in blocks:
		if block["type"] == "engine":
			engines += 1

	var input := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	rotation += input.x * TURN_SPEED * delta
	# Up gives negative y in input, so negate it to thrust forward.
	velocity += Vector2.UP.rotated(rotation) * -input.y * ENGINE_THRUST * engines * delta

	var keys := Vector2(
		Input.get_axis("move_left", "move_right"),
		Input.get_axis("move_up", "move_down"))
	velocity += keys.normalized() * KEY_THRUST * delta

	velocity *= 0.99
	position += velocity * delta

func _fire(delta: float) -> void:
	fire_timer = max(fire_timer - delta, 0.0)
	if fire_timer > 0.0 or build_mode:
		return
	if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
		var direction := (get_global_mouse_position() - global_position).normalized()
		fire_guns(direction)
		fire_timer = FIRE_DELAY

func fire_guns(direction: Vector2) -> void:
	for block in blocks:
		if block["type"] == "gun":
			bullets.append({
				"pos": to_global(block_center(block["cell"])),
				"vel": direction * BULLET_SPEED + velocity,
				"life": BULLET_LIFE,
			})

# Build mode: add or remove blocks on the grid.
func _cell_under_mouse() -> Vector2i:
	var local := to_local(get_global_mouse_position())
	return Vector2i(roundi(local.x / CELL + CENTER.x - 0.5), roundi(local.y / CELL + CENTER.y - 0.5))

func place_block(cell: Vector2i) -> void:
	for block in blocks:
		if block["cell"] == cell:
			return
	var type: String = BUILD_TYPES[build_index]
	blocks.append({"cell": cell, "type": type, "hp": BLOCK_TYPES[type]["hp"]})

func remove_block(cell: Vector2i) -> void:
	blocks = blocks.filter(func(b): return b["cell"] != cell)

func _update_bullets(delta: float) -> void:
	for bullet in bullets:
		bullet["pos"] += bullet["vel"] * delta
		bullet["life"] -= delta
	bullets = bullets.filter(func(b): return b["life"] > 0.0)

func _update_waves(delta: float) -> void:
	if enemies.is_empty():
		wave_timer -= delta
		if wave_timer <= 0.0:
			_spawn_wave()

func _spawn_wave() -> void:
	wave += 1
	var count := 2 + wave * 2
	for i in count:
		var angle := randf() * TAU
		var dist := randf_range(650.0, 800.0)
		enemies.append({
			"pos": global_position + Vector2.RIGHT.rotated(angle) * dist,
			"hp": 1 + wave / 3,
			"speed": 60.0 + wave * 8.0,
		})
	print("Wave ", wave, ": ", count, " enemies")
	wave_timer = WAVE_PAUSE

func _update_enemies(delta: float) -> void:
	for enemy in enemies:
		var dir: Vector2 = (global_position - enemy["pos"]).normalized()
		enemy["pos"] += dir * enemy["speed"] * delta

func _check_hits() -> void:
	# Bullets hit enemies.
	for bullet in bullets:
		for enemy in enemies:
			if enemy["hp"] > 0 and bullet["pos"].distance_to(enemy["pos"]) < ENEMY_SIZE / 2.0 + 3.0:
				enemy["hp"] -= 1
				bullet["life"] = 0.0
				break
	enemies = enemies.filter(func(e): return e["hp"] > 0)

	# Enemies hit the ship's blocks.
	for enemy in enemies:
		for block in blocks:
			var block_pos := to_global(block_center(block["cell"]))
			if enemy["pos"].distance_to(block_pos) < CELL * 0.6:
				block["hp"] -= ENEMY_DAMAGE
				enemy["hp"] = 0
				break
	enemies = enemies.filter(func(e): return e["hp"] > 0)
	blocks = blocks.filter(func(b): return b["hp"] > 0)

	if blocks.is_empty() and not build_mode:
		print("Ship destroyed. Restarting.")
		get_tree().call_deferred("reload_current_scene")

# Center of a block, in the ship's local space.
func block_center(cell: Vector2i) -> Vector2:
	return (Vector2(cell) - CENTER + Vector2(0.5, 0.5)) * CELL

func _draw() -> void:
	for block in blocks:
		var info: Dictionary = BLOCK_TYPES[block["type"]]
		# Blocks darken as they take damage.
		var health: float = float(block["hp"]) / float(info["hp"])
		var color: Color = (info["color"] as Color).lerp(Color(0.25, 0.25, 0.25), 1.0 - health)
		var top_left: Vector2 = block_center(block["cell"]) - Vector2(CELL / 2.0, CELL / 2.0)
		# A 2 px gap keeps each block reading as its own square.
		draw_rect(Rect2(top_left + Vector2(1, 1), Vector2(CELL - 2, CELL - 2)), color)
	if build_mode:
		# Outline the cell that a click would affect.
		var hover := block_center(_cell_under_mouse()) - Vector2(CELL / 2.0, CELL / 2.0)
		draw_rect(Rect2(hover, Vector2(CELL, CELL)), Color(1, 1, 1, 0.4), false, 2.0)
	for bullet in bullets:
		draw_rect(Rect2(to_local(bullet["pos"]) - Vector2(3, 3), Vector2(6, 6)), Color.YELLOW)
	for enemy in enemies:
		var local_pos := to_local(enemy["pos"])
		draw_rect(Rect2(local_pos - Vector2(ENEMY_SIZE / 2.0, ENEMY_SIZE / 2.0), Vector2(ENEMY_SIZE, ENEMY_SIZE)), Color(0.9, 0.2, 0.2))
