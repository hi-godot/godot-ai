# Godot AI banner

Import [project.godot](project.godot) into Godot 4.8 and press **F5** to play the 12-second loop. No plugins are required for playback.

The [vector layers](banner/art.json) trace the [original artwork](../hero.png). Each entry gives the layer’s bounds in the original 3168 × 1344 coordinate system and its SVG paths. The [animation script](banner/animation.gd) loads the layers once and controls the roll, eyes, smile, brain pulses, circuit traces and lettering. Godot AI created the scene and attached the animation script in a live editor.

The [README animation](../images/hero.webp) was rendered with Godot Movie Maker at 1400 × 594 and 30 fps.
