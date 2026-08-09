# Handoff prompt — Frontend agent (Session B)

Paste everything below the line into a fresh Claude Code session.

**Start this session only after the backend session reports its Task 1 is pushed** — see the coordination note in the prompt below.

---

I'm implementing the frontend dashboard for a local photo-analysis tool. You have zero context on this project, so start by reading these four files in full:

1. `docs/superpowers/specs/2026-08-08-idle-photo-analyst-design.md` — the design spec, especially the "Frontend" section
2. `docs/superpowers/plans/2026-08-08-idle-photo-analyst-frontend.md` — your implementation plan, task by task
3. `schema.sql` — the shared database contract you read from
4. `design_handoff_idle_photo_analyst/README.md` — the visual spec you're matching

**Repo:** `https://github.com/ycs-mb/local-llm-photo-analysis`, branch `develop`.

**What you're building:** a read-only local web dashboard with three views — Dashboard (live status, progress, activity log), Gallery (filterable thumbnail grid), Photo Detail (EXIF + score breakdown + critique). Server-rendered FastAPI + Jinja2 + vanilla JS, **no build step, no npm, no SPA framework**. It reads SQLite directly and has zero dependency on the backend Python package.

**Use the `superpowers:subagent-driven-development` skill** to execute the plan task-by-task. The plan's steps use `- [ ]` checkboxes. It's TDD throughout.

**Key things about this plan:**

- **You don't need the backend to exist or to have ever run.** Task 2 builds `fixtures/seed_sample_db.py`, which creates a sample database and placeholder images covering every display state you need — including skipped rows, flagged photos, and an uncategorized one. Build and test entirely against that.
- **`design_handoff_idle_photo_analyst/Idle Photo Analyst.dc.html` is a static design reference, not code to copy.** It's a Claude-design export using its own templating (`<x-dc>`, `sc-if`) that won't run. Recreate the design in FastAPI/Jinja2 per the plan; use the `.dc.html` and its README for visual comparison only. Fidelity is high — colors, spacing, and layout in the README are final.
- **Never modify `schema.sql`.** It's the contract with the backend session running in parallel. If you need a column that isn't there, stop and tell me rather than adding one.
- **The `/image` route is a real security boundary**, not a formality — it serves arbitrary local files over HTTP. The plan uses path-containment (`root not in resolved.parents`), deliberately *not* a string-prefix check, which is bypassable via a sibling directory sharing the prefix. There's a test for exactly that case; keep it.

**Two spec decisions that the mockup can't show you, so don't infer them from the design file:**
- Skipped photos (screenshots, duplicates, documents) **never appear in the Gallery** — they have no score or category, and the mockup has no card state for that.
- Stat tiles: "Total Photos" counts everything including skips; "Average Score" and "Keepers" count only rows that actually got scored. There's a test asserting `average_score == 3.4` that gates this precisely.

**Project conventions (from my global CLAUDE.md):**
- Python via `uv` only — `uv run`, `uv add`, `uv sync`. Never pip/venv/conda.
- Never push to `main`. Work on `develop` or a feature branch off it.
- Never delete files without asking me first.

**Coordination with the parallel backend session:** the only files both sessions touch are `pyproject.toml` and `uv.lock`. The backend session owns the initial bootstrap — **before you start Task 1, run `git pull` and confirm `pyproject.toml` already exists.** If it does, your Task 1's existence-check will correctly skip re-initializing, and you just add your own dependencies on top. After Task 1, the two plans touch entirely disjoint files (`webapp/` vs `analyzer/`) and run fully in parallel.

Work through the plan in order. If something in the plan turns out to be wrong when you actually run it, trust the machine over the plan and flag the discrepancy to me — several assumptions in this project only broke when real commands ran.
