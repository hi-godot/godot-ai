# Changelog

User-facing changes in Godot AI, newest first. Every GitHub Release links to
this file at the release's exact source commit, and its "What's Changed"
section lists every merged pull request; this file keeps the part worth
reading. Release engineering: [docs/releasing.md](releasing.md).

## Unreleased

### Added

- Import a sprite or sprite sheet in one step. `resource_manage(op="sprite_import")`
  saves a PNG from a link or from your project, builds the `SpriteFrames`, and
  puts it on a node with sharp pixels. It works with art from any source.
- **Partners** tab in Clients & Tools, for Sprite Fusion, which sponsors Godot AI.
  It shows how to connect its pixel art generator to your AI client. One line in
  the dock points to it, marked **Sponsored**, and closing that line hides it for
  good. Your agent hears about Sprite Fusion only after you connect it, and you
  can switch that off. Nothing about it is added to telemetry.

### Fixed

- On Godot 4.8, adding or removing an autoload through Godot AI can be undone
  again. Godot 4.8 stopped recording these changes itself, so Undo skipped them
  and a failed batch left them in place.
- If your uv is too old, the dock now says so at once, offers **Set Up for Me**,
  and shows how to update your own copy. Versions before 0.7 went unnoticed, and
  the start failed after 15 seconds with "The launched process identity could
  not be captured". Your own uv is left alone, and the server starts by itself
  once uv is new enough
  ([#1477](https://github.com/hi-godot/godot-ai/issues/1477)).

## 4.6.8 (2026-12-28)

### Added

- **Set Up for Me** in the dock, for a first run without uv. It downloads one
  exact uv version from PyPI, checks it against the checksum in the signed
  plugin, keeps it in a Godot AI folder for your user account, and starts the
  server. It runs no install script, needs no terminal or admin rights, and
  leaves `PATH` and any uv you already have alone
  ([#1472](https://github.com/hi-godot/godot-ai/issues/1472)).

### Improved

- If uv is missing on first run, the dock now shows the install command for
  your system with a **Copy** button, and the server starts by itself when you
  return to Godot. Before, nothing started until you clicked **Reload Plugin**.
  On Windows, uv installed with WinGet or Scoop is now found without
  restarting Godot ([#1472](https://github.com/hi-godot/godot-ai/issues/1472)).

### Fixed

- Turning telemetry off now also applies to a server started later in the same
  editor session, for example with **Restart**. Before, that server could still
  send its startup event until the editor connected to it.

## 4.6.7 (2026-12-27)

### Fixed

- An older server left running for an AI app is now replaced on any start,
  not only the first one after an update. Before, closing Godot before an
  update finished, or installing it by hand, ended in "Port … is in use by
  godot-ai" and a click on **Replace Server…**. A server that another editor
  uses, that doesn't answer, or that has another WebSocket port or other
  excluded tools still waits for that click
  ([#1467](https://github.com/hi-godot/godot-ai/issues/1467)).
- On macOS and Linux, a server told to stop while it is still starting now
  always stops. Before, the request could be lost and the server kept running
  ([#1469](https://github.com/hi-godot/godot-ai/issues/1469)).

## 4.6.6 (2026-12-26)

### Fixed

- Updating no longer mistakes this editor's own server for another editor's.
  This happened when Godot was reopened, or the plugin reloaded, while an AI
  app was connected. The dock then said "Another editor is still running",
  moved to temporary ports, and left the AI app on the old server. Now the
  old server is replaced on the same ports unless another editor is using it
  ([#1463](https://github.com/hi-godot/godot-ai/issues/1463)).

## 4.6.5 (2026-12-26)

### Fixed

- Updating now also moves an AI app whose settings were left at an older
  4.x version. Before, an app that missed one update, or that another
  project on the same port had already updated, was skipped at every later
  update until you clicked **Reconfigure**.
- After an update within 4.x, an AI app set to another port is listed with
  that port instead of "client setup needed". Its settings are still left
  alone.
- `script_patch` and `shader_patch` can edit several lines of a file saved
  with Windows line endings when the caller sends plain newlines, and the
  reverse. The file keeps its own line endings. Before, this failed with
  "old_text not found". A file that mixes both kinds still needs an exact
  match.
- When a patch does not match, the error now says whether only the
  indentation differs, and on which line, or whether the new text is already
  there. `test_run` given a test file name now answers with the suite's name.
- `filesystem_manage` can move, rename and remove images, sounds and other
  assets over 256 KiB, alone or inside a folder. Before, any such file was
  refused with `DISCOVERY_OWNER_TOO_LARGE`
  ([#1359](https://github.com/hi-godot/godot-ai/issues/1359)).
- `editor_screenshot(source="game")` answers at once when a script error has
  paused the game. It returns the last frame the game drew, or the error if
  it drew none. Before, it could wait 8 seconds and fail
  ([#1358](https://github.com/hi-godot/godot-ai/issues/1358)).
- A game command whose input makes the game fail or quit now says so within
  about half a second instead of timing out after 10 seconds, or 30 for
  `input_sequence`. A screenshot of a game that stops while starting no
  longer waits 20 seconds.

## 4.6.4 (2026-12-25)

### Fixed

- After an update, the editor no longer stops at "Incompatible server on
  port N" when an AI app had started the server it was using. It replaces
  that server and both reconnect. If another editor is also connected to
  the server, it still asks first.

## 4.6.3 (2026-12-25)

### Fixed

- Moving, renaming or removing several files at once no longer fails with
  `MUTATION_BUSY` when the calls come through the same server. They now
  wait their turn, up to 60 seconds, with up to eight calls waiting per
  editor and 24 across all editors. A call past any of these limits is
  sent at once and can still be refused.
- If the editor disconnects while one of these calls is waiting, the call
  is not sent. It fails with an error that says nothing was changed and
  that it can be retried.

### Changed

- [Telemetry](TELEMETRY.md) for blocked server starts now includes the
  reason, whether it followed an update, whether the plugin was already
  recovering, and roughly how long it lasted. Every field is a fixed word
  or a flag. The existing opt-out applies.

## 4.6.2 (2026-12-15)

### Added

- `node_set_property` warns when a node has no owner or a property lacks
  storage usage, so you can check whether the edit will survive a save.
- Use `game_manage` to start and stop profiling a running game, check
  capture status, and inspect script costs, rendering times and monitors.
  A capture shares the editor's profiler controls. Stop it before using
  the Profiler panel.
- Use `scene_manage(op="inherit")` to create a scene that inherits from a
  saved base. Unsaved scenes and edits in global undo history block
  creation. Preserve embedded resource edits in their owning scenes
  before restarting the editor to clear global history.

### Fixed

- Undoing a signal disconnect restores the original callable, bound
  arguments and connection flags so saved connections survive a reopen.
- GridMap cell writes and fills reject orientations outside 0 through 23
  before changing any cells or adding an undo action.
- Reloading the plugin keeps the server running while an attached client
  holds a live lease. This avoids interrupting other clients during reload.
- Creating environments with a procedural sky no longer leaks OpenGL
  textures when the Compatibility renderer releases the sky before drawing.
- If a game evaluation fails while you switch editors, Godot AI resumes
  the debugger session that received the request. Compile errors in
  dependencies keep their original file and line numbers.
- Large scenes can now be moved or renamed without their own UID
  blocking the operation. Removing a file or folder ignores references
  inside the files being removed. References from outside still count.
- OpenCode configuration now stops before writing if a legacy setting
  is malformed or an old entry cannot be removed safely.

### Changed

- When a node or property is missing, or the editor confirms it is busy
  importing or playing, selected errors now suggest a read-only check in
  the same editor. The caller decides whether to retry.
- Game commands, screenshots and file operations report more specific
  reasons for failures, including timeouts and oversized files that may
  reference a target. When a large file contains both a matching filename
  and a matching UID, the scan now reports the UID match even if it
  finds the filename first.
- [Telemetry](TELEMETRY.md) now covers blocked server starts, update
  attempts, the server HTTP port and attach startup failures. The existing
  opt-out applies.

## 4.6.1 (2026-12-13)

### Fixed

- Updating one of two editors that share a server now leaves the other
  editor connected. The updated editor uses temporary ports for the session,
  even after a plugin reload. If no pair is free, you can retry without
  changing your AI apps’ settings.
- The dock focuses on clients set up for this editor. Open **Clients & Tools**
  to see all clients, switch an app with **Use With This Editor**, or follow
  manual setup instructions for apps such as Zed.

### Known issues

- To change ports, use the Godot AI dock. Temporary ports and saved port
  overrides from a v3 upgrade can take precedence over Editor Settings.
- If another update in the same session leaves an older server on the
  temporary ports, you may need to choose **Replace Server…** in the dock.

## 4.6.0 (2026-12-13)

### Changed

- New installs use HTTP port `8642` to avoid conflicts with development
  servers on `8000`. Upgrades keep your saved ports.
- **Keep this project's clients up to date** is on for new installs. Godot AI
  repairs supported client entries when you change ports or settings.
  Upgrades keep your saved preference.
- Configure clients individually in **Clients & Tools**. **Configure All**
  is gone. If another editor is using a client, choose **Use With This
  Editor** to move it. Automatic repair leaves that client alone.
- Turn on **Developer mode** to see the MCP log and per-request output.
  Drag the divider above the log to resize it. The dock remembers the height.
- The dock fits narrower panels and uses the editor theme. Status icons
  distinguish states by shape as well as color.

### Fixed

- Updating Godot AI no longer silently replaces another editor's server.
  The update banner groups clients that need the same follow-up.
- On Windows, **Configure** now finds Claude Desktop's migrated
  `Claude-Data` settings and preserves existing servers.

### Known issue

- In macOS stress tests, some commands timed out while the screen was
  locked. The same workloads completed with App Nap disabled for the test
  editors. The cause is still under investigation.

## 4.5.3 (2026-12-07)

### Fixed

- A failed `game_eval` no longer freezes a debug-build game. Eval code that
  failed to parse, or raised a runtime error, parked the game at the
  engine's debugger break, and every later `game_eval` answered
  `EVAL_GAME_NOT_READY` until someone pressed Continue in the Debugger
  panel. Eval code is now compiled in the editor first; code that fails to
  parse returns `EVAL_COMPILE_ERROR` and never reaches the game. The reply
  carries the parser's message and the line in your code whenever the
  editor captures them. After an eval raises a runtime error the plugin
  reports it and then resumes the game. The game's own script errors and
  breakpoints you set stay parked, except a breakpoint on the eval's own
  path, which the resume passes
  ([#1349](https://github.com/hi-godot/godot-ai/pull/1349)).
- A `game_eval` sent to a game that is already parked at a debugger break
  now says so, with the break's reason, instead of saying the game is
  backgrounded or frozen
  ([#1349](https://github.com/hi-godot/godot-ai/pull/1349)).

### Changed

- `EVAL_GAME_NOT_READY` now names its cause in `error.data.sub_code`:
  `GAME_NOT_READY_BREAK`, `GAME_NOT_READY_LAUNCHING`,
  `GAME_NOT_READY_NOT_LIVE`, `GAME_NOT_READY_NO_HELPER`,
  `GAME_NOT_READY_NO_RUN`, `GAME_NOT_READY_RUN_ENDED`,
  `GAME_NOT_READY_RUN_CHANGED`, `GAME_NOT_READY_SESSION_GONE`,
  `GAME_NOT_READY_LIVENESS_TIMEOUT` or `GAME_NOT_READY_LOOP_STALLED`. The
  top-level code is unchanged
  ([#1354](https://github.com/hi-godot/godot-ai/pull/1354)).

## 4.5.2 (2026-12-06)

### Fixed

- `filesystem_manage` move, rename and remove are no longer refused because
  an unrelated script or text resource in the project is over 256 KiB. Such
  a file is now searched in pieces for each affected file's name and
  `uid://` text, and one that contains neither is skipped. One that
  contains either still refuses with `DISCOVERY_OWNER_TOO_LARGE`, as does
  an affected file whose name is not ASCII. A large file written within
  the last three seconds returns `DISCOVERY_CHANGED`; retry
  ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).
- The 10,000-entry discovery limit for move, rename and remove now counts
  only folders, scripts, shaders, scenes, resources and the affected files.
  Images, other assets and their `.import`/`.uid` sidecars elsewhere in
  the project no longer count, so asset-heavy projects stop hitting it. A
  separate limit of 50,000 entries of any kind applies, and a project whose
  first listing is still running after 10 seconds is refused then instead
  of at the 25-second deadline. These refusals return
  `DISCOVERY_ENTRY_LIMIT`, name the top-level folder (or the project root)
  holding the most entries listed so far, and suggest a `.gdignore` for a
  folder without game resources or making the change in the editor's
  FileSystem dock
  ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).

### Changed

- A move, rename or remove refused because the editor's UID cache does not
  map a file's UID to it now says which case it is. `DISCOVERY_UID_UNKNOWN`
  and `MUTATION_UID_UNKNOWN` are new and mean the editor has no record of
  the UID; the message suggests a scan, then an editor restart.
  `DISCOVERY_UID_UNRESOLVED` and `MUTATION_UID_NOT_AUTHORITATIVE` now mean
  only that the UID is registered to another file. `error.data` carries
  `uid` and `target`, `mapped_path` when the UID is registered elsewhere,
  and the referencing `owner` on the discovery refusals. No operation is
  refused or allowed that was not before
  ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).

## 4.5.1 (2026-12-05)

### Fixed

- `filesystem_manage(op="scan")` no longer times out with
  `DEFERRED_TIMEOUT` when the scan reloads the plugin's own filesystem
  handler, which usually happened on the first or second scan after an
  update. The reload cancelled the scan's pending reply; the reply now
  survives it ([#1344](https://github.com/hi-godot/godot-ai/issues/1344)).
- OpenCode 2.x reads its servers from `mcp.servers`. Auto-configuration now
  writes that shape, with the required `protocol: "legacy"` pin, when the
  installed OpenCode is 2.0.0 or newer, and keeps the top-level
  `mcp.godot-ai` shape for older versions. Configure moves an existing
  plugin entry to the shape the installed version reads. After you upgrade
  OpenCode, run Configure once; the automatic repin after a Godot AI update
  also moves the plugin's own entry. Entries that start something else are
  refused, except the exact URL entry older plugins wrote (`type: "remote"`,
  a localhost URL ending in `/mcp`, no `command` or `headers`), which
  Configure replaces and the automatic repin leaves alone. Without an
  `opencode` CLI on PATH the version is unknown and a new config gets the
  V2 shape
  ([#1241](https://github.com/hi-godot/godot-ai/issues/1241)).

## 4.5.0 (2026-12-04)

### Added

- `test_run` finds suites in subdirectories of `res://tests/`, so tests can
  mirror a feature-based layout. Hidden directories and directories with a
  `.gdignore`, including `res://tests/` itself, are skipped. Load errors
  name the script by its path under
  `res://tests/`, and a second suite reusing a `suite_name()` is refused with
  both paths in `load_errors`
  ([#1233](https://github.com/hi-godot/godot-ai/issues/1233)).
- `game_manage(op="type_text")` types a string into the running game's
  focused control (LineEdit, TextEdit, chat boxes) as paired key events
  carrying Unicode codepoints, including non-ASCII text, newlines and tabs,
  with an optional Enter afterwards. It caps text at 4,096 characters and
  refuses control characters. `input_key` also takes a `unicode` value
  ([#1295](https://github.com/hi-godot/godot-ai/issues/1295)).
- `scene_manage(op="instantiate")` places a saved scene under an editable
  parent and returns the new node's path. It keeps the scene's own layout
  unless a local or world transform is given, and the placement is one undo
  step. A scene that would contain itself, or whose dependencies are
  missing, is refused ([#1273](https://github.com/hi-godot/godot-ai/pull/1273)).
- `animation_manage` has two new track operations. `add_bezier_track` adds a
  curve for a scalar property or component, with in and out handles on each
  key. `add_audio_track` places timed sound cues, with optional start and
  end offsets, on an AudioStreamPlayer, AudioStreamPlayer2D or
  AudioStreamPlayer3D ([#1270](https://github.com/hi-godot/godot-ai/pull/1270), [#1266](https://github.com/hi-godot/godot-ai/pull/1266)).
- `animation_manage` `add_property_track` and `create_simple` can animate
  properties of a node's assigned resources, such as
  `material_override:albedo_color` or only its alpha with
  `material_override:albedo_color:a`. Keys are converted to the property's
  type ([#1274](https://github.com/hi-godot/godot-ai/pull/1274)).
- `audio_manage` creates and reads native `AudioStreamInteractive` scores.
  `interactive_create` saves one from 1 to 63 named clips,
  `interactive_get` reads its clips and entry clip, and `interactive_switch`
  queues a clip on a player already playing in the editor. Transitions use
  Godot's default ([#1269](https://github.com/hi-godot/godot-ai/pull/1269)).
- `resource_manage(op="multimesh_set_instances")` replaces the transforms,
  colors and custom data of a MultiMeshInstance3D, up to 4,096 instances, as
  one undo step ([#1289](https://github.com/hi-godot/godot-ai/pull/1289)).
- `resource_manage(op="mesh_surface_formats")` lists the primitive type and
  vertex channels of each surface on a placed MeshInstance3D without
  transferring geometry ([#1311](https://github.com/hi-godot/godot-ai/pull/1311)).
- `material_manage(op="inspect_surfaces")` reports, for each surface of a
  MeshInstance3D, the mesh's material, the surface override and which
  material Godot actually uses. The same data is available as the
  `godot://node/{path}/material_surfaces` resource ([#1287](https://github.com/hi-godot/godot-ai/pull/1287)).
- `camera_manage(op="check_framing")` tests the bounds of up to 16 meshes
  against a Camera3D's view volume and reports each as `contained`,
  `outside` or `possible_overlap`, with the planes involved. It does not
  account for occlusion or visibility layers ([#1263](https://github.com/hi-godot/godot-ai/pull/1263)).
- `csg_manage(op="bake_mesh")` saves the evaluated geometry of a CSG root as
  an ArrayMesh in a new `.res` or `.tres` file. The save is not undoable
  ([#1290](https://github.com/hi-godot/godot-ai/pull/1290)).
- `editor_screenshot(source="viewport_2d")` takes a `view_target` and frames
  that Control or Sprite2D even when the 2D view is panned elsewhere
  ([#1276](https://github.com/hi-godot/godot-ai/pull/1276)).
- `editor_screenshot` takes `show_grid` and `show_gizmos` to turn the 3D
  viewport's grid and gizmos on or off for one capture, and
  `editor_manage(op="viewport_overlays_get")` reads their current state
  ([#1278](https://github.com/hi-godot/godot-ai/pull/1278)).

### Security

- The editor and `godot-ai attach` no longer send the server's HTTP access
  token to a port before checking who is listening on it. Another local
  process that took the port while the server was down or starting could
  receive the token and, if the server then came up, call every tool. Status
  probes now prove the token with a keyed hash over a fresh challenge, in
  both directions, and do not carry it. A server from 4.4.2 or earlier
  cannot answer the proof. The editor uses the token with such a server only
  after the operating system confirms that the process listening on the
  port belongs to the current user, so updating with an AI client attached
  still replaces the old server. If it cannot confirm that, it reports an
  older server holding the port until that server is stopped or its AI
  client is quit. `godot-ai attach` from this version exits with
  `BACKEND_UNVERIFIABLE` against such a server. Running bridges from
  earlier versions keep working with the new server
  ([#1339](https://github.com/hi-godot/godot-ai/issues/1339)).

### Fixed

- After the editor's automatic re-probing gives up, it keeps checking every
  60 seconds, read-only, for a godot-ai server it can prove, and adopts it.
  A server that comes back later (`godot-ai attach`, a restart after a crash)
  no longer leaves the session dead until Restart. The check never launches,
  stops or replaces a process; the dock shows "watching..." while it runs
  ([#1294](https://github.com/hi-godot/godot-ai/issues/1294)).
- When the editor-launched `uvx` launcher dies before the server starts (an
  interpreter uv will not use, a dependency with no wheel under `--no-build`,
  a proxy or cache failure), the dock and editor log can now show its first
  meaningful line, for example
  `Launcher reported: error: Failed to build pyyaml==6.0.3`, instead of only
  `not_alive` capture attempts. The plugin finds it by re-running the same
  launcher once with `--version`, bounded to 10 seconds; the line appears
  only when that re-run also fails and prints something. The server's own
  spawn, output and lifetime are unchanged
  ([#1165](https://github.com/hi-godot/godot-ai/issues/1165)).
- `filesystem_manage` move, rename and remove refusals now say which check
  refused. They still return `INVALID_PARAMS`, and `error.data.sub_code` now
  names the refusal, for example `MUTATION_DESTINATION_EXISTS`,
  `MUTATION_SCENE_OPEN` or `MUTATION_PROJECT_SETTING_REFERENCE`. A move
  blocked by a literal-path reference also names that reference's kind, such
  as `MUTATION_PATH_REWRITE_EXT_RESOURCE` for an `ext_resource` header
  without the target's UID or `MUTATION_PATH_REWRITE_SCRIPT_LITERAL` for a
  `preload`/`load` path. Each such reference in `referenced_by` gains a
  matching `via` field. Discovery failures (`FILESYSTEM_DISCOVERY_FAILED`)
  carry a sub-code too, such as `DISCOVERY_EXPIRED` or
  `DISCOVERY_ENTRY_LIMIT`. Telemetry records these sub-codes for
  `filesystem_manage` only, never paths, names or sizes
  ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).
- A backend whose HTTP listener stops accepting connections (for example after
  a Windows Proactor accept failure) now shuts itself down cleanly and frees
  its HTTP and WebSocket ports and capability record, instead of staying alive
  in a half-dead state. On the editor side, a start probe whose port occupant
  is unproven (a capability record exists but the status probe did not
  complete, or Windows port discovery was unavailable) is now re-probed within
  the five-attempt recovery budget before settling in `BLOCKED`, without
  granting replacement authority
  ([#1292](https://github.com/hi-godot/godot-ai/issues/1292),
  [#1294](https://github.com/hi-godot/godot-ai/issues/1294)).
- Hardening from the pre-release security audit:
  - Animation property tracks can no longer key `script`, a resource's
    `resource_path`, `resource_name`, `resource_local_to_scene` or
    `resource_scene_unique_id`, or any property that holds a file path, such
    as `CompressedTexture2D.load_path`. Playing the animation in the editor
    would set them with no undo. Track paths, and the targets of animation
    presets, must now resolve inside the edited scene, and absolute track
    paths are refused. Paths that pass through a Node-valued property are
    checked on each property they reach, and paths that reach an object
    through a Dictionary or Array entry are refused.
  - Writes now also refuse a file whose `.uid` or `.import` sidecar path is a
    symlink or junction. The editor writes that sidecar after scanning the
    new file, and the write would follow the link.
  - `project_run` with `autosave` (the default) refuses when an unsaved open
    scene sits behind a link, since saving before running would write through
    it. `scene_save` already refused that scene. Pass `autosave=false` to run
    without saving.
  - `animation_manage(op="add_audio_track")` checks a stream's type from the
    editor's filesystem before loading it, so a resource that is not an
    `AudioStream` is refused without being loaded.
  - A `FASTMCP_HOST` variable left in the environment, for example by
    another FastMCP project, no longer moves the HTTP server off loopback.
    The server now passes its bind host explicitly: `127.0.0.1`, or the
    wider bind that `--allow-host` asks for. It also pins the FastMCP
    transport settings that `FASTMCP_STREAMABLE_HTTP_PATH`,
    `FASTMCP_SSE_PATH`, `FASTMCP_STATELESS_HTTP`, `FASTMCP_JSON_RESPONSE` and
    `FASTMCP_HTTP_HOST_ORIGIN_PROTECTION` could change. Without
    `--allow-host`, HTTP requests must also come from a loopback address
    (127.0.0.0/8, `::1` or IPv4-mapped loopback); other peers get 403.
    `--allow-host` remains the way to reach the server from the LAN
    ([#1316](https://github.com/hi-godot/godot-ai/issues/1316)).
  - A client entry whose `env` sets variables that change which Python or
    packages the launcher uses, or which certificates, package indexes or
    proxies it trusts, no longer reads as plainly configured. The status
    stays configured, because Configure keeps the user's `env`, but the dock
    row lists the variables and `client_status` returns them in a new
    `env_overrides` field. This covers `PYTHONPATH`, `PYTHONHOME`, `PATH`,
    `VIRTUAL_ENV`, `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, the proxy
    variables, and `UV_*` and `PIP_*` settings, in JSON, TOML (Codex, Grok),
    YAML (Hermes) and DeepSeek Harness entries
    ([#1321](https://github.com/hi-godot/godot-ai/issues/1321)).
  - `resource_manage` load or assign of a `.json` file under `user://` now
    refuses a path through a link, as `res://` already did. It also refuses
    any `user://` JSON while the project sets
    `application/config/use_custom_user_dir`, because that setting can point
    `user://` at another application's data folder. `user://` is not a
    sandbox against project settings
    ([#1317](https://github.com/hi-godot/godot-ai/issues/1317)).
  - The game debugger channel only accepts log batches and eval, screenshot
    and command replies from the debugger session of the game the run is
    bound to, and sends requests only to that session rather than the first
    active one. With several game instances running, one game could
    previously settle another's request or write into its log
    ([#1318](https://github.com/hi-godot/godot-ai/issues/1318)).
  - `scene_save` and `save_as` refuse when the scene references an external
    resource behind a link that the editor could write back, such as a
    `.tres` material or an animation. Saving a scene also saves its modified
    external resources, and that write would follow the link. The error
    names the resource. Scripts from linked folders are not affected
    ([#1320](https://github.com/hi-godot/godot-ai/issues/1320)).
  - A coverage screenshot restores an orthographic or frustum 3D viewport to
    its own projection instead of leaving it in perspective.
    `resource_manage(op="mesh_surface_formats")` refuses nodes outside the
    edited scene with `NODE_NOT_FOUND`. A staged resource save whose commit
    check returns a malformed result now removes its stage file and reports
    an internal error
    ([#1319](https://github.com/hi-godot/godot-ai/issues/1319)).

- Long-running `godot-ai attach` bridges no longer grow in memory while idle.
  On Windows they reached about 0.85 GiB each. The heartbeat, readiness probe
  and proxy now share one loopback TLS context instead of building one per
  request ([#1304](https://github.com/hi-godot/godot-ai/issues/1304)).

- On Windows, a client entry whose launcher path differs from the expected
  one only by `/` versus `\` no longer shows as misconfigured. Other
  platforms still compare the path exactly, and arguments are always
  compared exactly
  ([#1293](https://github.com/hi-godot/godot-ai/issues/1293)).

- Editor readiness now stays `importing` after a filesystem scan until Godot
  has registered the project's script classes, so `project_run` and writes
  no longer start against classes that are not registered yet. If the
  editor never reports the end of that window, readiness clears after 30
  seconds ([#1296](https://github.com/hi-godot/godot-ai/issues/1296)).

- On Windows, the dock now explains a `Port 8000 held by another process`
  block caused by an AI client packaged as an MSIX app, such as the Claude
  desktop app. The server that client starts can publish its private
  capability record in the package's own
  `%LOCALAPPDATA%\Packages\<package>\LocalCache\Local\godot-ai` folder, which
  a normally started editor cannot see. When the port is held, no readable
  record exists, and such a copy exists, the dock names the package and how
  to fix it: quit the client, make sure `%LOCALAPPDATA%\godot-ai` exists,
  delete the redirected folder, then restart. The plugin only checks that the
  file exists and never reads it. Records are still read from and written to
  the same place
  ([#1279](https://github.com/hi-godot/godot-ai/issues/1279)).

- Writes no longer follow a symlink or junction out of the project. A link
  inside the project that pointed elsewhere let `filesystem_manage`
  `write_text`, `script_create`, `script_patch`, scene create, save and save
  as, and shader validation scratch files land outside `res://`. Those writes
  now refuse any path that passes through a link, the rule remove, move and
  rename already followed. This includes links that point back inside the
  project, so tools can no longer write into a linked folder. Reads that
  return a file's contents refuse links the same way: `read_text`,
  `import_get`, script read and outline, shader get, visual shader graph
  reads, and `resource_manage` load or assign of a `.json` file. Addon or
  asset folders linked into a project can no longer be read as text through
  these tools. Opening scenes and loading other resources still go through
  links, as the editor does
  ([#1305](https://github.com/hi-godot/godot-ai/issues/1305)).
- Keep the runtime tools working when the plugin reloads while a game is
  running. The reloaded plugin adopted the game but waited for the helper's
  boot-time hello, which the game never sends twice, so `game_eval`, game logs
  and runtime input failed until the game was restarted. The helper's
  once-a-second activity beacon now stands in for it.
- Configuring Hermes Agent no longer corrupts `config.yaml` after Hermes has
  rewrapped the `args` list across several lines. Configure, Remove and the
  post-update client migration now replace only the lines of the `godot-ai`
  entry and keep every other server entry, comment and setting in the file
  byte-for-byte, so block lists, nested maps, inline comments and `|` text in
  other entries survive too. A wrapped `godot-ai` entry shows as needing
  Configure rather than as configured. A `godot-ai` entry the plugin cannot
  read safely is reported as an error, and Configure refuses to write the
  file; Remove can still delete that entry's lines. Files using YAML that
  Hermes itself never writes (anchors, `|+` text, several documents, tab
  indentation and similar) are left untouched with a message to configure
  Hermes manually
  ([#1258](https://github.com/hi-godot/godot-ai/issues/1258)).
- An open Script Editor tab now shows the new text after `script_create`,
  `script_patch` or `filesystem_manage` `write_text` changes the script. Before,
  the tab kept the old text until the editor window lost and regained focus,
  and saving the stale tab could write it back over the change. A tab with
  unsaved edits is left alone, so those edits are never discarded. Responses
  report what happened in a new `script_editor` field
  ([#1272](https://github.com/hi-godot/godot-ai/issues/1272)).
- Undoing `node_manage(op="delete")` now restores the ownership of the
  deleted node's descendants. Before, the children came back in the editor
  but could be dropped when the scene was saved ([#1261](https://github.com/hi-godot/godot-ai/pull/1261)).
- `editor_screenshot(view_target=...)` frames meshes that sit under a plain
  `Node` used for grouping. Before, such a target was framed as a one-unit
  box at the origin ([#1262](https://github.com/hi-godot/godot-ai/pull/1262)).
- A second debugger session attaching while a game is running no longer
  takes over the game tools or clears capture readiness. The session the run
  is bound to stays bound until the game stops or another run starts
  ([#1330](https://github.com/hi-godot/godot-ai/issues/1330)).
- A command that makes the editor do native work, such as saving a scene,
  could lose its reply and time out after the editor refreshed the plugin's
  scripts. Commands now run on the frame after they arrive
  ([#1334](https://github.com/hi-godot/godot-ai/pull/1334)).

### Changed

- Update the reviewed runtime dependency set to FastMCP/FastMCP-slim 4.2.6,
  httpx 0.29.0, httpx2/httpcore2 2.16.2, AnyIO 4.16.0, Pydantic 2.14.4 and
  Uvicorn 0.55.0, with a new dependency upload cutoff.

## 4.4.2 (2026-11-16)

### Fixed

- Start the server when uv's default interpreter is Python 3.15: every uvx
  launch now requests the supported range (`--python ">=3.11,<3.15"`)
  instead of whatever uv picks, which failed resolution under `--no-build`
  (#1244).
- Show uv older than 0.9.25 in the dock's Setup section with an update link.
  Those versions reject the launch policy's `--exclude-newer-package
  godot-ai=false` and every launch exited with code 2 (#1242).
- Accept comments in `opencode.jsonc`. Status, Configure and Remove read the
  tier with comments stripped; only a write that would drop comments from a
  tier holding the Godot AI entry is refused (#1235).

### Changed

- Update the reviewed runtime dependency set to FastMCP/FastMCP-slim 4.1.6,
  Pydantic 2.14.3, and websockets 17.4, with a new dependency upload cutoff.

## 4.4.1 (2026-11-02)

### Changed

- Update the reviewed runtime dependency set to HTTPX2/HTTPCore2 2.16.0,
  Pydantic 2.14.1, and Starlette 1.10.0. Keep exact version enforcement and
  a fixed dependency upload cutoff for reproducible startup.
- Update the pinned Python setup action to 7.1.0 in CI and release workflows.

## 4.4.0 (2026-11-02)

### Added

- Create and edit AnimationTree state machines, blend trees, and 1D/2D
  blend spaces. Attach existing AnimationLibrary resources to players and
  inspect or remove their libraries.
- Author audio buses, sends, effects, and playback settings, and export an
  AudioBusLayout snapshot.
- Patch existing resources while preserving their UID and refreshing held
  references. Dedicated SpriteFrames and TileSet atlas builders handle frame
  durations, atlas regions, tile coordinates, and multi-cell tiles.
- Read and change stored top-level import options, then reimport assets.
  Revision checks refuse stale edits, and failed imports report whether the
  settings were already saved.
- Write PackedByteArray properties, explicitly enable Editable Children on
  scene instances, and close scene tabs with explicit discard permission for
  unsaved changes.
- Request cinematic screenshot dimensions and save PNG output to the project
  without sending the image through MCP.
- Generate manual configuration for Qoder and QoderCN clients and read their
  commented settings without rewriting them.
- Opt-in automatic client repair updates eligible entries previously
  configured by this project. Manually changed, disabled, or ambiguously
  scoped entries require explicit configuration.
- Inspect who started a running game and how long ago input was observed.

### Fixed

- Local attach probes no longer initialize certificate stores or inherit
  proxy routing for authenticated loopback requests.
- Filesystem scans wait for native completion. Registered-script validation
  clears stale cold-load cache entries without losing class registration.
- Count-dependent resource properties accept dependent keys in either order.
  Unsupported nested resource values are refused before they can be silently
  discarded, and overwrites refresh existing references and omitted defaults.
- Typed node arrays preserve their declared element types, including custom
  node subclasses. Autoload registration updates the editor's compiler state
  and refuses empty scenes before registration.
- Instance edits that cannot survive saving are refused before writing.
  Camera follow validation checks both nodes, and undo history no longer frees
  an existing camera when a later action replaces its redo history.
- Cinematic framing respects camera offsets and hidden geometry. Screenshot
  responses fit the MCP response budget, and metal presets retain their
  metallic value after saving.
- Pi's stdio entry shape is recognized correctly. Calling project_run again
  while the game is already running reaches the existing no-op behavior.

### Maintenance and limits

- Release metadata fixes a dependency upload cutoff for production uv
  resolution and release qualification. Only godot-ai itself is exempt so
  the release can be uploaded after preparation. This limits later dependency
  drift; it does not replace artifact verification.
- Importer switching and imported subresource options remain unsupported.
  Animation IK and asset-specific validation remain extension work. Lightmap
  baking still needs a supported Godot editor API.

## 4.3.1 (2026-10-23)

### Security

- The server's FastMCP pin moves from 4.0.10 to 4.1.3, which fixes two
  FastMCP advisories: authorization skipped for transformed components
  ([GHSA-7xgj-8392-5q4r](https://github.com/advisories/GHSA-7xgj-8392-5q4r))
  and OAuth client-credentials providers without issuer binding
  ([GHSA-vqqp-x5qm-5qp4](https://github.com/advisories/GHSA-vqqp-x5qm-5qp4)).
  Godot AI configures neither feature, so its exposure was low, but installs
  no longer carry the affected code. The `mcp`/`mcp-types` (2.3.0) and
  `websockets` (17.3) pins move with it ([#1186](https://github.com/hi-godot/godot-ai/pull/1186)).
- FastMCP 4.1.3 requires `certifi` 2026.10.19 or newer, which drops the emSign
  root certificates whose intermediate keys were compromised this month
  ([GHSA-6q48-6c7w-9gw2](https://github.com/advisories/GHSA-6q48-6c7w-9gw2)).
  FastMCP 4 trusts your operating system's certificate store by default, and
  updating Python packages does not change that store: apply your operating
  system's certificate updates, or distrust the emSign roots yourself until
  your vendor ships one.
- On Windows, writes can no longer reach `project.godot`, `override.cfg` or
  `.godot/` through another spelling of the same file. The write blocklist
  compared names, but Windows also opens a file through a `::$DATA` stream
  suffix or its 8.3 short name (`PROJEC~1.GOD`). Write paths with a `:`, a
  short-name segment, or a trailing dot or space are now refused
  ([GHSA-57gf-8755-xc98](https://github.com/hi-godot/godot-ai/security/advisories/GHSA-57gf-8755-xc98),
  [#1189](https://github.com/hi-godot/godot-ai/pull/1189)).

### Added

- `game_manage(op="input_mouse")` holds buttons the way a hand does. A
  button pressed through `input_mouse` stays held until released, and motion
  events carry the held buttons in `button_mask` with `relative` set from the
  previous mouse event, so press, motion, release performs a GUI
  drag-and-drop. `buttons` overrides the held set for one motion event;
  wheel steps are never held ([#1181](https://github.com/hi-godot/godot-ai/pull/1181)).

### Fixed

- Self-update works in projects that treat untyped declarations as errors.
  The update activation runner is compiled from source in the project's own
  warning settings and failed there with seven untyped loop variables; they
  are typed now ([#1158](https://github.com/hi-godot/godot-ai/issues/1158)).
  See [Upgrading](#upgrading) for the update from 4.3.0 itself.
- `filesystem_manage(op="reimport")` forces a real import. Imported assets go
  through `EditorFileSystem.reimport_files()`, so an unchanged asset is
  reimported too, and a path appears under `reimported` only when an import
  was requested; an unchanged asset used to be reported as reimported when
  nothing ran ([#1147](https://github.com/hi-godot/godot-ai/issues/1147)).
- `filesystem_manage` remove, move and rename skip hidden folders and folders
  holding a `.gdignore` when looking for references. Godot neither imports
  nor tracks anything there, so art sources or tool links kept in such a
  folder no longer exceed the discovery limit or refuse every mutation. A
  mutation whose source or destination lies in such a folder still walks it,
  link refusal included
  ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).

### Maintenance

- Release tooling: the PyPI publish action moves to v1.14.3
  ([GHSA-5xjx-3w67-w9x9](https://github.com/pypa/gh-action-pypi-publish/security/advisories/GHSA-5xjx-3w67-w9x9))
  and the release workflows' `uv` to 0.13.5
  ([GHSA-hq85-5cpj-mr62](https://github.com/advisories/GHSA-hq85-5cpj-mr62)).
  The build backend pin is `setuptools` 84.2.1, and the development extras
  require `pytest` 9.0.3, `pillow` 13.0 and `cryptography` 50.0.0 or newer.
- `<domain>_manage` tools pass their descriptions to FastMCP explicitly.
  FastMCP 4.1 parses docstrings as Google-style sections and would otherwise
  cut every op listing at its `Ops:` heading; a test now checks every rollup.

### Upgrading

- From 4.3.0, in a project whose **Debug > GDScript > Untyped Declaration**
  warning is set to Error: the update to 4.3.1 is still compiled by 4.3.0's
  runner, so set that warning to Warn, update, then set it back. Later updates
  need no workaround.

## 4.3.0 (2026-10-03)

### Changed

- Telemetry sends less, less often. Successful tool calls are no longer sent
  one event per call: the server counts them per tool and sends one
  `tool_rollup` record per window with a count and a coarse latency
  histogram, so no per-call timing of successful work leaves the process.
  Failed tool calls are still sent individually with the same fields as
  before. All records are batched into one request roughly every 15 minutes
  and once at server shutdown, and go to a new ingest endpoint. Opting out
  still stops all sends, including anything already batched.
  `GODOT_AI_TELEMETRY_FLUSH_INTERVAL` overrides the interval for self-hosters
  and smoke tests. See [docs/TELEMETRY.md](TELEMETRY.md).

### Fixed

- Godot AI starts when Godot runs inside Flatpak, the usual install on
  Bazzite, Fedora Atomic, and SteamOS. The sandbox hides who owns `/home`
  (`/var/home` on ostree systems), and 4.0.0 through 4.2.3 refused to start
  there with `capability path has an unsafe ancestor: owner UID 65534`,
  including straight after updating from 3.2.x. Inside such a sandbox the
  owner of a directory above your home directory is no longer tested, which
  is where OpenSSH's `StrictModes` stops too. Write permissions there, and
  ownership from your home directory down, are still enforced, and nothing
  is relaxed outside a sandbox, or in a container where UID 65534 is a real
  account. The same rule covers Steam's runtime
  ([#1113](https://github.com/hi-godot/godot-ai/issues/1113)).
- A Flatpak editor that shares your home directory, or the whole of
  `xdg-config`, publishes its credentials under the host's
  `~/.config/godot-ai` instead of Flatpak's per-app config directory, so AI
  clients outside the sandbox, or in a sandbox of their own, connect without
  `GODOT_AI_CAPABILITY_DIR`. See the
  [setup guide](steam-capability-directory.md) for editors that share
  neither.
- Configure from a Flatpak editor writes the files your AI clients read.
  Flatpak points `XDG_CONFIG_HOME` at Godot's per-app directory, so VS Code,
  VS Code Insiders, Zed, Cline, Kilo Code, Roo Code, Zoo Code, Trae, and
  Claude Desktop were configured under
  `~/.var/app/org.godotengine.Godot/config`, shown as configured, and never
  saw the entry. A configuration already in `~/.config` was not detected or
  updated either. An editor that shares your home directory now uses the
  host's `~/.config`, or the host's `XDG_CONFIG_HOME`. Click **Configure**
  again for those clients after updating.
- VS Code and Zed installed as Flatpaks are configured in their own
  `~/.var/app/<id>/config`, the only place they read. This covers Cline, Kilo
  Code, Roo Code, and Zoo Code inside a Flatpak VS Code. Godot outside Flatpak
  finds that directory by itself. Godot inside Flatpak cannot see another
  app's directory, so when it finds no sign of the client outside Flatpak,
  Configure stops and prints the `flatpak override` command that grants
  access, instead of writing a file the client never reads. See
  [client configuration](client-configuration.md#linux-flatpak-editors-and-flatpak-clients).
- A Flatpak editor that cannot write the file a client reads no longer shows
  that client as configured. With Godot's home access removed (Flatseal, or
  `flatpak override --nofilesystem=host`), the sandbox's home directory is
  private: Configure wrote `~/.cursor/mcp.json` there, reported success, and
  the host never had the file. Configure and Remove now stop and name the
  `flatpak override` that grants access. A sandbox granted only some
  directories (`--filesystem=~/.cursor`, `--filesystem=xdg-config/Code`)
  configures the clients kept in them, provided Godot AI's own credentials
  are shared too (`--filesystem=xdg-config/godot-ai:create`): without them
  the client could not connect, so Configure stops and names that grant.
  Status under a read-only grant shows what the client really has. See the
  [setup guide](steam-capability-directory.md#client-configuration-from-a-restricted-flatpak-sandbox).
- An idle editor no longer redraws every frame while the dock is open. The
  Setup section's server row re-applied its colour on every refresh, which
  Godot treats as a theme change, so an idle editor with Developer mode on
  kept the GPU busy (75% on an M1 Max with a heavy scene). The label now
  changes only when its text or state does
  ([#1121](https://github.com/hi-godot/godot-ai/issues/1121)).
- `filesystem_manage` remove, move and rename refuse far less often. One
  binary `.res` or `.scn` owner no longer refuses the whole operation (those
  owners are followed through Godot's dependency graph instead), environment
  failures report their own error codes instead of `INVALID_PARAMS`, and
  reference discovery paces itself by the editor's real frame interval: an
  unfocused editor sleeps 100 ms per frame, so the old fixed 2 ms slice ran
  out the 25 s deadline on projects a focused editor finishes in well under a
  second ([#1120](https://github.com/hi-godot/godot-ai/issues/1120)).
- Reparenting a node that contains an instanced sub-scene keeps the instance
  intact. The reparent re-owned every descendant to the scene root, which
  flattened instanced sub-scenes into local nodes on save and dropped their
  overrides; intentionally unowned nodes were made scene-owned too
  ([#1118](https://github.com/hi-godot/godot-ai/issues/1118)).
- A game run without the editor debugger attached (headless, or from the
  command line) no longer keeps every log line in memory for the life of the
  process: the game-side log queue is cleared when nothing can consume it
  and bounded during bursts, keeping the newest lines
  ([#1123](https://github.com/hi-godot/godot-ai/issues/1123)).
- `node_set_property` assigns nodes to Node-typed exports
  (`@export var target: Control`). Any string sent to such a property was
  read as a resource path and refused with `Path must start with res://`;
  a scene path (`/Main/Player`) or a node-relative path (`../Player`) now
  resolves the node, checks its class against the export's type, assigns it
  with undo, and is reported back as the scene path, as is the readback from
  `node_get_properties`
  ([#1144](https://github.com/hi-godot/godot-ai/issues/1144)).

### Known limitations

The Steam path was exercised in a bubblewrap namespace laid out like Steam's
pressure-vessel, not with the Steam client. Confirmation on a Steam install
and on native Bazzite is pending in
[#1113](https://github.com/hi-godot/godot-ai/issues/1113).

### Maintenance

- Upgrade FastMCP and fastmcp-slim from 4.0.5 to 4.0.10, HTTPX2 and HTTPCore2
  from 2.13.0 to 2.13.1, Uvicorn from 0.53.0 to 0.54.0, and Starlette from
  1.6.0 to 1.7.0.
- Failed startup and self-update runs retain which launcher lookup and which
  process-identity capture failed (`launch`, `first_server` or
  `final_server`, with a fixed failure category and bounded timing), the
  evidence the intermittent Windows failures in
  [#1105](https://github.com/hi-godot/godot-ai/issues/1105) and
  [#1107](https://github.com/hi-godot/godot-ai/issues/1107) have been missing.

## 4.2.3 (2026-09-24)

Preserve startup failure evidence and clean up backend credentials on orderly
POSIX termination.

### Fixed

- HTTP and SSE backends now finish lifecycle cleanup before exiting on a
  default POSIX SIGTERM, removing their credential record and releasing owned
  resources. Custom signal handlers and Windows behavior remain unchanged.
- Failed release qualification retains available editor output, bridge logs,
  and runtime result/progress files. Optional launcher traces distinguish
  lookup outcomes; failed Windows launch-grant checks report bounded process
  snapshot failure categories.
- Steam namespace ownership errors identify the untrusted owner and explain
  how to configure a verified private shared credential directory in both
  the Godot and outside client environments. Ownership and permission checks
  remain enforced. See the [setup guide](steam-capability-directory.md).

### Known limitations

Native Bazzite confirmation remains pending in
[#1113](https://github.com/hi-godot/godot-ai/issues/1113). The explicit shared
location was verified in Valve Soldier; this release does not select a safe
automatic fallback for every Steam installation.

The intermittent Windows process-identity failure
[#1105](https://github.com/hi-godot/godot-ai/issues/1105) and launcher-discovery
failure [#1107](https://github.com/hi-godot/godot-ai/issues/1107) remain open.
The added diagnostics help investigate those reports and do not establish
that their original causes are fixed.

## 4.2.2 (2026-09-23)

Improve Linux startup in environments that omit common process tools.

### Fixed

- Linux process identity and listener ownership checks now read `/proc` in the
  editor's namespace, so startup no longer requires `ps`, `lsof`, or `ss` when
  that evidence is available.
- Credential paths accept root- or current-user-owned directory links beneath
  protected parents. Every target ancestor still undergoes ownership and
  permission checks.
- Unix startup reports existing credential-path ancestors with unsafe
  permissions before launching the server. Godot AI does not change directory
  permissions automatically.

### Maintenance

- Upgrade Uvicorn from 0.52.4 to 0.53.0.
- Update the Codecov CI action from 7.0.0 to 7.1.1.

### Known limitations

Steam startup remains under investigation in
[#1059](https://github.com/hi-godot/godot-ai/issues/1059). Nested namespaces can
expose ancestors as unmapped UID 65534, which remains untrusted. Confirmation
of the reported Flatpak setup is still pending in
[#1108](https://github.com/hi-godot/godot-ai/issues/1108).

The intermittent Windows updater process-identity failure
[#1105](https://github.com/hi-godot/godot-ai/issues/1105) and launcher-discovery
failure [#1107](https://github.com/hi-godot/godot-ai/issues/1107) remain open.

## 4.2.1 (2026-09-21)

Fix intermittent MCP connection failures during protocol discovery on Windows.
The server now reads the permitted request body before returning its protocol
error, allowing clients to finish discovery and initialize normally. Existing
authentication, request-size, timeout and concurrency limits remain in force.
[Compare v4.2.0...v4.2.1](https://github.com/hi-godot/godot-ai/compare/v4.2.0...v4.2.1).

The separate intermittent Windows updater process-identity failure remains
under investigation in [#1105](https://github.com/hi-godot/godot-ai/issues/1105).

## 4.2.0 (2026-09-21)

New authoring tools cover shaders, navigation, resource inspection and physics
colliders. File operations and client configuration gain safeguards, and larger
commands no longer disconnect the editor.
[Compare v4.1.0...v4.2.0](https://github.com/hi-godot/godot-ai/compare/v4.1.0...v4.2.0).

### Added

- Create and edit VisualShader graphs, inspect their nodes and connections,
  and browse the native node catalog. Raw shader authoring validates compilation
  before accepting changes.
- `navigation_manage` bakes bounded 3D mesh geometry and queries paths on
  explicitly selected 2D or 3D navigation maps.
- Physics shape generation supports convex and trimesh geometry, rigid and
  character bodies, and explicit `shape_type="auto"` selection for primitive
  meshes. The default remains box. Opt-in `overwrite=true` refreshes colliders
  created with this release's provenance markers, preserving node identities,
  body settings and shared resources in one undoable action.
- `resource_manage(op="inspect")` reads bounded native resource graphs from
  live node properties, including inline resources, without running script
  getters. Existing property reads remain unchanged.
- `filesystem_manage` can move, rename and remove resource groups with sidecars
  and reference checks. Removal defaults to the OS trash; these disk operations
  are not editor-undoable and do not rewrite literal-path dependencies.
- Theme tools support texture styleboxes, fonts, icons and per-node stylebox
  overrides. UI tools support rich text, and animation tracks accept more typed
  property values.
- Client configuration supports ZCode and Oh My Pi. Oh My Pi configuration
  respects effective enable/disable settings and environment overrides.
- Script tools accept `.cs` files for text operations. They do not compile C#
  or report compiler diagnostics; use Godot's Build panel or `dotnet build`.
- Optional startup phase timings help locate slow synchronous initialization.

### Fixed

- Large incoming WebSocket commands no longer close the editor connection at
  the previous 8 KiB buffer limit.
- Attach connections normalize SSE closure without replaying tool calls.
  Endpoint recovery is distinguished from backend process exit, and transport
  failures retain their structured reasons.
- Client configuration mutations run through one dock worker. Windows port
  selection detects wildcard listeners, and unsupported IPv6-only remote
  access is rejected explicitly.
- HDR 2D game screenshots use the correct colors, and the dock's Settings tab
  scrolls instead of clipping its contents.
- Abandoned physics generation requests clean up their pending work.

### Limits

- Automatic shape selection fits box, sphere, capsule and cylinder primitives;
  other meshes fall back to box bounds. Refresh refuses unmarked or changed
  collider relationships rather than replacing user-created scene structure.
- Large collider batches prepare work across frames, but their final atomic
  undo commit can exceed the cooperative 4 ms work budget.
- Navigation baking is bounded and mesh-only; 2D baking is not supported.

### Known issues

- Intermittent Windows startup delays and attach failures remain under
  investigation. This release improves diagnostics, but does not claim to
  resolve [#1089](https://github.com/hi-godot/godot-ai/issues/1089) or
  [#1056](https://github.com/hi-godot/godot-ai/issues/1056).
- The Steam/Linux report in
  [#1059](https://github.com/hi-godot/godot-ai/issues/1059) awaits environment
  details.

## 4.1.0 (2026-09-11)

Plugin updates now activate inside the running editor, preserving open scenes,
unsaved changes, selection, and undo history. Updating from published 4.0.4
still restarts the editor once through its existing updater; later updates use
the new in-editor path. Published 3.2.5 can migrate through the new update
capsule without restarting the editor. Older AI clients may still need one
relaunch after migration.
[Compare v4.0.4...v4.1.0](https://github.com/hi-godot/godot-ai/compare/v4.0.4...v4.1.0).

### Fixed

- Fixed a native editor crash when an import runs while the Update confirmation
  is open. Godot's shared progress dialog survives plugin replacement and can
  be reused by the next filesystem scan.
- Updates wait for filesystem scans before replacing and enabling scripts,
  retain scripts needed by existing undo callbacks, and explain why an unsafe
  activation was refused.
- Startup and update recovery stay in a pending state until the server is
  ready. Genuine failures retain their error state and diagnostics.
- Windows process-inspection failures no longer masquerade as an exited
  process. Server ownership checks retain the evidence needed for recovery.
- Migration chooses an independent HTTP/WebSocket port pair. The dock's port
  picker updates the effective pair, including migrated settings, and also
  supports incompatible servers that cannot be reclaimed.
- Backup scans skip linked child directories, and Linux startup explains when
  required listener tools are missing.

### Known issue

- **Configure all** can report a client-configuration lock error when requests
  overlap. Configure clients individually, waiting for each operation to finish,
  and retry an affected client after the active operation completes. Tracked in
  [#1047](https://github.com/hi-godot/godot-ai/issues/1047).

## 4.0.4 (2026-09-09)

Updating with AI clients attached no longer means quitting and relaunching
them: from this version a client's `godot-ai attach` bridge keeps serving a
server of the same major version, and the restarted editor replaces the
server an old bridge left on the port by itself. Clients attached through
4.0.3 or earlier still need one last relaunch after this update. Also the
dock names each activation phase, a held WebSocket port is diagnosed before
launch, `physics_shape_generate` lands, and release qualification updates
with a real attached bridge.
[Compare v4.0.3...v4.0.4](https://github.com/hi-godot/godot-ai/compare/v4.0.3...v4.0.4).

### Added

- `resource_manage(op="physics_shape_generate")`: bulk-generate a
  `StaticBody3D` or `Area3D` sibling with a fitted `CollisionShape3D` (box,
  sphere, capsule or cylinder) for every `MeshInstance3D` path, as one undo
  action. Every path is validated before anything is written, and a deferred
  request re-validates each mesh again when its body is added, so a scene
  edited meanwhile fails the request instead of leaving a partial batch.
  Contributed by @michaltomczykowski in
  [#892](https://github.com/hi-godot/godot-ai/pull/892).

### Fixed

- The restarted editor's replacement of the server an attached bridge left on
  the port no longer loses the port to that bridge. The replacement server
  reports the moment it reaches its port wait and the occupant is killed only
  then, so a launch that spends seconds in uvx installing the new version no
  longer leaves the port free for the bridge to spawn a backend of the old
  version into (the 4.0.4 qualification's Ubuntu rows: three replacement
  attempts, each `HTTP port 8000 is already in use`). A bridge whose backend
  vanishes with the port free now also waits five seconds for a replacement
  to answer before spawning its own.
- The dock no longer looks frozen on "Downloading…" after the download has
  finished: activation now names each phase ("Verifying signed update…",
  "Staging the verified tree…", "Waiting for client workers…", "Activating
  verified update…") and lets the dock repaint before the phase's work runs.
- A server that refused to start now says why in the dock. The launch-failure
  message (`The launched process identity could not be captured…`) appends the
  server's own startup report, which two 4.0.3 reports had on disk unread:
  `WebSocket port 19630 is already in use by another process`.
- Moving the HTTP port alone no longer lands the next launch on a WebSocket
  port the previous server still holds: the lifecycle preflights the WebSocket
  port before launching and names `godot_ai/ws_port`, and the dock's port picker
  moves both ports, keeping whichever one is free.
- `Port N is occupied by another process` now says why a godot-ai record for
  that port did not authenticate the occupant (a probe timeout, a different
  instance, a non-godot-ai listener), so the report is actionable.
- After an update the restarted plugin replaces any older server of its
  major version that an attach bridge left on the port, not only the exact
  version it superseded, and its post-update status probe waits 3 s instead
  of 800 ms so a backend still settling on the port is not reported as
  "held by another process" with nothing replacing it.
- The post-update banner and log line say "AI clients keep working" when the
  clients were attached through 4.0.4 or newer (their bridges follow the new
  server), and keep telling the user to quit and relaunch only for bridges
  that predate it.

### Changed

- The `godot-ai attach` bridge keeps serving a server of the same **major**
  version instead of requiring the exact package version. Updating the plugin
  no longer requires quitting and relaunching every attached AI client: the
  restarted editor's server is one patch or minor ahead of the client's bridge
  pin, the bridge re-validates on every request and follows the new server
  instance. The attach protocol version, ports and excluded domains are still
  gated exactly. Bridges from 4.0.3 and earlier still refuse a newer server,
  so the first update onto this version needs one last relaunch.
- Release qualification's real-editor A-to-B update now runs with a real
  `godot-ai attach` bridge attached through the update, and passes only when
  that same bridge process serves the updated editor afterwards, so the gate
  measures the workflow users actually run.

## 4.0.3 (2026-09-08)

Stabilizes the v4 line on Windows and Linux after the 3.x crossing: the
private capability directory the account could not use, the post-update
client barrier, servers left behind by a client's old 3.x bridge, the
closed-editor recovery installer, the Reload Plugin crash, and the updater's
lock. Quit and relaunch AI clients that were connected during the update.
[Compare v4.0.2...v4.0.3](https://github.com/hi-godot/godot-ai/compare/v4.0.2...v4.0.3).

### Fixed

- `editor_reload_plugin` (and the dock's Reload) gave up after 5 s when the
  editor was still scanning or importing, left the plugin unchanged with only
  an editor-log error, and the calling AI client then waited out the server's
  90 s reconnect budget for a replacement session that never came. The
  reload now waits up to 60 s for its filesystem scan.
- **OpenCode:** Configure wrote only `opencode.json` while OpenCode merges
  it with `opencode.jsonc`, the latter winning per key, so a stale
  `godot-ai` entry in an existing `opencode.jsonc` kept overriding the new
  one. The descriptor now declares that merge order: Configure updates the
  effective last definition, status verifies it, Remove clears both
  ([#1011](https://github.com/hi-godot/godot-ai/issues/1011)).
- A Godot AI 3.x server left on the port by an AI client whose bridge
  attached before the update was reported as "held by another process". The
  lifecycle now performs one untrusted, tokenless status read solely to word
  the block: it names the pre-v4 server, tells the user to quit and relaunch
  that client, and re-probes slowly for about three and a half minutes so
  the editor comes up green once the old server's lease and idle backstop
  run out. The read grants no adoption, replacement or kill authority. The
  dock and the migration guide now say "quit and relaunch" rather than
  "restart": Claude Desktop keeps its MCP configuration in memory and
  respawns the old bridge until the application itself is relaunched.
- After an update, a client entry the migration could not prove as
  "what Configure wrote before the update" (a project `.mcp.json` with a
  v3 `type: http` entry, an unreadable file) blocked the server with
  `<client> has non-version configuration drift; automatic migration
  refused` and a Retry that failed the same way. The entry is still never
  rewritten (#890), but it no longer holds the server: it is left
  unchanged, named in the completion banner with a Configure hint, and
  startup continues. While an update brings the server back the dock now
  reads `Finishing update — starting server…` instead of a red
  `Connection blocked`
  startup continues
- **Closed-editor recovery installer** (`script/v4-release install`, the
  #999 procedure): on Windows it treated every update-lock holder as dead
  when `psutil` was not installed, which the published command never
  installs, so a live editor's lock was replaced instead of refused; the
  check now asks the kernel directly and needs no third-party module. A
  recovery over an existing 4.x tree also records
  `replace_owned_mismatches`, so the plugin's first start may repin every
  owned client entry that launches Godot AI, whatever the live tree's
  version, instead of refusing startup over a leftover v3-shaped entry
  ([#999](https://github.com/hi-godot/godot-ai/issues/999)).
- **Windows:** the server launched to replace an older godot-ai backend gave
  up waiting for the port after 5 s, before the plugin had finished proving
  the new process and killing the old one (each identity probe is a
  PowerShell start), so a post-update replacement could loop on `The launched
  process identity could not be captured`. The replacement now waits 15 s,
  and that message names the process, whether it is still alive, and which
  check refused it on each attempt.
- **Windows:** the server created its private capability directory with
  `mode=0o700`, which CPython turns into a DACL of SYSTEM, Administrators and
  OWNER RIGHTS alone. A directory first created by an elevated process is
  then owned by Administrators, and the user's own unelevated editor, server
  and `godot-ai attach` bridge can never read or write it: the dock showed
  `The managed server proof timed out at capability_record` and the bridge
  reported `PORT_OCCUPIED` for a healthy backend. The directory now inherits
  the per-user `%LOCALAPPDATA%` permissions; the plugin probes it before
  spawning and the bridge checks it before blaming a foreign process, and
  both name the directory and the elevated `Remove-Item` repair when the
  account cannot use it
  ([#988](https://github.com/hi-godot/godot-ai/issues/988)).
- A plugin-spawned server that fails before publishing its capability record
  now writes the failure to a startup report (`--startup-report`, beside the
  pid file) and the dock appends it to the proof failure, so a port in use, an
  unwritable directory or a crashed import is named instead of a bare
  `proof timed out at capability_record`
  ([#1012](https://github.com/hi-godot/godot-ai/issues/1012)).
- `camera_create` / `camera_configure` / `camera_apply_preset` with
  `make_current` on a **Camera2D** could leave the camera not current while
  the response and `camera_get` said it was. Godot's `Camera2D.make_current()`
  dispatches through a scene-tree group call that silently skips a node
  allocated at the address of a node removed and freed earlier in the same
  editor frame, which happens after undo-history trimming, `free()`, or an
  editor panel rebuild. The handler now detects the dropped call and applies
  the same viewport update directly. This was the "engine-state lag" behind
  the long-running camera test flake (#140, #278, #301, #316); the retry and
  sleep loops written for it are gone.
- **Bazzite / Fedora Atomic:** the server exited before publishing its
  capability record because `/home` is a symbolic link to `/var/home` on
  ostree systems and 4.0.x refused every link in a capability path. The server
  now follows a link when it is root-owned and sits in a root-owned directory
  that other accounts cannot write, which is exactly the ostree layout. The
  plugin, which cannot see file ownership, follows a link only below a
  directory closed to group and other writes. Every other link still fails
  closed on both sides, and the record file itself is never followed. The
  `GODOT_AI_CAPABILITY_DIR` workaround is no longer needed there
  ([#993](https://github.com/hi-godot/godot-ai/issues/993), reported again in
  [#989](https://github.com/hi-godot/godot-ai/issues/989)).
- The dock's **Reload Plugin** button no longer crashes the editor
  ([#1000](https://github.com/hi-godot/godot-ai/pull/1000)).
- After an in-session update the dock's Update button is an action again and
  re-arms for a newer release without an editor restart
  ([#1002](https://github.com/hi-godot/godot-ai/pull/1002)).
- A failed download releases the update lock
  ([#1001](https://github.com/hi-godot/godot-ai/pull/1001)).

### Changed

- Documented the supported way to connect an agent that runs in a container,
  in WSL2, or on another machine: the `godot-ai attach` bridge launched on the
  editor machine over SSH, with the Docker Desktop, Docker Engine, and WSL2
  host names ([#1008](https://github.com/hi-godot/godot-ai/issues/1008);
  a first-class remote mode is tracked in
  [#1009](https://github.com/hi-godot/godot-ai/issues/1009)).

## 4.0.2 (2026-09-07)

Fixes the in-editor updater's download. Nothing else changed.
[Compare v4.0.1...v4.0.2](https://github.com/hi-godot/godot-ai/compare/v4.0.1...v4.0.2).

### Fixed

- The dock's **Update** failed with `download failed (302)` on Windows, macOS,
  and Linux. Two independent causes: with `max_redirects = 0`, Godot's
  `HTTPRequest` reports `RESULT_REDIRECT_LIMIT_REACHED` for GitHub's first
  redirect instead of a success carrying a 3xx code, so the manual redirect
  branch was unreachable; and GitHub's release-asset CDN now uses a
  `/github-production-release-asset/<repository id>/...` path that the trusted
  path check rejected. The updater now treats that result as a redirect and
  pins the current CDN namespace to this repository's ID, keeping the
  destination validation and redirect limit
  ([#997](https://github.com/hi-godot/godot-ai/pull/997); reported in
  [#998](https://github.com/hi-godot/godot-ai/issues/998) and
  [#989](https://github.com/hi-godot/godot-ai/issues/989)).
- The private origin used by release qualification issues a real redirect
  before serving bytes, so every A-to-B update test now exercises this path.

### Upgrading

- **From 3.2.5:** click **Update** with Godot 4.7 or newer. You go directly to
  4.0.2.
- **From 4.0.0 or 4.0.1:** those versions cannot download this fix with their
  own Update button. Follow the one-time recovery in
  [#999](https://github.com/hi-godot/godot-ai/issues/999) (also documented in
  [docs/releasing.md](releasing.md#recovering-the-400--401-http-302-download-failure)).
  Afterwards the Update button works again.

## 4.0.1 (2026-09-07)

[Compare v4.0.0...v4.0.1](https://github.com/hi-godot/godot-ai/compare/v4.0.0...v4.0.1).

### Fixed

- After the first ordinary editor start following the v4 migration, client
  rows stayed on **Installing…** or **Checking…**, **Configure all** was greyed
  out, and `client_manage(op="status")` timed out. The client job owner's
  `_ready` ran after `activate()` and switched its polling off
  ([#991](https://github.com/hi-godot/godot-ai/pull/991) by @Noniv; closes
  [#990](https://github.com/hi-godot/godot-ai/issues/990), and the stuck-dock
  half of [#989](https://github.com/hi-godot/godot-ai/issues/989)).

### Changed

- The README documents the Bazzite / Fedora Atomic capability-directory
  workaround ([#995](https://github.com/hi-godot/godot-ai/pull/995); closes
  [#993](https://github.com/hi-godot/godot-ai/issues/993)).
- Release tooling resumes a hidden draft release and waits for PyPI's index
  ([#987](https://github.com/hi-godot/godot-ai/pull/987)); Windows client
  configuration is tested across editor restarts
  ([#994](https://github.com/hi-godot/godot-ai/pull/994)).

4.0.1 shares the download bug fixed in 4.0.2, so it could not be installed
from 4.0.0 through the dock.

## 4.0.0 (2026-09-07)

Godot AI 4 is a breaking release built around one signed add-on tree, one
authenticated transport, and an updater that replaces the whole tree or
nothing. Migration guide: [docs/v4-migration.md](v4-migration.md).
[Compare v3.2.4...v4.0.0](https://github.com/hi-godot/godot-ai/compare/v3.2.4...v4.0.0)
(3.2.5 was cut from the `release/v3` branch, so the comparison starts at the
last shared tag).

### Requirements and compatibility (breaking)

- **Godot 4.7 or newer.** Godot 4.5 and 4.6 load the migration bridge only far
  enough to report the requirement; below the floor the bridge restores the
  previous 3.2.5 add-on instead of leaving a dead plugin. Upgrade Godot, reopen
  the project, and retry the migration
  ([#943](https://github.com/hi-godot/godot-ai/pull/943),
  [#968](https://github.com/hi-godot/godot-ai/pull/968)).
- **Python 3.11 through 3.14** for the server, provided through `uv`. Every
  runtime dependency is an exact pin (FastMCP 3.4.7, MCP 1.29.1, websockets
  17.1, Uvicorn 0.52.4, Starlette 1.6.0, Pydantic 2.13.5, httpx 0.28.1) and
  the pins are checked again when the server starts. Dependency upgrades are
  reviewed release changes ([#943](https://github.com/hi-godot/godot-ai/pull/943)).
- **Clients connect through `godot-ai attach` over stdio.** A bare
  `http://127.0.0.1:8000/mcp` entry can no longer authenticate. Use the dock's
  **Configure**, or the **Run this manually** command it shows
  ([#943](https://github.com/hi-godot/godot-ai/pull/943)).
- **v3 and v4 do not interoperate.** A v3 plugin against a v4 server, or the
  reverse, fails closed; there is no tokenless or legacy-handshake fallback
  ([#943](https://github.com/hi-godot/godot-ai/pull/943)).
- **Cherry Studio is no longer supported.** Its servers live in an internal
  database Godot AI cannot safely edit; remove stale v3 entries in Cherry
  Studio itself. **Zed** is manual-edit only, and the dock now reads Zed's
  commented `settings.json` for status instead of reporting a parse error
  ([#954](https://github.com/hi-godot/godot-ai/pull/954); closes
  [#914](https://github.com/hi-godot/godot-ai/issues/914)).
- **Distribution is GitHub Releases only.** The Godot Asset Store and Asset
  Library listings stay on the last v3 release. A stable release publishes six
  assets: the canonical `godot-ai-v4-plugin.zip` with its signed manifest and
  signature, and the legacy-named `godot-ai-plugin.zip` triple, which is now
  the v3-to-v4 migration capsule rather than an installable add-on. Never
  extract release files over an existing `addons/godot_ai/`
  ([#943](https://github.com/hi-godot/godot-ai/pull/943),
  [#949](https://github.com/hi-godot/godot-ai/pull/949)).

### Update and migration

- **One-click migration from 3.2.5.** Click **Update**; Godot restarts once,
  owned client entries are repinned, and the matching v4 server starts.
  Nothing to download, verify, or edit by hand
  ([#943](https://github.com/hi-godot/godot-ai/pull/943),
  [#968](https://github.com/hi-godot/godot-ai/pull/968)).
- **New in-editor updater.** The release manifest is RSA-4096 signed and binds
  repository, channel, tag, version, source commit, archive hash, and every
  file's size and hash. The updater verifies it, stages the tree under
  `addons/.godot_ai_update/stage/`, swaps the live add-on with two renames,
  restarts the editor, and hashes the new tree again before it runs. The
  previous add-on is kept at `addons/.godot_ai_update/backup/<old version>/`
  until the next successful update. The outcome is recorded in
  `addons/.godot_ai_update/pending.json` as `success`, `rolled_back`, or
  `repair_required`; nothing needs deleting by hand to make progress
  ([#968](https://github.com/hi-godot/godot-ai/pull/968);
  [docs/self-update.md](self-update.md)).
- An update refuses before touching anything when another editor is using the
  same add-on, and it never overlays files into the live tree.
- After an update, the plugin replaces a leftover server of the version it
  just updated from and asks you to restart AI clients that were connected
  during the update ([#968](https://github.com/hi-godot/godot-ai/pull/968)).
- Client entries under the `godot-ai` name that launch something other than
  Godot AI are reported in the editor output, not rewritten; ownership is
  matched on exact launch tokens
  ([#971](https://github.com/hi-godot/godot-ai/pull/971),
  [#973](https://github.com/hi-godot/godot-ai/pull/973),
  [#975](https://github.com/hi-godot/godot-ai/pull/975)).
- **Gated publication.** Only bytes that passed the cross-platform
  qualification run, including a real-editor update on Linux, macOS, and
  Windows, can be signed and published, behind a required reviewer
  ([#949](https://github.com/hi-godot/godot-ai/pull/949)).
- `script/v4-release install` performs the same verify, stage, swap sequence
  with the editor closed, for qualification and recovery.

### Security and transport

- **Both local hops are authenticated.** The MCP HTTP endpoint requires a
  bearer capability and the editor WebSocket a separate 32-byte capability;
  neither accepts a tokenless connection. Capabilities are generated per
  server instance and published through a private, owner-only record under
  `~/.config/godot-ai/capabilities` (Linux),
  `~/Library/Application Support/godot-ai/capabilities` (macOS), or
  `%LOCALAPPDATA%\godot-ai\capabilities` (Windows). `GODOT_AI_CAPABILITY_DIR`
  overrides the location on Linux and macOS
  ([#943](https://github.com/hi-godot/godot-ai/pull/943)).
- Connection, body, frame, and session budgets are bounded. Duplicate JSON
  keys, replayed nonces, and v3 protocol frames are rejected.
- Capability paths that pass through a symbolic link are refused. On Bazzite
  and other Fedora Atomic desktops, where `/home` links to `/var/home`, follow
  the README workaround ([#993](https://github.com/hi-godot/godot-ai/issues/993)).
- The `uvx` launch is isolated (`--isolated --no-config --no-env-file
  --no-sources --no-build`) and names the public PyPI index explicitly, so an
  ambient alternate index or uv configuration cannot change what runs.
- **Telemetry opt-out reaches adopted servers.** Unchecking telemetry now
  sends a one-way `telemetry_opt_out` event over the authenticated WebSocket,
  so a server the plugin adopted rather than spawned stops sending too, and
  `/godot-ai/status` reports what the running server will actually send
  ([#955](https://github.com/hi-godot/godot-ai/pull/955); closes
  [#913](https://github.com/hi-godot/godot-ai/issues/913)).

### Tools

- `game_manage` gains `suspend`, `resume`, `next_frame`, and `debug_status`,
  driven through Godot's native debugger: the Embedded Game View when it is
  available, the debugger session otherwise
  ([#953](https://github.com/hi-godot/godot-ai/pull/953) by @quakquak86;
  closes [#939](https://github.com/hi-godot/godot-ai/issues/939)).
- `test_run` and `test_manage(op="results_get")` return `cache_warning` when
  preloaded GDScript may be stale after an edit in the same editor. Restart
  the editor before validating dependency changes
  ([#985](https://github.com/hi-godot/godot-ai/pull/985); closes
  [#938](https://github.com/hi-godot/godot-ai/issues/938)).
- Numeric strings such as `"4.0"` are coerced to floats across node, camera,
  material, animation, and audio value handlers, for clients that stringify
  float arguments ([#969](https://github.com/hi-godot/godot-ai/pull/969) by
  @robbe1912; closes [#964](https://github.com/hi-godot/godot-ai/issues/964)).
- The tool surface is 46 tools: 19 named tools plus 27 `<domain>_manage`
  rollups ([docs/TOOLS.md](TOOLS.md)).

### Clients

- CodeBuddy IDE is configured automatically through `~/.codebuddy/mcp.json`
  ([#983](https://github.com/hi-godot/godot-ai/pull/983); closes
  [#941](https://github.com/hi-godot/godot-ai/issues/941)).

### Reliability

- Losing the authenticated editor-server session is no longer terminal. The
  plugin re-probes with a 1, 2, 4, 8, 16 second backoff, five attempts per
  outage, before asking for **Restart**
  ([#982](https://github.com/hi-godot/godot-ai/pull/982); closes
  [#962](https://github.com/hi-godot/godot-ai/issues/962)).
- Concurrent `godot-ai attach` clients on Windows no longer fail on the
  startup lock race ([#986](https://github.com/hi-godot/godot-ai/pull/986)).
- Also in 4.0.0, and already shipped in 3.2.5: an already-loaded GDScript is
  refreshed after script writes
  ([#944](https://github.com/hi-godot/godot-ai/pull/944)); a UTF-8 BOM
  survives a token-preserving Remove
  ([#956](https://github.com/hi-godot/godot-ai/pull/956)); the editor
  WebSocket keepalive deadline is wider
  ([#961](https://github.com/hi-godot/godot-ai/pull/961)); the Windows
  `test_project` junction repair never deletes a real plugin copy
  ([#947](https://github.com/hi-godot/godot-ai/pull/947)); the version-check
  refcount cycle and descendant ownership on reparent and duplicate undo are
  fixed.

### Known issues in 4.0.x

- 4.0.0 and 4.0.1 cannot download an update (`download failed (302)`). Fixed
  in 4.0.2; recovery in [#999](https://github.com/hi-godot/godot-ai/issues/999).
- Bazzite / Fedora Atomic: the server exits before publishing capabilities
  because `/home` is a symbolic link
  ([#993](https://github.com/hi-godot/godot-ai/issues/993)); the README
  documents the `GODOT_AI_CAPABILITY_DIR` workaround.
- The dock's **Reload Plugin** button can crash the editor. Fixed on `main` by
  [#1000](https://github.com/hi-godot/godot-ai/pull/1000); ships in the next
  release.
- After an in-session update the dock's Update button reads **Update
  complete** and cannot take a newer release until the editor restarts. Fixed
  on `main` by [#1002](https://github.com/hi-godot/godot-ai/pull/1002); ships
  in the next release.
- A failed download leaves the update lock in place; clicking Update again in
  the same editor still works. Fixed on `main` by
  [#1001](https://github.com/hi-godot/godot-ai/pull/1001); ships in the next
  release.
- The limits accepted for 4.0.0 after independent review are recorded in
  [docs/self-update.md](self-update.md#known-limits).

## Earlier releases

3.x release notes are on the
[GitHub Releases](https://github.com/hi-godot/godot-ai/releases) pages.
