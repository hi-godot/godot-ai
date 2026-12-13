extends Node2D

@onready var state := get_parent()
const ORIGIN := Vector2(800, 521)


func _draw() -> void:
	var time: float = state.clock
	var surge := maxf(0, 1.0-state.age[2]/1.2)
	var motion := time*1.5 + 1.0 - surge*surge
	for i in 18:
		var x := fposmod(time*100*(1+i%3) + 253*i, 1800.0)-100
		var y := 110 + (151*i)%374
		var tint := Color("ff69ac") if i%2 else Color("83fcff")
		if i%2:
			x = 1600-x
		draw_line(Vector2(x,y), Vector2(x+(30 if i%2 else -30), y), Color(tint,0.42),2)
		draw_rect(Rect2(x-3,y-1,7,3), tint)
	draw_polygon([Vector2(0,521),Vector2(1600,521),Vector2(1600,900),Vector2(0,900)],
		[Color("703262"),Color("703262"),Color("04091b"),Color("04091b")])
	for side in [-1,1]:
		var edge := Vector2(side*1750,380)
		var neon := Color("2de8ff") if side<0 else Color("ff3183")
		draw_colored_polygon([ORIGIN, ORIGIN+edge, ORIGIN+Vector2(edge.x, -65)], Color("131329"))
		for lane in [0.25,0.7,0.74,0.96,1.0]:
			draw_line(ORIGIN,ORIGIN+Vector2(edge.x*lane,380),Color("4e5281"),2,true)
		for j in [0.08,0.3,0.75]:
			var point := Vector2(edge.x,j*380)
			draw_line(ORIGIN,ORIGIN+point,Color(neon,0.15),13,true)
			draw_line(ORIGIN,ORIGIN+point,neon,3,true)
		for i in 20:
			var z := 1.0/(1.0+i-fmod(motion,1))
			var p := ORIGIN+Vector2(edge.x,30)*z
			draw_line(p, p+Vector2(0,350)*z,Color("111128"),34*z,true)
			draw_line(p, p+Vector2(0,180)*z,neon,10*z,true)
			var lane := Vector2(side*804,380)
			draw_line(ORIGIN+lane*z,ORIGIN+lane/(1.0/z+0.42),Color("eec6ed"),10*z,true)
		for i in 55:
			var k := fposmod(i*0.618+motion*0.24,1.0)
			var ray := Vector2(side*(42+(i*293)%800),380)
			draw_line(ORIGIN+ray*k*k,ORIGIN+ray*k*k*(1.03+surge*0.55),Color(neon,0.24+0.6*surge),1+3*k,true)
	var pulse: float = state.age[0]
	if pulse < 0.9:
		draw_arc(ORIGIN, 12+800*pulse, 0, TAU, 160, Color(0.2,1,1,0.65-pulse*0.7), 4,true)
	var barrier: float = state.age[1]
	if barrier < 0.85:
		for i in 4:
			draw_arc(ORIGIN, 245+i*16+barrier*70, PI*1.07, PI*1.93, 18, Color(1,0.16,0.65,0.51-0.6*barrier), 4,true)
