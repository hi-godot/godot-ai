# docs/images manifest

Some assets in this directory are referenced from OUTSIDE the repo, so a
repo-wide grep finding zero references does NOT mean an image is safe to
delete (#716 audit note). Check this manifest first.

Legacy Asset Library references were checked against the listing
(`https://godotengine.org/asset-library/api/asset/5050`) on 2026-07-13 — the
listing hotlinks `raw.githubusercontent.com/hi-godot/godot-ai/main/...` URLs,
so deleting (or moving) any of them breaks the store page immediately.

| File | Used by |
| --- | --- |
| `assetlib.png` | Historical store artwork. Check external listings before removing it. |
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

## Star history

### Data sources, in preference order

1. **Exact history** — `GET /repos/{repo}/stargazers` with
   `Accept: application/vnd.github.star+json`, which returns a `starred_at`
   timestamp per stargazer. This rebuilds the entire curve from scratch and
   corrects any drift, so it is used whenever it is reachable.
2. **Accumulated series** — `star-history.json` on the `star-history` branch,
   a list of `[date, count]` points. When the stargazers endpoint refuses the
   request, the run keeps this history and appends one point from
   `GET /repos/{repo}` → `stargazers_count`, which needs only `metadata=read`.

The series is the chart's memory. A run that cannot reach either source fails
loudly rather than drawing an invented curve.

### Local use

```bash
# Offline, from explicit points — no network, no token.
script/generate-star-history --seed "2026-04-12:0,2026-07-16:1009" --out /tmp/chart.svg

# Against the live API.
STAR_HISTORY_TOKEN=... script/generate-star-history --repo owner/name
```

Rendering is deterministic for a given (repo, data, date) — the starfield is
seeded from the repo name — so unchanged data produces byte-identical output.

[Original outage investigation](https://github.com/hi-godot/godot-ai/blob/91231285bbfdfd9a882288fdfa1b322f45352130/docs/star-history.md).
