@tool
extends Animation
## Counts every load of a resource carrying this script, so a test can prove
## that a refused audio stream was never loaded (a released resource leaves
## no cache entry, so the cache cannot show that).

const COUNTER := &"mcp_audio_load_probe_count"


func _init() -> void:
	Engine.set_meta(COUNTER, int(Engine.get_meta(COUNTER, 0)) + 1)
