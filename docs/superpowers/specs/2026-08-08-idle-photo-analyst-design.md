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
    / resolution check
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
    (capture time, camera, ISO, aperture, focal length, GPS) injected into
    the prompt text alongside the image. num_ctx=4096 pinned. Strictly
    one call in flight at a time (hardware finding #2).

Stage 3 — Aggregator (code, no model)
    merges stage 0+1+2 into the final record; computes overall_score
    (mean of the four aesthetic dimensions, 1-5 scale, matching the
    source prompts' scoring) and filter flags (missing_gps, low_quality,
    low_aesthetic, uncategorized, manual_review) from thresholds — pure
    logic, no model call.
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
  cv_metrics TEXT,               -- JSON: sharpness, exposure, noise, resolution flags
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
  flags TEXT,                     -- JSON array: missing_gps, low_quality, etc.
  exif TEXT,                      -- JSON snapshot at time of processing
  updated_at TEXT
)
```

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

1. **Dashboard** — current status (idle & running / paused / waiting),
   folder path, progress (stage-aware — e.g. "Stage 1: 142/380, Stage 2:
   12/58"), scrolling activity log, stat tiles (total, keepers with
   `overall_score` ≥4, flagged, average `overall_score`).
2. **Gallery** — thumbnail grid, `overall_score` badge, category tag,
   technical issue icons; filter/sort by `overall_score`, category,
   flagged-only, date.
3. **Detail** — full image, EXIF panel, per-dimension score breakdown,
   written critique text.

## Tech stack

Python via `uv` (per user's standing instruction — `uv run`/`uv add`, never
pip/venv directly). SQLite for storage. Ollama's REST API for both models.
launchd for scheduling the idle-gated invocation. Frontend: simple local
web server reading the same SQLite file — exact framework choice deferred
to the implementation plan.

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
