# Community addons

Optional addons extend Godot AI with tools for specific workflows. Install them
alongside Godot AI and follow each project's setup instructions. These addons
are maintained by their authors; compatibility below is reported by the addon.

| Addon | What it adds | Requirements |
| --- | --- | --- |
| [Godot AI Terrain Tools](https://github.com/michaltomczykowski/godot-ai-terrain-tools) | Editor tools for heightmap terrain creation, sculpting, erosion, roads, and painting. | Godot 4.7+, Godot AI 4.1+. |
| [Godot AI Animation Toolkit](https://github.com/michaltomczykowski/godot-ai-animation-toolkit) | Author character animations and attach props to animated skeleton bones. | Godot 4.7.2, Godot AI 4.4.2 or later stable. |
| [Godot AI Audio Toolkit](https://github.com/michaltomczykowski/godot-ai-audio-toolkit) | Trim and fade PCM WAV clips, find loop points, and author adaptive music with native interactive audio streams. | Godot 4.7.2, Godot AI 4.4.2, Python 3.11–3.14. |
| [Godot AI 3D Level Tools](https://github.com/michaltomczykowski/godot-ai-3d-level-tools) | Align modular rooms and props by their markers and find mesh surfaces missing lightmap UV2 or normals. | Godot 4.7.2, Godot AI 4.4.2. |

Use `custom_manage` with `op="list"` to discover enabled custom tools in your
project. An addon may also expose selected operations as named `custom_*` tools.

## Publish an addon

See the [custom-tool authoring guide](plugin-architecture.md#custom-tools-third-party-addons).
The terrain addon's [registration code](https://github.com/michaltomczykowski/godot-ai-terrain-tools/blob/main/addons/godot_ai_terrain_tools/plugin.gd)
is an example of registering tools and handling Godot AI reloads.

To add your published addon to this directory, submit a PR with its repository
link, a short description, supported Godot and Godot AI versions, and installation
instructions in the addon's README. Keep entries focused on available addons;
proposals can be listed once there is something users can install.
