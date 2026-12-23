extends Node2D

# Controls:
#   Arrow keys: Left/Right turn, Up thrusts (engines needed), Down brakes.
#   W/A/S/D: fire the engines whose nozzles push that way.
#   Hold left mouse button: guns fire toward the mouse cursor.
#   B: toggle build mode. In build mode, left click places the selected block,
#      right click removes a block. Click a block in the menu, or use 1-3, to pick it.
#   1-3: pick a block to build: 1 armor, 2 gun, 3 engine.
# Enemies are ships built from the same blocks. Each wave is a bigger level.

const CELL := 32.0
const CENTER := Vector2(1.5, 1.0)  # middle of the block grid, in cell units
const TURN_SPEED := 3.0
const ENGINE_THRUST := 120.0       # thrust from each engine block
const FIRE_DELAY := 0.35
const BULLET_SPEED := 600.0
const BULLET_LIFE := 1.5
const BULLET_DAMAGE := 3.0         # damage a player bullet does to an enemy block
const ENEMY_BULLET_SPEED := 300.0
const ENEMY_BULLET_DAMAGE := 5.0
const ENEMY_FIRE_DELAY := 2.0      # seconds between enemy volleys
const ENEMY_HOVER := 220.0         # enemies stop this far from the ship and shoot
const ENGINE_INERTIA := 400.0      # how hard the ship is to spin, per block
const ANGULAR_DAMP := 0.98
const RAM_DAMAGE := 8.0           # damage per second when blocks touch
const WAVE_PAUSE := 3.0            # seconds between waves

# Each block type has its own color and toughness (hp).
const BLOCK_TYPES := {
	"armor": {"color": Color(0.45, 0.5, 0.55), "hp": 40},
	"gun": {"color": Color(1.0, 0.6, 0.1), "hp": 10},
	"engine": {"color": Color(0.3, 0.6, 1.0), "hp": 15},
}
# Short description of what each block does, shown in the build menu.
const BLOCK_INFO := {
	"armor": "Tough, soaks damage",
	"gun": "Fires toward the mouse",
	"engine": "Pushes away from its nozzle",
}
const BUILD_TYPES := ["armor", "gun", "engine"]

var velocity := Vector2.ZERO
var fire_timer := 0.0
var wave := 0
var wave_timer := 1.0
var camera: Camera2D
var grid: Node2D
var toolbar: Control
var world_layer: Node2D
var build_mode := false
var build_index := 0
var angular_velocity := 0.0
var build_facing := Vector2i.DOWN  # nozzle side for new engines, shown in the menu

# Each bullet: {"owner": "player" or "enemy", "pos": world position, "vel": world velocity, "life": seconds left}
var bullets: Array = []
# Each enemy: {"pos": world position, "speed": float, "fire_timer": float, "blocks": Array}
# Enemy blocks use the same format as the player's blocks, with cells relative to the enemy's origin.
var enemies: Array = []

# The ship is a set of blocks on a grid. Each block has a cell, a type, and current hp.
var blocks: Array = [
	{"cell": Vector2i(0, 0), "type": "armor"},
	{"cell": Vector2i(1, 0), "type": "armor"},
	{"cell": Vector2i(2, 0), "type": "gun"},
	{"cell": Vector2i(0, 1), "type": "armor"},
	{"cell": Vector2i(1, 1), "type": "gun"},
	{"cell": Vector2i(2, 1), "type": "engine"},
]

func _ready() -> void:
	_setup_move_keys()
	for block in blocks:
		block["hp"] = BLOCK_TYPES[block["type"]]["hp"]
		if not block.has("facing"):
			block["facing"] = Vector2i.DOWN  # engine nozzle side, in ship space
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
	# Build menu: a toolbar drawn on the screen, not in the world.
	var layer := CanvasLayer.new()
	add_child(layer)
	toolbar = Control.new()
	toolbar.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	toolbar.mouse_filter = Control.MOUSE_FILTER_IGNORE  # let clicks pass through
	layer.add_child(toolbar)
	toolbar.draw.connect(_draw_toolbar)
	# Enemies and bullets live in the world, so they do not turn with the ship.
	world_layer = Node2D.new()
	world_layer.top_level = true
	add_child(world_layer)
	world_layer.draw.connect(_draw_world)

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
		elif event.keycode == KEY_R and build_mode:
			_rotate_engine_under_mouse()
		elif event.keycode >= KEY_1 and event.keycode < KEY_1 + BUILD_TYPES.size():
			build_index = event.keycode - KEY_1
			print("Building: ", BUILD_TYPES[build_index])
	elif build_mode and event is InputEventMouseButton and event.pressed:
		if _click_toolbar(event.button_index):
			return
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
	_check_hits(delta)
	camera.global_position = global_position
	queue_redraw()
	grid.queue_redraw()
	toolbar.queue_redraw()
	world_layer.queue_redraw()

func _move_ship(delta: float) -> void:
	var input := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	rotation += input.x * TURN_SPEED * delta

	# Each engine pushes out the opposite side of its nozzle. It only fires when
	# that push lines up with a direction you ask for, so no engines means no movement.
	# Up/Down on the arrows push along the ship; WASD pushes in world directions.
	var wanted: Array[Vector2] = []
	var keys := Vector2(
		Input.get_axis("move_left", "move_right"),
		Input.get_axis("move_up", "move_down"))
	if keys != Vector2.ZERO:
		wanted.append(keys.normalized())
	if input.y != 0.0:
		wanted.append(Vector2.UP.rotated(rotation) * -input.y)

	# Each engine that fires pushes straight out the opposite side of its nozzle.
	# The push runs through the centre of mass, so the ship goes straight, with no spin.
	for block in blocks:
		if block["type"] != "engine":
			continue
		var push: Vector2 = (-Vector2(block["facing"]) * ENGINE_THRUST).rotated(rotation)
		var push_dir: Vector2 = push.normalized()
		for direction in wanted:
			if push_dir.dot(direction) > 0.5:
				velocity += push * delta
				break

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
				"owner": "player",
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
	blocks.append({"cell": cell, "type": type, "hp": BLOCK_TYPES[type]["hp"], "facing": build_facing})

func remove_block(cell: Vector2i) -> void:
	blocks = blocks.filter(func(b): return b["cell"] != cell)

# Turns the engine under the mouse 90 degrees, so its nozzle points another way.
func _rotate_engine_under_mouse() -> void:
	# R turns the nozzle for new engines (shown in the menu), and also turns
	# the engine under the mouse, if there is one.
	build_facing = Vector2i(-build_facing.y, build_facing.x)
	var cell := _cell_under_mouse()
	for block in blocks:
		if block["cell"] == cell and block["type"] == "engine":
			var f: Vector2i = block["facing"]
			block["facing"] = Vector2i(-f.y, f.x)
			print("Engine at ", cell, " nozzle turned")
			return
	print("Nozzle for new engines turned")

# Screen rectangle of build menu button i.
func _button_rect(i: int) -> Rect2:
	var vs := get_viewport_rect().size
	var w := 170.0
	var h := 56.0
	var gap := 10.0
	var total := BUILD_TYPES.size() * w + (BUILD_TYPES.size() - 1) * gap
	return Rect2((vs.x - total) / 2.0 + i * (w + gap), vs.y - h - 24.0, w, h)

# Clicking the menu picks a block. Returns true if the click hit the menu.
func _click_toolbar(button: int) -> bool:
	var mouse := get_viewport().get_mouse_position()
	for i in BUILD_TYPES.size():
		if _button_rect(i).has_point(mouse):
			if button == MOUSE_BUTTON_LEFT:
				build_index = i
				print("Building: ", BUILD_TYPES[i])
			return true
	return false

func _draw_toolbar() -> void:
	if not build_mode:
		return
	var font := ThemeDB.fallback_font
	var vs := get_viewport_rect().size
	toolbar.draw_string(font, Vector2(0, vs.y - 92), "Left click: place   Right click: remove   R: turn engine nozzle   1-3 or click: pick block   B: leave build mode", HORIZONTAL_ALIGNMENT_CENTER, vs.x, 14, Color.WHITE)
	for i in BUILD_TYPES.size():
		var type: String = BUILD_TYPES[i]
		var r := _button_rect(i)
		var color: Color = BLOCK_TYPES[type]["color"]
		toolbar.draw_rect(r, Color(0, 0, 0, 0.6))
		toolbar.draw_rect(Rect2(r.position + Vector2(8, 8), Vector2(40, 40)), color)
		_draw_block_detail(toolbar, type, r.position + Vector2(8, 8), color, 40.0, build_facing)
		toolbar.draw_string(font, r.position + Vector2(56, 24), "%d  %s" % [i + 1, type.capitalize()], HORIZONTAL_ALIGNMENT_LEFT, -1, 16, Color.WHITE)
		toolbar.draw_string(font, r.position + Vector2(56, 44), BLOCK_INFO[type], HORIZONTAL_ALIGNMENT_LEFT, -1, 11, Color(0.8, 0.8, 0.8))
		if i == build_index:
			toolbar.draw_rect(r, Color.YELLOW, false, 3.0)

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
	var count := 1 + wave              # enemy ships in this wave
	var size := 3 + wave * 2           # blocks per enemy ship: bigger each level
	for i in count:
		var angle := randf() * TAU
		var dist := randf_range(650.0, 800.0)
		var eblocks := _make_enemy_blocks(size)
		enemies.append({
			"pos": global_position + Vector2.RIGHT.rotated(angle) * dist,
			"com": _com_of(eblocks),
			"speed": 50.0 + wave * 5.0,
			"fire_timer": randf() * ENEMY_FIRE_DELAY,
			"blocks": eblocks,
		})
	print("Wave ", wave, ": ", count, " enemies with ", size, " blocks each")
	wave_timer = WAVE_PAUSE

# Builds a connected cluster of random blocks, the same block types the player can use.
func _make_enemy_blocks(size: int) -> Array:
	var cells: Array = [Vector2i.ZERO]
	var dirs := [Vector2i.LEFT, Vector2i.RIGHT, Vector2i.UP, Vector2i.DOWN]
	while cells.size() < size:
		var base: Vector2i = cells[randi() % cells.size()]
		var next: Vector2i = base + dirs[randi() % dirs.size()]
		if not cells.has(next):
			cells.append(next)
	var result: Array = []
	for cell in cells:
		var type: String = BUILD_TYPES[randi() % BUILD_TYPES.size()]
		result.append({"cell": cell, "type": type, "hp": float(BLOCK_TYPES[type]["hp"])})
	return result

# Average block position of a list of blocks, in their own grid space.
func _com_of(list: Array) -> Vector2:
	var sum := Vector2.ZERO
	for b in list:
		sum += block_center(b["cell"])
	return sum / float(max(list.size(), 1))

# World position of one of an enemy's blocks. The enemy's pos is its centre of mass.
func _enemy_block_world(enemy: Dictionary, cell: Vector2i) -> Vector2:
	return enemy["pos"] + block_center(cell) - enemy["com"]

func _update_enemies(delta: float) -> void:
	for enemy in enemies:
		var to_ship: Vector2 = global_position - enemy["pos"]
		var dir := to_ship.normalized()
		if to_ship.length() > ENEMY_HOVER:
			enemy["pos"] += dir * enemy["speed"] * delta
		enemy["fire_timer"] -= delta
		if enemy["fire_timer"] <= 0.0 and not blocks.is_empty():
			enemy["fire_timer"] = ENEMY_FIRE_DELAY
			# Each gun aims at the ship block closest to this enemy.
			var target := _closest_ship_block(enemy["pos"])
			for eb in enemy["blocks"]:
				if eb["type"] == "gun":
					var from: Vector2 = _enemy_block_world(enemy, eb["cell"])
					bullets.append({
						"owner": "enemy",
						"pos": from,
						"vel": (target - from).normalized() * ENEMY_BULLET_SPEED,
						"life": BULLET_LIFE,
					})

# World position of the ship block nearest to a point.
func _closest_ship_block(from: Vector2) -> Vector2:
	var best_pos := global_position
	var best_dist := INF
	for block in blocks:
		var p := to_global(block_center(block["cell"]))
		var d := from.distance_to(p)
		if d < best_dist:
			best_dist = d
			best_pos = p
	return best_pos

func _check_hits(delta: float) -> void:
	# Bullets: player bullets hit enemy blocks, enemy bullets hit the ship's blocks.
	for bullet in bullets:
		if bullet["owner"] == "player":
			for enemy in enemies:
				for eb in enemy["blocks"]:
					if bullet["life"] > 0.0 and bullet["pos"].distance_to(_enemy_block_world(enemy, eb["cell"])) < CELL * 0.5:
						eb["hp"] -= BULLET_DAMAGE
						bullet["life"] = 0.0
		else:
			for block in blocks:
				if bullet["life"] > 0.0 and bullet["pos"].distance_to(to_global(block_center(block["cell"]))) < CELL * 0.5:
					block["hp"] -= ENEMY_BULLET_DAMAGE
					bullet["life"] = 0.0

	# Ramming: where an enemy block touches a ship block, both take damage over time.
	for enemy in enemies:
		for eb in enemy["blocks"]:
			var enemy_pos: Vector2 = _enemy_block_world(enemy, eb["cell"])
			for block in blocks:
				if enemy_pos.distance_to(to_global(block_center(block["cell"]))) < CELL * 0.9:
					eb["hp"] -= RAM_DAMAGE * delta
					block["hp"] -= RAM_DAMAGE * delta

	# Enemies collide with each other: touching blocks damage each other,
	# and the two ships are pushed apart so they cannot drive through each other.
	for i in enemies.size():
		for j in range(i + 1, enemies.size()):
			var a: Dictionary = enemies[i]
			var b: Dictionary = enemies[j]
			for ea in a["blocks"]:
				for eb in b["blocks"]:
					var pa := _enemy_block_world(a, ea["cell"])
					var pb := _enemy_block_world(b, eb["cell"])
					var gap := pa.distance_to(pb)
					if gap < CELL * 0.9:
						ea["hp"] -= RAM_DAMAGE * delta
						eb["hp"] -= RAM_DAMAGE * delta
						var away: Vector2 = (pb - pa).normalized() if gap > 0.01 else Vector2.RIGHT
						var push: Vector2 = away * (CELL * 0.9 - gap) * 0.5
						a["pos"] -= push
						b["pos"] += push

	# Remove destroyed blocks, then enemy ships with no blocks left.
	for enemy in enemies:
		enemy["blocks"] = enemy["blocks"].filter(func(b): return b["hp"] > 0)
	enemies = enemies.filter(func(e): return not e["blocks"].is_empty())
	blocks = blocks.filter(func(b): return b["hp"] > 0)

	if blocks.is_empty() and not build_mode:
		print("Ship destroyed. Restarting.")
		get_tree().call_deferred("reload_current_scene")

# Center of a block, in the ship's local space.
func block_center(cell: Vector2i) -> Vector2:
	return (Vector2(cell) - CENTER + Vector2(0.5, 0.5)) * CELL

# Extra drawing that makes each block type look like what it is.
# Works on the ship itself or on the build menu, at any size s.
func _draw_block_detail(canvas: CanvasItem, type: String, top_left: Vector2, color: Color, s: float, facing: Vector2i = Vector2i.DOWN) -> void:
	var k := s / CELL
	var c := s / 2.0
	if type == "armor":
		# Bevelled steel plate with rivets in the corners.
		var m := 4.0 * k
		canvas.draw_rect(Rect2(top_left + Vector2(m, m), Vector2(s - 2.0 * m, s - 2.0 * m)), color.darkened(0.3), false, 2.0)
		var r := 6.0 * k
		for p in [Vector2(r, r), Vector2(s - r, r), Vector2(r, s - r), Vector2(s - r, s - r)]:
			canvas.draw_circle(top_left + p, 2.0 * k, color.darkened(0.5))
	elif type == "gun":
		# Dark turret housing with a barrel sticking out the top.
		canvas.draw_rect(Rect2(top_left + Vector2(8, 12) * k, Vector2(s - 16.0 * k, s - 20.0 * k)), Color(0.2, 0.12, 0.02))
		canvas.draw_rect(Rect2(top_left + Vector2(c - 3.0 * k, 1.0 * k), Vector2(6.0 * k, 12.0 * k)), Color(0.15, 0.15, 0.15))
	elif type == "engine":
		# Nozzle: a dark ring with a bright core.
		canvas.draw_circle(top_left + Vector2(c, c), s * 0.3, Color(0.08, 0.12, 0.25))
		canvas.draw_circle(top_left + Vector2(c, c), s * 0.14, Color(0.6, 0.85, 1.0))
		# A bright dot on the nozzle side shows which way it pushes from.
		canvas.draw_circle(top_left + Vector2(c, c) + Vector2(facing) * s * 0.36, s * 0.1, Color(0.9, 0.95, 1.0))

func _draw() -> void:
	for block in blocks:
		var info: Dictionary = BLOCK_TYPES[block["type"]]
		# Blocks darken as they take damage.
		var health: float = float(block["hp"]) / float(info["hp"])
		var color: Color = (info["color"] as Color).lerp(Color(0.25, 0.25, 0.25), 1.0 - health)
		var top_left: Vector2 = block_center(block["cell"]) - Vector2(CELL / 2.0, CELL / 2.0)
		# A 2 px gap keeps each block reading as its own square.
		draw_rect(Rect2(top_left + Vector2(1, 1), Vector2(CELL - 2, CELL - 2)), color)
		_draw_block_detail(self, block["type"], top_left, color, CELL, block.get("facing", Vector2i.DOWN))
	if build_mode:
		# Outline the cell that a click would affect.
		var hover := block_center(_cell_under_mouse()) - Vector2(CELL / 2.0, CELL / 2.0)
		draw_rect(Rect2(hover, Vector2(CELL, CELL)), Color(1, 1, 1, 0.4), false, 2.0)

func _draw_world() -> void:
	# Enemies and bullets are drawn in world space, so they stay put when the ship turns.
	for enemy in enemies:
		for eb in enemy["blocks"]:
			var info: Dictionary = BLOCK_TYPES[eb["type"]]
			var health: float = float(eb["hp"]) / float(info["hp"])
			var color: Color = (info["color"] as Color).lerp(Color(0.25, 0.25, 0.25), 1.0 - health).lerp(Color(1.0, 0.3, 0.3), 0.4)
			var top_left: Vector2 = _enemy_block_world(enemy, eb["cell"]) - Vector2(CELL / 2.0, CELL / 2.0)
			world_layer.draw_rect(Rect2(top_left + Vector2(1, 1), Vector2(CELL - 2, CELL - 2)), color)
			_draw_block_detail(world_layer, eb["type"], top_left, color, CELL, eb.get("facing", Vector2i.DOWN))
	for bullet in bullets:
		var bullet_color := Color.YELLOW if bullet["owner"] == "player" else Color.RED
		world_layer.draw_rect(Rect2(bullet["pos"] - Vector2(3, 3), Vector2(6, 6)), bullet_color)

func _draw_grid() -> void:
	var step := 64
	var span := 1400
	var x0 := int(global_position.x / step) * step - span
	var y0 := int(global_position.y / step) * step - span
	for i in range(0, span * 2 + step, step):
		grid.draw_line(Vector2(x0 + i, y0), Vector2(x0 + i, y0 + span * 2), Color(1, 1, 1, 0.08))
		grid.draw_line(Vector2(x0, y0 + i), Vector2(x0 + span * 2, y0 + i), Color(1, 1, 1, 0.08))
