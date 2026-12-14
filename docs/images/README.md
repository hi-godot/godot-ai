# docs/images manifest

Some assets in this directory are referenced from OUTSIDE the repo, so a
repo-wide grep finding zero references does NOT mean an image is safe to
delete (#716 audit note). Check this manifest first.

All "External" claims below were verified against the live AssetLib listing
(`https://godotengine.org/asset-library/api/asset/5050`) on 2026-07-13 — the
listing hotlinks `raw.githubusercontent.com/hi-godot/godot-ai/main/...` URLs,
so deleting (or moving) any of them breaks the store page immediately.

| File | Used by |
| --- | --- |
| `assetlib.png` | `README.md` |
| `blockarena.gif` | **External** (Godot Asset Store, not AssetLib 5050): embedded in the description of `store.godotengine.org/asset/dlight/godot-ai` since the 4.3.1 listing update on 2026-10-25. |
| `blockgame.png` | **External**: preview image on AssetLib asset 5050. Dereferenced from the README by #94, but the store listing still hotlinks it — #725 briefly deleted it, which 404'd that preview until this restore. Safe to delete only after the listing drops the preview. |
| `dock-v4.png` | Historical screenshot of the 4.3.1 dock. |
| `dock.png` | **External**: preview image on the frozen v3 AssetLib asset 5050. It intentionally remains available but is no longer embedded in the v4 README because it depicts the v1/v3-era dock. |
| `huddemo.gif` | **External** (Godot Asset Store, not AssetLib 5050): embedded in the description of `store.godotengine.org/asset/dlight/godot-ai` since the 4.3.1 listing update on 2026-10-25. |
| `emberfall.webp` | `README.md` four-second firebreather animation. |
| `emberfall-still.webp` | `README.md` reduced-motion firebreather image. |
| `signal.webp` | `README.md` animated capture of [Signal HUD](../showcase/). |
| `hero.webp` | `README.md` capture of the [animated logo](../logo/). |
| `store-hero.png` | **External**: preview image on AssetLib asset 5050 (see commit 46ba62a). |
| `saveslots.png` | **External**: preview image on AssetLib asset 5050. |
| `../hero.png` | `README.md` reduced-motion logo. **External**: first preview image on AssetLib asset 5050. |
| `../icon.png` | **External**: the AssetLib asset 5050 listing icon (`icon_url`). |

When adding an image used only by an external listing, record it here.
