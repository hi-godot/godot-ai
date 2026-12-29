# Reproduce scaled CanvasLayer target capture

This standalone Windows editor fixture uses only synthetic rectangles and calls the add-on’s actual 2D capture handler. It does not install or activate Godot AI, connect a client, or start a server. It needs a visible editor; headless is not a substitute.

Use a clean checkout before the fix (v4.6.2 was tested) and one containing the fix. For each run, in a **fresh**, disposable directory:

1. Copy `fixture.tscn`, the `addons/probe` directory, and `project.template` from this folder. Rename the copied template to `project.godot` and replace both `@VARIANT@` occurrences with `baseline` or `candidate` to match the checkout under test.
2. Copy the corresponding checkout's `plugin/addons/godot_ai` to `addons/godot_ai` in the scratch project. Only the probe should be enabled.
3. For Godot 4.7.2, change the project feature string from `"4.8"` to `"4.7"`. For a unit-scale control run, change `follow_viewport_scale = 1.7` in the copied scene to `1.0`.
4. From the scratch project directory, start a separate portable copy of the matching editor with a blank `_sc_` file next to the executable:

   ```powershell
   & $env:GODOT_BIN --editor --single-window --path . --rendering-method gl_compatibility res://fixture.tscn
   ```

Run sequentially, with the same renderer, screen size, and DPI on each side. The probe tests the actual menu in both states, checks ambiguity with a second menu referencing the same shortcut, restores the initial state, and exits. Check `probe-result.json` and the generated `shot-on.png` and `shot-off.png` where successful. A missing native menu, renderer failure, disabled probe, or missing result file is not a pass. Exit zero on the 4.8 non-unit-scale **baseline** indicates reproduction of the expected failure, not successful target capture.

The corrected handler captures the magenta target with its green asymmetric marker in both states. Compare decoded pixel data only within the same engine, scale, and preview state. On 4.7.2, and on 4.8 at unit scale, the already-working captures should be unchanged.
