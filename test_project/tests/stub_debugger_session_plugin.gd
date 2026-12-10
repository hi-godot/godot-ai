@tool
extends McpDebuggerPlugin

## State-machine tests supply synthetic session IDs, not engine-owned debugger
## sessions. Keep the real _setup_session/adoption/capture logic, replacing only
## native session lookup and signal wiring. Never connect these to the debugger UI.
var stopped_connections: Array[int] = []
var break_connections: Array[int] = []
var active_sessions: Array[int] = []


func _bound_session_is_active() -> bool:
	return _game_session_id in active_sessions


func _connect_session_stopped(session_id: int) -> void:
	stopped_connections.append(session_id)


func _connect_session_break_signals(session_id: int) -> void:
	break_connections.append(session_id)
