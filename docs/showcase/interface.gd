extends Node2D

const CYAN := Color("44f7ff")
const VIOLET := Color("ac92ff")
const RED := Color("ff4d64")
const GOLD := Color("ffac54")
const GREEN := Color("72ffb3")
const WHITE := Color("effbff")
const PALETTE := [CYAN, Color("ff48b3"), Color("ff644b")]
const INK := Color("030d20ee")
@onready var state := get_parent()
var font := ThemeDB.fallback_font
var heavy := FontVariation.new()



# Render the scale only once. Sampling a moving region of a single texture
# keeps the glyphs and ticks together at fractional pixel positions.
var compass := SubViewport.new()


func build_compass() -> void:
	compass.size = Vector2i(896, 64)
	compass.transparent_bg = true
	compass.disable_3d = true
	compass.render_target_update_mode = SubViewport.UPDATE_ONCE
	add_child(compass)
	var tape := Node2D.new()
	compass.add_child(tape)
	tape.draw.connect(func():
		for i in range(-27, 28):
			var x := 448 + i * 16
			var height := 15 if i % 4 == 0 else 7
			tape.draw_rect(Rect2(x-1, 4, 2, height), Color(WHITE, 0.9))
			if i % 8 == 0:
				var bearing: String = ["SW", "W", "NW", "N", "NE", "E", "SE"][(i+24)/8]
				var color := CYAN if i == 0 else WHITE
				tape.draw_string(heavy, Vector2(x-40, 46), bearing, HORIZONTAL_ALIGNMENT_CENTER, 80, 21, color)
	)


func heading(t: float) -> float:
	return 32.0 * sin(TAU * t / state.PERIOD)


func draw_compass(t: float) -> void:
	var offset := heading(t) * 128.0 / 45.0
	var texture := compass.get_texture()
	var edges := [-280, -230, 230, 280]
	var fades := [Color(WHITE, 0), WHITE, WHITE, Color(WHITE, 0)]
	for i in 3:
		var left: int = edges[i]
		var right: int = edges[i+1]
		var u := (448.0 + left + offset) / 896.0
		var v := (448.0 + right + offset) / 896.0
		draw_polygon(
			[Vector2(800+left, 40), Vector2(800+right, 40), Vector2(800+right, 104), Vector2(800+left, 104)],
			[fades[i], fades[i+1], fades[i+1], fades[i]],
			[Vector2(u,0), Vector2(v,0), Vector2(v,1), Vector2(u,1)], texture)
	draw_colored_polygon([Vector2(788,23), Vector2(812,23), Vector2(800,38)], CYAN)


func _ready() -> void:
	heavy.base_font = font
	heavy.variation_embolden = 0.68
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	build_compass()


func label(x: float, y: float, s: String, size: int, ink := WHITE, align := 0) -> void:
	var face := heavy if size >= 18 else font
	if align:
		x -= face.get_string_size(s, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x * align * 0.5
	draw_string(face, Vector2(x,y), s, HORIZONTAL_ALIGNMENT_LEFT, -1, size, ink)


func stroke(a: Vector2, b: Vector2, c: Color, width := 2.0) -> void:
	draw_line(a,b,c,width,true)


func panel(x: int, y: int, w: int, h: int, c: Color) -> void:
	var p := PackedVector2Array([Vector2(x,y+18),Vector2(x+18,y),Vector2(x+w-72,y),Vector2(x+w-60,y+10),
		Vector2(x+w,y+10),Vector2(x+w,y+h-22),Vector2(x+w-22,y+h),Vector2(x,y+h),Vector2(x,y+18)])
	draw_colored_polygon(p, INK)
	draw_polyline(p, Color(c,0.12), 8,true)
	draw_polyline(p, Color(c,0.8), 2,true)
	draw_polyline(p.slice(0,3),c,4,true)
	stroke(Vector2(x,y+h-34),Vector2(x,y+h),c,5)
	for i in 4:
		var a := Vector2(x+w-52+i*12,y+3)
		stroke(a,a+Vector2(6,-8),c,6)


func meter(y: int, title: String, value: float, tint: Color) -> void:
	label(66,y+9,title,24,tint)
	label(442,y+11,"%02d" % roundi(value),32,WHITE,2)
	for i in 20:
		var p := Vector2(127+i*12.3,y-11)
		var fraction := clampf(value/5-i,0,1)
		stroke(p+Vector2(-5,22),p,Color(tint,0.17),9)
		if fraction>0:
			stroke(p+Vector2(-5,22),p,Color(tint,0.16*fraction),15)
			stroke(p+Vector2(-5,22),p,Color(tint,fraction),9)


func vitals(t: float) -> void:
	panel(38,36,432,197,CYAN)
	label(65,76,"//  V I T A L S",19,CYAN)
	label(444,76,"BIO LINK   07",16,Color("a0d8e0"),2)
	stroke(Vector2(64,90),Vector2(443,90),Color(CYAN,0.3))
	var hits := int(t>=0.83)+int(t>=4.83)
	var damage := fposmod(t-0.83,4.0)
	meter(128,"HP",68+4*t-hits*16,RED.lerp(CYAN,smoothstep(0.13,0.94,damage)))
	meter(184,"SH",44+3*t-24*int(t>=2.6)+state.shield_boost,VIOLET)
	if damage < 0.32:
		draw_rect(Rect2(0,0,1600,900),Color(RED,0.17*(1-damage/0.32)))


func radar(t: float) -> void:
	var origin := Vector2(1402,210)
	var sweep := t*TAU/4.0-PI
	panel(1242,36,320,348,CYAN)
	label(1266,75,"//  M I N I M A P",18,CYAN)
	label(1537,75,"500 M",16,WHITE,2)
	for i in 72:
		var v := Vector2.from_angle(i*TAU/72)
		stroke(origin+v*128,origin+v*(119 if i%6==0 else 125),Color(CYAN,0.65),2)
	for r in [40,80,112]:
		draw_arc(origin,r,0,TAU,96,Color(CYAN,0.32),1.5,true)
	for i in 8:
		stroke(origin,origin+Vector2.from_angle(i*PI/4)*112,Color(CYAN,0.24),1)
	for i in 48:
		stroke(origin,origin+Vector2.from_angle(sweep-0.014*i)*112,Color(CYAN,(48-i)*0.003),2)
	stroke(origin,origin+Vector2.from_angle(sweep)*112,CYAN,2.5)
	for point in state.CONTACTS:
		var pos: Vector2 = origin+point
		var flare := maxf(0,1-fposmod(sweep-point.angle(),TAU))
		var tint := RED if point.y>0 else CYAN
		draw_circle(pos,9+9*flare,Color(tint,0.12+0.21*flare))
		draw_circle(pos,4+3*flare,tint)
		draw_circle(pos,2,WHITE)
	draw_set_transform(origin,deg_to_rad(heading(t)))
	draw_colored_polygon([Vector2(0,-15),Vector2(-10,10),Vector2(0,6),Vector2(10,10)],WHITE)
	draw_set_transform(Vector2.ZERO)
	label(1402,363,"N E O N    /    S E C T O R   0 7",16,WHITE,1)


func credits(t: float) -> void:
	var debit := smoothstep(1.7,2.2,t)
	var reward := smoothstep(3.44,3.91,t)
	var reset := smoothstep(6.5,7.25,t)
	var value := roundi(7029-264*debit+2989*reward-2725*reset)
	var tint := GOLD
	if (debit>0 and debit<1) or (reset>0 and reset<1):
		tint = RED
	if reward>0 and reward<1:
		tint = GREEN
	panel(1242,410,320,92,GOLD)
	label(1264,466,"CREDITS",21,GOLD)
	label(1538,473,"%d,%03d" % [value/1000,value%1000],46,tint,2)


func log_panel() -> void:
	panel(38,616,432,246,GREEN)
	label(64,655,"//  SYSTEM LOG",20,GREEN)
	stroke(Vector2(64,670),Vector2(443,670),Color(GREEN,0.32))
	var lines: Array = state.log_lines
	var shift := 27.0*(1.0-smoothstep(0,0.18,state.clock-lines[-1][2]))
	for i in mini(6,lines.size()):
		var entry: Array = lines[-1-i]
		var y := 810-i*27+shift
		if y<699 or y>822:
			continue
		var alpha := lerpf(0.44, 1.0, clampf((y-702)/108,0,1))
		alpha *= smoothstep(699,706,y)*(1.0-smoothstep(811,822,y))
		label(64,y,entry[0],18,Color(WHITE,alpha*0.75))
		label(168,y,entry[1],20,Color(GREEN,alpha))
	label(64,844,">  _" if fmod(state.clock,0.8)<0.52 else ">",18,GREEN)


func ability(i: int) -> void:
	var age: float = state.age[i]
	var ratio := minf(1.0,age/state.RECHARGE[i])
	var ready := ratio>=1
	var color: Color = PALETTE[i]
	var lift := 8.0 if state.hover == i else 8.0*(1.0-smoothstep(0.9,1.0,ratio))
	var kick := 1.0-smoothstep(0,0.28,age)
	var center: Vector2 = state.center(i)+Vector2(0,18*kick-lift)
	var size := 1.0-0.13*kick
	draw_set_transform(center,0,Vector2(size,size))
	draw_circle(Vector2.ZERO,66,INK)
	draw_circle(Vector2.ZERO,63,Color(color,0.10+kick*0.8))
	draw_circle(Vector2.ZERO,64,Color(color,0.49),false,2,true)
	draw_circle(Vector2.ZERO,54,Color(color,0.26),false,5,true)
	draw_arc(Vector2.ZERO,54,-PI/2,TAU*ratio-PI/2,84,color,5,true)
	if age < 0.48:
		draw_circle(Vector2.ZERO,60+age*105,Color(color,1-age/0.48),false,4,true)
	var ink := color if ready else Color(color,0.48)
	match i:
		0:
			draw_polyline([Vector2(-32,1),Vector2(-16,1),Vector2(-8,-22),Vector2(3,19),Vector2(12,-8),Vector2(18,1),Vector2(31,1)],ink,5,true)
		1:
			draw_polyline([Vector2(0,-26),Vector2(22,-17),Vector2(18,8),Vector2(0,25),Vector2(-18,8),Vector2(-22,-17),Vector2(0,-26)],ink,5,true)
			stroke(Vector2(0,-14),Vector2(0,11),ink,4)
		2:
			for j in [-13,6]:
				draw_polyline([Vector2(j-9,-20),Vector2(j+9,0),Vector2(j-9,20)],ink,6,true)
	draw_set_transform(Vector2.ZERO)
	var key := ["Q","E","R"][i] as String
	var text := key if ready else "%.1f" % maxf(0.1,state.RECHARGE[i]-age)
	draw_rect(Rect2(center+Vector2(-26,41),Vector2(52,33)),color if ready else INK)
	label(center.x,center.y+66,text,23,INK if ready else WHITE,1)
	label(center.x,center.y+101,"ARMED" if ready else "COOLDOWN",18,color,1)


func _draw() -> void:
	var t := fmod(state.clock,state.PERIOD)
	for i in range(0,900,5):
		draw_rect(Rect2(0,i,1600,1),Color(0,0,0.04,0.10))
	vitals(t)
	radar(t)
	credits(t)
	log_panel()
	for i in 3:
		ability(i)
	draw_compass(t)
	for i in 4:
		var dir := Vector2.from_angle(i*PI/2)
		stroke(Vector2(800,450)+dir*15,Vector2(800,450)+dir*31,Color("11213c"),5)
		stroke(Vector2(800,450)+dir*15,Vector2(800,450)+dir*31,WHITE,2)
	draw_circle(Vector2(800,450),4,WHITE)
	draw_rect(Rect2(1190,778,384,89), Color("030d20d9"))
	stroke(Vector2(1573,778),Vector2(1573,867),CYAN,3)
	label(1556,814,"PULSE    /    BARRIER    /    SURGE",18,WHITE,2)
	label(1556,848,("MANUAL" if state.manual else "AUTO")+"   /   SPACE TO SWITCH",18,CYAN,2)
