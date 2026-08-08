# Idle Photo Analyst — Design

**Date:** 2026-08-08
**Status:** Draft — pending user review

## Goal

A background tool on a Mac mini that analyzes photos in a folder — technical
quality, aesthetic critique, categorization — using local LLMs via Ollama,
but only while the machine is genuinely idle. Never competes with active use
for CPU/GPU/memory. Results are browsable in a simple local web dashboard.

## Non-goals (v1)

- No MacBook support. Mac mini only: no battery, no lid, no sleep-on-close
  edge cases. If a MacBook is added later, AC-power and lid-state checks
  become new idle-gate conditions — not designed for now.
- No culling/export actions in the frontend. Read-only report. Bulk-select
  and export/move-to-folder is a natural v2 if the reports prove useful
  enough to act on directly.
- No adaptive multi-crop resolution strategy. Fixed downscale only.
- No cloud models, no remote inference.
- No EXIF/XMP writeback to original files. Results live in SQLite only.

## Hardware reality (measured, not assumed)

Target machine: Mac mini M2, **8 GB unified memory**. Three things were
verified empirically against this machine's actual Ollama install
(v0.24.0) before finalizing this design, because assumptions from model
card sizes alone were wrong twice:

1. **qwen3-vl fails to load with default settings.** Ollama defaults it to
   a 262,144-token context window, which demands a ~35 GB CPU-side KV
   cache — an instant failure on 8 GB. `num_ctx` must be explicitly capped
   (tested working: `num_ctx=4096`) in every call. This is a hard
   requirement, not a tuning knob.

2. **Concurrent/overlapping calls to qwen3-vl thrash the machine into
   swap.** Reproduced directly: two overlapping requests caused Ollama to
   spin up a second model runner, evict the first, and push the system to
   3.2 GB of swap usage — the request that triggered this never returned
   within 10 minutes. A single, serialized call (no overlap) completed
   cleanly in 25.25s for a 1024×683 test image (729 image tokens). The
   fix is strict serialization, not a slower model or a smaller resolution
   budget: **only one inference call may be in flight at any time**,
   enforced at both the application level (a lock/semaphore around every
   Ollama call) and the Ollama server level (`OLLAMA_NUM_PARALLEL=1`,
   `OLLAMA_MAX_LOADED_MODELS=1` in the launchd environment).

3. **moondream is unreliable for strict-schema JSON.** Asked to fill a
   category + subcategory JSON template, it echoed the prompt's literal
   placeholder tokens (`"<sub1>"`, `"<sub2>"`) back as values and invented
   a category outside the given taxonomy. Its output must be treated as a
   free-text suggestion that application code fuzzy-matches against the
   fixed taxonomy — never parsed as a trustworthy JSON contract.

These three findings, plus the two open questions below, are the concrete
deltas between "spec as originally sketched in conversation" and "spec as
written here."

## Open decisions closed by default (flag if wrong)

- **Resolution: 1024px long edge**, fixed, for all qwen3-vl calls. Chosen
  over the adaptive two-view (full frame + 100% focus crop) idea because
  the hardware findings above show margins are already thin at a single
  small image; doubling vision-token cost per photo is a v2 bet once real
  throughput on a full library is known.
- **Frontend: read-only report**, not a culling tool. No delete/export/move
  actions in v1.
- **Input: static existing library first.** The mechanism (folder scan →
  diff against a per-file ledger → process what's new) is the same
  mechanism a watched/dynamic folder would use — see Architecture below —
  so "dynamic folder" isn't a separate build later, just running the same
  scan on a timer instead of once by hand.

## Architecture

Stage-batched pipeline — **never interleaved per-photo**, because
alternating between two resident models on 8 GB means constant
load/evict/reload thrashing (see hardware finding #2):

```
Stage 0 — CV metrics (code, no model)
    sharpness (Laplacian variance) / exposure (histogram clipping) / noise
    / resolution check — each also bucketed onto a 1-5 score
    (sharpness_score, exposure_score, noise_score) via fixed thresholds,
    so the frontend can render them on the same bar scale as the VLM's
    1-5 aesthetic dimensions (see Data model, Frontend)
    + screenshot detection (dimensions match a known display resolution,
      no camera-model EXIF)              → sets is_skippable = screenshot
    + duplicate/near-duplicate detection (perceptual hash)
                                          → sets is_skippable = duplicate_of:<path>
    + hard-floor check on the metrics above (e.g. near-uniform blur,
      fully blown highlights) — distinct from the softer "low_quality"
      flag Stage 3 computes for photos worth showing but scoring poorly
                                          → sets is_skippable = unusable
    → runs over the whole batch, no GPU involved, effectively free

    ↓ (all photos, all the time — cheap enough to not gate on idle)

Stage 1 — moondream, batch — runs ONLY on rows where Stage 0 left
    is_skippable null (screenshots/duplicates/unusable shots never reach
    the model — real throughput saved, not just a filtering nicety)
    caption + candidate subject/category tags (free text, fuzzy-matched
    to taxonomy in code, per hardware finding #3). If the caption/tags
    match a small document/receipt keyword set, code sets
    is_skippable = document here — this is why document detection can't
    live in Stage 0: it requires semantic content understanding, not
    pixel metrics.
    → unload (keep_alive:0), verify via `ollama ps` before Stage 2 starts

Stage 2 — qwen3-vl, batch — runs ONLY on rows where is_skippable is still
    null after Stage 0 and Stage 1
    Aesthetic critique prompt (composition, framing, lighting, subject
    interest — the user's AestheticAssessmentAgent prompt), with EXIF
    (capture time, camera, lens, ISO, aperture, shutter speed, focal
    length, GPS) injected into the prompt text alongside the image.
    num_ctx=4096 pinned. Strictly one call in flight at a time (hardware
    finding #2).

Stage 3 — Aggregator (code, no model)
    merges stage 0+1+2 into the final record; computes overall_score
    (mean of the four aesthetic dimensions, 1-5 scale, matching the
    source prompts' scoring) and the full `flags` array from thresholds
    — pure logic, no model call. This array is the single source of
    truth the frontend reads from (Gallery's flag chips are rendered
    directly from it, not re-derived from cv_metrics at display time):
      - `overexposed` / `blurry` / `noisy` — from Stage 0's raw exposure-
        clipping / sharpness / noise checks (the three Gallery chip icons)
      - `low_resolution` — from Stage 0's resolution check; has no
        Gallery chip (Frontend decision below) but still counts toward
        "Flagged for Review" and appears in the Detail view
      - `missing_gps`, `low_quality` (composite of the above four),
        `low_aesthetic`, `uncategorized`, `manual_review` — as before
```

Each stage processes its entire eligible batch before the next stage's
model loads. A run can span multiple idle windows — a large library may
finish Stage 1 across several sessions before Stage 2 ever starts. The
ledger (below) tracks this explicitly so resuming mid-stage is normal
operation, not a special case.

## Data model

SQLite, one row per photo. Per-stage status, not a single boolean —
"triaged but not yet deep-critiqued" is the system's normal resting state:

```
photos(
  path TEXT PRIMARY KEY,
  file_hash TEXT,              -- for dedup / change detection
  cv_status TEXT,               -- pending | done
  cv_metrics TEXT,               -- JSON: raw sharpness/exposure/noise/resolution values,
                                  -- plus sharpness_score/exposure_score/noise_score (1-5,
                                  -- bucketed via fixed thresholds — see Architecture)
  is_skippable TEXT,             -- screenshot | document | duplicate_of:<path> | unusable | null
                                  -- screenshot/duplicate_of/unusable set by Stage 0 (code);
                                  -- document set by Stage 1 (moondream tag match) — see Architecture
  triage_status TEXT,            -- pending | done | skipped
  moondream_caption TEXT,
  moondream_tags TEXT,           -- JSON array, free text
  deep_status TEXT,               -- pending | done | skipped
  aesthetic_scores TEXT,          -- JSON: composition/framing/lighting/subject_interest/notes
                                  -- each dimension 1-5, matching the source prompts' scale
  overall_score REAL,             -- mean of the four aesthetic_scores dimensions, 1-5 scale;
                                  -- computed by Stage 3 — this is the frontend's "score badge"
  category TEXT,
  flags TEXT,                     -- JSON array, values: overexposed, blurry, noisy,
                                  -- low_resolution, missing_gps, low_quality,
                                  -- low_aesthetic, uncategorized, manual_review
                                  -- (full derivation rules in Architecture, Stage 3)
  exif TEXT,                      -- JSON snapshot at time of processing
  updated_at TEXT
)
```

`triage_status`/`deep_status` are set directly to `skipped` (not run at
all) whenever `is_skippable` was already set by an earlier stage —
Stage 1 never calls moondream on a Stage-0 skip, Stage 2 never calls
qwen3-vl on any skip from Stage 0 or Stage 1.

This table is simultaneously: the processing ledger (drives what work is
left), the dedup mechanism for a future watched folder (unprocessed paths
are new arrivals), and the frontend's entire data source.

The category taxonomy (Landscape/Architecture/People/Food/Wildlife/Urban/
etc., from the user's FilteringCategorizationAgent prompt) that
`moondream_tags` gets fuzzy-matched against is user-supplied and lives
outside this document — treat it as a config input to Stage 1, not
something this spec defines.

## Idle detection

Mac mini only, so no battery/lid branching. The gate is an AND of:

- `HIDIdleTime` (via `ioreg -c IOHIDSystem`) above a threshold
- System load average below a threshold (catches remote/SSH activity that
  doesn't touch local HID but still means the machine is busy — this is
  exactly the "don't hinder my work" failure mode named as the whole point
  of the project)
- Free memory above a floor sufficient for qwen3-vl to load without CPU
  layer spillover (hardware finding #1/#2 show margins are thin even when
  "idle" by the first two measures alone — a busy foreground app can
  starve the model even with no HID activity for an hour)

A **standalone idle-probe script** — prints all three signals on a loop,
touches no model, processes no photos — is built and used *before* wiring
anything else, specifically so idle behavior can be validated by walking
away from the machine without waiting through a real analysis run each
time, and so an SSH session or a busy background app can be seen making
the gate correctly refuse to fire.

## Testing strategy

Two independently testable halves, matching the two real risks (does the
pipeline work? does idle-detection behave?):

- **`--now` mode**: run the full pipeline (all 4 stages) against a folder
  immediately, synchronously, in the foreground, regardless of idle state.
  This is the primary dev/test loop — most iteration never involves idle
  detection at all.
- **Idle probe** (above): run standalone, watch the printed signals while
  deliberately using and then stepping away from the machine, before ever
  connecting it to the pipeline.
- **`--watch` mode** (final integration): the idle probe gates invocations
  of the same pipeline `--now` runs use. Connecting these two pieces is
  the last step, not the main testing surface.

## Frontend

Local web page, read-only, backed directly by the SQLite table above.

**Design reference:** `design_handoff_idle_photo_analyst/` (README.md +
`Idle Photo Analyst.dc.html`) is a high-fidelity static prototype —
colors, typography, spacing, and layout are final and should be recreated
pixel-perfectly; only data-wiring is new work. Dark theme throughout
(`#0D0F12` app background, `#16191E` surfaces, `#4FD1C5` accent), Geist /
Geist Mono typography, 8px spacing scale — full token table in the
handoff README. Persistent sidebar (Dashboard/Gallery nav) + content
panel shell, both scrolling independently.

1. **Dashboard** (default view) — status banner (idle & running / paused
   (user active) / waiting for idle, colored status dot, pulsing only in
   the running state), folder path, progress bar + label, four stat tiles
   (Total Photos, Keepers = `overall_score` ≥ 4, Flagged for Review,
   Average Score), scrolling activity log (newest first: timestamp,
   filename, one-line result).
   - The mockup's single progress bar assumes one linear count; the real
     pipeline is stage-batched (Architecture), so this needs a stage-aware
     progress readout (e.g. "Stage 1: 142/380 · Stage 2: 12/58") rather
     than one bar — same visual slot, different underlying data.
2. **Gallery** — thumbnail grid, `overall_score` badge (top-left, 1-5),
   flag-icon chips (top-right), category pill + filename footer. Sort by
   score/date, filter by category (**use the full 8-category taxonomy
   from the FilteringCategorizationAgent prompt — Landscape, Architecture,
   Urban, People, Food, Cultural, Wildlife, Adventure** — the mockup's
   6-item dropdown is illustrative sample data, not a constraint), and a
   flagged-only toggle.
   - The mockup defines exactly three flag-chip icons: overexposed, blurry
     (motion blur), noisy. A `low_resolution` flag (Stage 0 computes one)
     has no corresponding gallery chip in this design — v1 decision:
     low-resolution photos surface only in the Detail view's score
     breakdown, not as a distinct gallery badge. Add a fourth chip icon
     later if this turns out to matter in practice.
3. **Detail** (opened from a gallery card) — large image (letterboxed,
   `object-fit: contain` on black), right rail with filename/score/
   category header, EXIF panel (Camera, Lens, ISO, Aperture, Shutter,
   Focal Length, Date), a 7-row score breakdown (Sharpness, Exposure,
   Noise, Composition, Framing, Lighting, Subject Interest — all on the
   same 1-5 bar, per the `_score` normalization added in Data model), and
   the critique paragraph from Stage 2.

No delete/export actions anywhere — matches the read-only decision above.

**Skipped rows (`is_skippable` set) and the frontend:** the mockup has no
card state for a photo with no score/category/caption, so v1 doesn't
invent one — **skipped rows never appear in the Gallery grid at all.**
They still exist in SQLite and count toward pipeline progress. Stat-tile
semantics, made explicit because the mockup's sample data can't show
this distinction:
- **Total Photos** — every row in the table, including skips.
- **Average Score** / **Keepers (≥4)** — computed only over rows with a
  non-null `overall_score` (i.e. rows that reached Stage 2); skips are
  excluded, not counted as zero.
- **Flagged for Review** — count of rows with a non-empty `flags` array.
  Independent of `is_skippable`: skips aren't "flagged," they were
  automatically triaged out and need no human attention.

**EXIF panel omits GPS** intentionally — GPS is captured and used for the
`missing_gps` flag, but isn't shown as a Detail-view row, matching the
mockup's field list exactly.

## Tech stack

Python via `uv` (per user's standing instruction — `uv run`/`uv add`, never
pip/venv directly). SQLite for storage. Ollama's REST API for both models.
launchd for scheduling the idle-gated invocation.

**Frontend: server-rendered HTML (FastAPI + Jinja2) + vanilla JS**, no
build step. The mockup's own interactivity (view switching, gallery
sort/filter) is already plain client-side DOM logic over an in-memory
array — a full SPA framework and Node toolchain would be strictly more
moving parts than this single-user, read-only, 3-view dashboard needs.
Plain CSS custom properties carry the design tokens (colors/spacing/
radius) from the handoff README directly. Live-updating pieces (progress,
activity log) poll a small JSON endpoint on an interval; everything else
is server-rendered from SQLite on page load.

## Risks carried into implementation

- Swap-thrashing (finding #2) is a hard failure mode, not just a
  performance concern — an unattended overnight run that hits it could
  hang for the rest of the idle window. The concurrency lock is
  non-negotiable, not a nice-to-have.
- moondream's free-text tagging (finding #3) needs a real fuzzy-matching
  strategy against the taxonomy, not a hopeful `format: "json"` flag.
- Stage 2 throughput on a real library (hundreds of photos) is still
  unmeasured beyond a single clean call — worth an early real-library dry
  run before assuming a full library finishes in a reasonable number of
  idle nights.
