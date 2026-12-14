extends Node2D

const PERIOD := 12.0
const CENTER := Vector2(642, 664)
const BLUE := Color("3a7398")
const SPARK := Color("10cde4")
const NODES := [Vector2(401,533), Vector2(445,457), Vector2(519,397), Vector2(584,435)]
var layers := {}
var time := 0.0


func _ready() -> void:
	var source: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://banner/art.json"))
	for key in source:
		var data: Dictionary = source[key]
		var box: Array = data.bounds
		var svg := '<svg xmlns="http://www.w3.org/2000/svg" stroke-linecap="round" stroke-linejoin="round" '
		svg += 'width="%d" height="%d" viewBox="%d %d %d %d">' % [box[2], box[3], box[0], box[1], box[2], box[3]]
		var image := Image.new()
		var err := image.load_svg_from_string(svg + data.svg + "</svg>")
		if err != OK:
			push_error("Cannot load logo layer " + key)
			continue
		layers[key] = [ImageTexture.create_from_image(image), Vector2(box[0], box[1])]
	scale = get_viewport_rect().size / Vector2(3168, 1344)


func _process(delta: float) -> void:
	time = fmod(time + delta, PERIOD)
	queue_redraw()


func layer(key: String, opacity := 1.0, shift := Vector2.ZERO, reveal := 1.0, color := Color.WHITE) -> void:
	if opacity <= 0.0 or reveal <= 0.0:
		return
	var tex: Texture2D = layers[key][0]
	var size := tex.get_size() * Vector2(reveal, 1)
	draw_texture_rect_region(tex, Rect2(layers[key][1] + shift, size), Rect2(Vector2.ZERO, size), Color(color, opacity))


# Invert the time component of the entry curve to preserve the original easing.
func roll_distance() -> float:
	if time < 1.44:
		var low := 0.0
		var high := 1.0
		for i in 14:
			var u := (low + high) * 0.5
			if bezier_interpolate(0, 0.25, 0.47, 1, u) < time / 1.44:
				low = u
			else:
				high = u
		return lerpf(3110, -54, bezier_interpolate(0, 0.55, 1, 1, high))
	if time < 1.8:
		return lerpf(-54, 9, smoothstep(1.44, 1.8, time))
	return lerpf(9, 0, smoothstep(1.8, 2.04, time))


func blink(at: float, width: float) -> float:
	return lerpf(0.085, 1, smoothstep(0, width, absf(time-at)))


func draw_eye(roll: Transform2D, symbol: String, center: Vector2, height: float) -> void:
	var lid := Transform2D(0, Vector2(1, height), 0, Vector2(0, center.y * (1 - height)))
	draw_set_transform_matrix(roll * lid)
	layer(symbol + "_disc")

	# One quick look at the wordmark, then the tagline. Only the white
	# marks turn, narrowing as they approach the rim of each eye.
	var turn := smoothstep(1.94, 2.07, time) - smoothstep(3.47, 3.62, time)
	var lower := smoothstep(2.94, 3.06, time)
	var direction := Vector2(30, -4).lerp(Vector2(25, 13), lower)
	var size := Vector2.ONE.lerp(Vector2(0.66, 0.78), turn)
	var pupil := Transform2D(0, size, 0, center - center * size + direction * turn)
	draw_set_transform_matrix(roll * lid * pupil)
	layer(symbol)


func face(roll: Transform2D) -> void:
	var blink_scale := minf(blink(1.5, 0.18), blink(7.14, 0.18))
	draw_eye(roll, "power", Vector2(469, 659), blink_scale)
	draw_eye(roll, "bolt", Vector2(814, 659), minf(blink_scale, blink(4.08, 0.32)))
	draw_set_transform_matrix(roll)
	var smile := smoothstep(1.32, 2.04, time)
	if smile > 0:
		var points := PackedVector2Array()
		for i in 51:
			points.append(Vector2(487,789).bezier_interpolate(Vector2(570,863), Vector2(711,863), Vector2(796,789), i*smile/50))
		draw_polyline(points, BLUE, 25, true)
		draw_circle(points[0], 12.5, BLUE)
		draw_circle(points[-1], 12.5, BLUE)


func brain() -> void:
	layer("cortex")
	var local := time - (7.68 if time > 6 else 1.44)
	if local < 0 or local > 1.8:
		return
	var flash := sin(PI * clampf(local/1.22, 0, 1))
	draw_circle(Vector2(642,369), 26, Color(SPARK, flash))
	for i in NODES.size():
		var alpha := sin(PI * clampf((local - (3-i)*0.09)/1.22, 0, 1))
		var p: Vector2 = NODES[i]
		draw_circle(p, 26, Color(SPARK, alpha))
		draw_circle(Vector2(1283-p.x, p.y), 26, Color(SPARK, alpha))
	for side in [-1,1]:
		var start := Vector2(642, 588)
		for branch in [0, 1, 2]:
			var end: Vector2 = [Vector2(642,369), Vector2(519,397), Vector2(401,533)][branch]
			var curve := Curve2D.new()
			curve.add_point(start - Vector2(40*branch,0), Vector2.ZERO, Vector2(0,-72))
			curve.add_point(end, Vector2(0,90) if branch < 2 else Vector2(113,0))
			var point := curve.sample(0, clampf((local-branch*0.065)/0.68, 0, 1))
			draw_circle(Vector2(642+side*(point.x-642),point.y), 7, Color("abffff",flash))


func _draw() -> void:
	draw_rect(Rect2(0,0,3168,1344), Color.WHITE)
	layer("border")
	for i in 17:
		var elapsed := time - 1.68 - (i%6)*0.047
		var pulse := maxf(0, 1-absf(elapsed-0.45)*2.2)
		layer("wire%d" % i, 1, Vector2.ZERO, smoothstep(0,0.72,elapsed), Color.WHITE.lerp(Color(0.45,1.5,1.4),pulse))
	var sparkle := smoothstep(2.0, 2.64, time)
	layer("chips", sparkle, Vector2(-36,12)*(1-sparkle))
	layer("lights", sparkle)
	var travel := roll_distance()
	var rotation_angle := travel / 515.0
	var roll := Transform2D(rotation_angle, CENTER + Vector2(travel, 0) - CENTER.rotated(rotation_angle))
	draw_set_transform_matrix(roll)
	layer("wheel")
	brain()
	face(roll)
	draw_set_transform(Vector2.ZERO)
	for i in 10:
		var start := 2.04 + i*0.085 if i < 8 else 2.88 + (i-8)*0.16
		var progress := smoothstep(start, start+0.48, time)
		layer("letter%d" % i, progress, Vector2(0, 48*(1-progress)))
	draw_rect(Rect2(0,0,3168,1344), Color(1,1,1,smoothstep(11.4,11.88,time)))
