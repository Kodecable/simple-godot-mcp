extends CharacterBody2D
## Player: spins, moves on ui_left/ui_right, plays a one-shot anim on ui_accept.

@export var spin_speed: float = 2.0  # radians per second
@export var move_speed: float = 200.0  # pixels per second

func _ready() -> void:
	print("player ready, spin_speed=", spin_speed)

func _on_anim_finished(anim_name: StringName) -> void:
	print("anim finished: ", anim_name)

func _physics_process(delta: float) -> void:
	rotation += spin_speed * delta
	var dir := Input.get_action_strength("ui_right") - Input.get_action_strength("ui_left")
	velocity.x = dir * move_speed
	move_and_slide()
	if Input.is_action_just_pressed("ui_accept") and has_node("Anim"):
		print("ui_accept pressed -> playing ping")
		$Anim.play("ping")
