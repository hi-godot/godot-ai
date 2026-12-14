# Signal HUD

[Download the complete HUD project (ZIP)](../downloads/Signal-HUD.zip?raw=true)

1. Extract the ZIP. Keep all the files together in the `Signal-HUD` folder.
2. In the Godot 4.7 or 4.8 Project Manager, click **Import** and select that folder.
3. Open the project and press **F5**. The demo starts in autoplay. No plugins are required.

Avoid downloading `project.godot` by itself. Godot scans its entire folder for assets, including unrelated files if you open it in Downloads.

Press a key or click its icon to take control. **Space** switches between manual control and autoplay. Damage, regeneration, radar and credit transactions continue in both modes.

| Key | Ability | Effect | Recharge |
| --- | --- | --- | --- |
| Q | Pulse | Sends a scan ring across the skyline | 1.2 s |
| E | Barrier | Raises a shield and adds temporary shield charge | 1.8 s |
| R | Surge | Accelerates the road lights | 3 s |

[Signal](signal.gd) handles timing and input. [Skyline](skyline.gd) draws the city once. [Transit](transit.gd) animates the traffic and road. [Interface](interface.gd) draws the instruments, log and cooldowns.

The [README clip](../images/signal.webp) starts with the [early 2026 recording](../images/huddemo.gif) and wipes into eight seconds of this scene. The [original HUD source](https://github.com/hi-godot/cyberpunk-hud-demo) remains available separately.
