extends Node2D

# Draw the static skyline once. Moving lights and the road live on Transit.
var rng := RandomNumberGenerator.new()
var bloom := GradientTexture2D.new()


func _ready() -> void:
	bloom.fill = GradientTexture2D.FILL_RADIAL
	bloom.fill_from = Vector2(0.5, 0.5)
	bloom.fill_to = Vector2(1, 0.5)
	bloom.width = 512
	bloom.height = 512
	bloom.gradient = Gradient.new()
	bloom.gradient.offsets = PackedFloat32Array([0, 0.24, 0.58, 1])
	bloom.gradient.colors = PackedColorArray([Color.WHITE, Color(1,1,1,0.55), Color(1,1,1,0.12), Color.TRANSPARENT])


func halo(x: float, y: float, w: float, h: float, color: Color) -> void:
	draw_texture_rect(bloom, Rect2(x-w, y-h, 2*w, 2*h), false, color)


func tower(x: float, top: float, w: float, layer: int) -> void:
	var ink := Color(["563879", "282957", "121832", "070d20"][layer])
	var neon := Color(["38efff", "7282ff", "ff3686", "ff804e"][rng.randi_range(0,3)])
	var bright := [0.3, 0.5, 0.8, 1.0][layer] as float
	var step := 3 + layer * 2
	var spine := x + w * (0.75 if x < 800 else 0.25)
	draw_rect(Rect2(x, top, w, 610-top), ink)
	draw_rect(Rect2(spine, top, x+w-spine, 610-top), Color(0,0,0.13,0.38))
	draw_rect(Rect2(x+w*0.14, top-w*0.13, w*0.47, w*0.13+1), ink)
	if rng.randf() < 0.58:
		var mast := top - w*rng.randf_range(0.2, 1.1)
		draw_line(Vector2(spine, top), Vector2(spine, mast), ink, 2)
		draw_circle(Vector2(spine, mast), 2, Color("ff426d"))
		halo(spine, mast, 16, 16, Color(1,0.05,0.22,0.68))
	var bank := rng.randi_range(3, 10)
	for row in range(int(top)+step, 595, step):
		if row % bank == 0 or rng.randf() < 0.28:
			continue
		var color := neon if rng.randf()<0.5 else Color("a7baff")
		for col in range(int(x)+3, int(x+w)-step, step):
			if rng.randf() < 0.42:
				draw_rect(Rect2(col, row, step*0.62, step*0.35), Color(color, rng.randf_range(0.12,0.88)*bright))
	if layer > 0:
		var end := minf(587, top+rng.randf_range(40, 240))
		draw_rect(Rect2(spine, top, 2, end-top), Color(neon, bright))
		draw_rect(Rect2(x, top, w, 2), Color(neon, bright))
		halo(spine, top, 48, 38, Color(neon, 0.4))
		if w>65:
			for i in 4:
				draw_rect(Rect2(x,top+15+i*6,w*0.68,3), Color(neon,0.85))
			halo(x+0.3*w,top+25,w,45,Color(neon,0.32))


func _draw() -> void:
	rng.seed = 4032
	draw_polygon([Vector2.ZERO, Vector2(1600,0), Vector2(1600,600), Vector2(0,600)],
		[Color("050c24"), Color("050c24"), Color("824084"), Color("824084")])
	halo(854, 420, 780, 490, Color("fb4385"))
	halo(802, 435, 370, 330, Color("ff8861"))
	for i in 450:
		draw_circle(Vector2(rng.randf()*1600, rng.randf()*380), rng.randf_range(0.4,1.6), Color(0.7,0.88,1,rng.randf()*0.7))
	for y in range(-136, 137):
		if y>0 and y % 16 < y/17.0:
			continue
		var dx := sqrt(137*137-y*y)
		draw_rect(Rect2(812-dx,324+y,dx*2,1.2), Color("ffefba").lerp(Color("ff396d"), (136+y)/272.0))
	for i in 62:
		var y := rng.randf_range(140,460)
		halo(rng.randf()*1600, y, rng.randf_range(60,510), rng.randf_range(2,18), Color(0.2,0.1,0.42,0.24))
	for layer in 4:
		var x := -80.0
		while x<1600:
			var w := rng.randf_range(15,45)*(1+layer*0.7)
			var distance := absf(x+w/2.0-800)/800.0
			var top := 472.0+layer*32 - (0.12+distance)*rng.randf_range(120, 400+layer*60)
			tower(x, top, w, layer)
			x += w + rng.randf_range(0,layer*layer*20)
		halo(800, 523, 920, 160, Color(0.45,0.36,1,0.38))
	halo(800, 535, 540, 125, Color("fc528c"))
	halo(800, 522, 200, 45, Color("ffcb98"))
	for side in [-1,1]:
		for j in 3:
			var wire := PackedVector2Array()
			for i in 81:
				var u := i/80.0
				wire.append(Vector2(800+side*(304+540*u), 359+j*12+135*sin(u*PI)-u*124))
			draw_polyline(wire, Color("0d1028"), 2, true)
