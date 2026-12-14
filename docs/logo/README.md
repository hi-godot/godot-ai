# Godot AI banner

[Download the complete logo project (ZIP)](../downloads/Godot-AI-Logo.zip?raw=true)

1. Extract the ZIP. Keep all the files together in the `Godot-AI-Logo` folder.
2. In the Godot 4.8 Project Manager, click **Import** and select that folder.
3. Open the project and press **F5**. The animation loops every 12 seconds. No plugins are required.

Avoid downloading `project.godot` by itself. Godot scans its entire folder for assets, including unrelated files if you open it in Downloads.

The [vector layers](banner/art.json) trace the [original artwork](../hero.png). Each entry gives the layer’s bounds in the original 3168 × 1344 coordinate system and its SVG paths. The [animation script](banner/animation.gd) loads the layers once and controls the roll, eyes, smile, brain pulses, circuit traces and lettering. Godot AI created the scene and attached the animation script in a live editor.

The [README animation](../images/hero.webp) was rendered with Godot Movie Maker at 1400 × 594 and 30 fps.
