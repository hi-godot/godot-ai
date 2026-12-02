# Screenshot-driven testing

Notes for AI agents (and humans) on getting `editor_screenshot` to work the
first time, instead of looping through "autoload never registered its debugger
capture within 20s" timeouts.

## Pick the right `source`

| Goal | `source` | Notes |
|------|----------|-------|
| Verify a 3D scene framing as the editor camera sees it | `viewport` (the default) | Captures the editor's **3D** viewport — no debugger bridge, no game subprocess. Requires Node3D content in the edited scene; a 2D-only scene (or no scene open) returns `EDITOR_NOT_READY` with a hint. Supports `view_target` reframing; `coverage` / `elevation` / `azimuth` / `fov` only take effect together with `view_target` (without it they are silently ignored). |
| Inspect a 2D scene or frame one HUD control or sprite | `viewport_2d` | Captures the editor's **2D** viewport. Omit `view_target` for the current pan and zoom, or supply one visible `Control` or textured `Sprite2D` in the same viewport. Coverage, elevation, azimuth, and FOV are 3D options. |
| Verify a running game's framebuffer (menus that exist at runtime, gameplay state, particle effects, runtime UI animations) | `game` | Requires the game subprocess + `_mcp_game_helper` autoload + a `project_run`-driven play cycle. |
| Verify a specific `Camera3D` view without playing | `cinematic` | Renders the edited scene through its active `Camera3D` (no editor gizmos). Prefers a camera marked `current`, else the first `Camera3D` found; `NODE_NOT_FOUND` if the scene has none. |

No source captures the editor UI itself — docks, the Inspector, and panel
layout are not screenshot-able through this tool. `viewport` and
`viewport_2d` capture the scene *content* shown in the editor's 3D/2D
views, not the surrounding editor chrome.

**Default to `viewport` for 3D scenes and `viewport_2d` for 2D scenes.**
`source="game"` is only the right answer when the thing you want to see
only exists in the *running* game.

## Compare a material with and without scene lighting

Capture the same static mesh twice to see how much lighting contributes
to its appearance. Each call produces one 3D viewport image and reports the
requested `render_mode` in its metadata.

```python
editor_screenshot(source="viewport", view_target="/Level/WestWall", render_mode="normal")
editor_screenshot(source="viewport", view_target="/Level/WestWall", render_mode="unshaded")
```

`normal` uses the scene lighting. `unshaded` shows the material without
lighting. Each capture restores the editor's prior display mode. Omit
`render_mode` to capture whatever mode is already displayed. Explicit modes
work with a single current or framed view, including custom framing angles.

## Inspect a room in orthographic projection

Use a top view to check doorway alignment, or a side view to compare platform
heights. Equal-sized objects appear the same size at different depths.

```python
editor_screenshot(source="viewport", view_target="/Level/Room", orthographic_view="top")
editor_screenshot(source="viewport", view_target="/Level/Room", orthographic_view="right")
editor_screenshot(source="viewport", view_target="/Level/Room", orthographic_view="custom",
                  elevation=35.264, azimuth=45, render_mode="unshaded")
```

Each call returns one shot. Choose `top`, `bottom`, `front`, `back`, `left`,
or `right` for a Godot editor axis view. For `custom`, supply both angles
in degrees. Elevation ranges from −90 to +90 and azimuth wraps around the
vertical axis. Supply angles only for `custom`. Omit `fov` and leave
`coverage=False` for these captures.

The selected targets' combined bounds fit into 80% of the limiting viewport
dimension. The shot metadata includes the view and `orthographic_size` in
world units along the camera's locked aspect axis. The next ordinary shot
uses the editor's original camera. If the 3D viewport is previewing a scene
camera, exit Camera Preview or Cinematic Preview before requesting an
orthographic view.

## Compare grid and gizmo overlays

Check a room's floor alignment, then inspect the same room without the grid
or node gizmos. Both calls use the first 3D editor viewport.

```python
editor_manage(op="viewport_overlays_get")
editor_screenshot(source="viewport", view_target="/Level/Room", orthographic_view="top",
                  show_grid=True, show_gizmos=False)
editor_screenshot(source="viewport", view_target="/Level/Room", orthographic_view="top",
                  show_grid=False, show_gizmos=False)
```

The read returns `show_grid` and `show_gizmos` for this viewport and
`global_grid_enabled` for the editor-wide **View Grid** switch. Enable the
editor-wide grid before requesting `show_grid=True`. To capture with it
disabled, omit `show_grid` or pass `False`.

Each omitted flag uses its viewport setting. Supplying either flag adds
`viewport_overlays` to the image metadata with the settings used for that
capture. **View Gizmos** controls node gizmos. Godot has a separate toggle
for transform handles. Overlay overrides work on single 3D viewport images,
including normal and unshaded views. Exit Camera Preview or Cinematic
Preview before overriding overlays.

## Save a cinematic render at an exact size

```python
editor_screenshot(source="cinematic", width=1920, height=1080,
                  save_to="res://captures/frame.png", include_image=False)
```

Supply both dimensions, each a whole number from 1 to 4096. Omitting both
uses the editor viewport size. The scene must contain a Camera3D. These
options apply only to `cinematic`; they do not resize the editor or game window.

The full PNG is saved before preview scaling. Parent directories are created;
existing files require `overwrite=True`. Project write-path restrictions apply,
and file writes require a writable editor and cannot be undone.

With `include_image=False`, only metadata crosses the transport. Check
`saved_path`, `saved_width`, `saved_height` and `saved_bytes` for the file.
With `include_image=True`, the response also includes a preview scaled to
`max_resolution` and the MCP transport budget; its `width` and `height` may be
smaller than the saved dimensions. Vision Routing can describe that preview
instead of returning it. Without `save_to`, `include_image=False` still returns
capture metadata, but does not save a file.

If saving succeeds but the preview fails, the response retains the saved file
metadata and adds `preview_error` instead of an image. Failed file publication
reports recovery paths in the error data; retain those files until recovery is
complete. `backup_cleanup_failed` with `backup_path` means the new PNG was saved
but the previous file's backup could not be removed.

## Inspect an offscreen HUD control

```python
editor_screenshot(source="viewport_2d", view_target="/Main/HUD/HealthBar")
```

The shot centers the control and fits its bounds into 80% of the viewport,
preserving aspect ratio. Nearby artwork and anything covering the control
appear in the image. The next ordinary capture uses the editor's original
pan and zoom. The same call works for a textured sprite, including one
with an offset or a selected sprite-sheet frame.

After creating or editing the target in `batch_execute`, call
`editor_screenshot` separately so Godot can redraw the target before capture.

## Recipe: testing a runtime UI option (e.g. main menu)

```
1. editor_state                              -> confirm session, current_scene, readiness="ready"
2. project_run(mode="current",               -> autosave=False so MCP scene mutations stay in memory
              autosave=False)
3. poll editor_state every ~500ms            -> wait until is_playing=true AND game_capture_ready=true
4. (interact via available write tools as    -> e.g. node_set_property, batch_execute,
    needed for the scenario being tested)       ui_manage, theme_manage
5. editor_screenshot(source="game",          -> request the capture
                     max_resolution=1280)
6. project_manage(op="stop")                 -> always stop the run when done
```

`game_capture_ready` is the deterministic readiness signal — it flips true
*only* after the game-side autoload's `mcp:hello` beacon arrives, which means
the debugger channel is wired up and `mcp:take_screenshot` will land. Do not
sleep-and-pray; poll this field.

## Pre-flight checklist (when `source="game"` keeps timing out)

1. **Is `_mcp_game_helper` actually in the project's autoload list?**
   - Open `Project Settings → Autoload`, or grep `project.godot` for
     `_mcp_game_helper="*res://addons/godot_ai/runtime/game_helper.gd"`.
   - If missing: disable + re-enable the Godot AI plugin in Project Settings →
     Plugins. Re-enabling fires `_ensure_game_helper_autoload()` which writes
     the entry and persists it via `ProjectSettings.save()`.
2. **Was the game launched via `project_run`?**
   - `editor_screenshot(source="game")` requires `_game_run_active=true` on
     the editor side, which is only set by `project_run`. F5-from-keyboard
     plays the game but `mcp:hello` from that play cycle is *explicitly
     ignored*, and you will time out.
3. **Is the right session active?**
   - Multi-editor / multi-worktree setups: call `session_activate` (or pass
     `session_id` per call) so the screenshot routes to the editor whose game
     is actually running.
4. **Did the game subprocess actually boot?**
   - Look at the Godot Output panel for
     `[godot_ai game_helper] registered mcp capture (debugger active=true, logger=true)`.
     If that line never prints, the autoload didn't run. If
     `debugger active=false`, you're in a headless / custom-main-loop /
     exported build where the debugger channel is off.
5. **Did the game crash during boot?**
   - `logs_read` (or `logs_read source="game"`) surfaces any `print`/error
     output the game emitted before dying. A crashed game can never beacon.

## Decision tree for the timeout error

`Game-side autoload never registered its debugger capture within 20s`:

- `is_playing` was **false** when you called `editor_screenshot`?
  → The game wasn't running. Call `project_run` first and poll readiness.
- `is_playing=true` but `game_capture_ready` stayed **false**?
  → Either the autoload isn't in `project.godot` (item 1 above), or the
    project was launched outside `project_run` (item 2), or the game's
    `_ready` errored before reaching the `mcp:hello` send (check `logs_read
    source="game"`).
- Worked once, fails on second attempt within the same play cycle?
  → Did you `project_manage(op="stop")` and forget to `project_run` again?
    Each new run rotates a token; the readiness flag is reset on
    `begin_game_run()`.

## Things to prefer over screenshots, when possible

Screenshots are the slowest, flakiest assertion surface — they require
rendering, encoding, and a live debugger bridge, and any of those can fail
intermittently. When you can, assert on **state** instead of pixels:

- `node_get_properties` to read the actual visible/visibility/text/etc. of a
  Control after the menu opens.
- `print()` from the game's `_pressed()` handler — game prints are forwarded
  back over `mcp:log_batch` and surface in `logs_read source="game"`. The AI
  can grep for `"menu_opened"` instead of trying to OCR a screenshot.
- `node_find` with a query like "find a Control named MainMenu that's
  visible" — gives a yes/no without ever rendering.

Reach for `source="game"` screenshots when the assertion is genuinely
visual (layout, colors, particle bursts, animation poses) and skip them
when state inspection would do.

## Reproducing the timeout deterministically

`script/local-game-capture-diag` (developer-facing, runs against your local
editor) walks through the full bridge end-to-end against the currently-open
scene and prints diagnostics on failure. Use it when you can't tell whether
the bug is in your project, in the plugin, or in the AI's calling pattern.

`script/ci-game-capture-smoke` is the CI equivalent — it requires the
fixture scene `test_project/capture_smoke.tscn` and asserts pixel colors at
known coordinates.
