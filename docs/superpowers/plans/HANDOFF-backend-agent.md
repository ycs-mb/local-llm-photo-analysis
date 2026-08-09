# Handoff prompt — Backend agent (Session A)

Paste everything below the line into a fresh Claude Code session.

---

I'm implementing the backend pipeline for a local photo-analysis tool. You have zero context on this project, so start by reading these three files in full:

1. `docs/superpowers/specs/2026-08-08-idle-photo-analyst-design.md` — the design spec (why things are the way they are)
2. `docs/superpowers/plans/2026-08-08-idle-photo-analyst-backend.md` — your implementation plan, task by task
3. `schema.sql` — the shared database contract

**Repo:** `https://github.com/ycs-mb/local-llm-photo-analysis`, branch `develop` (already has all three files committed).

**What you're building:** a Python CLI that scans a photo folder and runs a 4-stage pipeline — CV metrics (pure code) → moondream triage → qwen3-vl aesthetic critique → aggregation — writing results to SQLite, gated so the expensive stages only run while the Mac mini is idle. No frontend code at all; that's a separate session working in parallel.

**Use the `superpowers:subagent-driven-development` skill** to execute the plan task-by-task. The plan's steps use `- [ ]` checkboxes for tracking. It's TDD throughout: write the failing test, run it, implement, run it again, commit.

**Hard constraints — these are not style preferences, they were found by actually breaking this machine:**

- **This is an 8 GB Mac mini M2.** qwen3-vl does not fit comfortably. `num_ctx` must be explicitly pinned on every call (Ollama's default of 262144 tries to allocate a ~35 GB KV cache and fails to load outright).
- **Only one inference call may be in flight at a time, ever.** Two overlapping calls drove this exact machine into 3.2 GB of swap and a request that never returned in 10 minutes. Task 9's concurrency test is the most important test in the plan — if it's flaky or you're tempted to weaken it, stop and re-read the spec's hardware findings first.
- **moondream cannot produce reliable JSON.** It returned literal `"<sub1>"` placeholder tokens as values and invented categories outside the taxonomy. The plan deliberately parses a simple `CAPTION:`/`TAGS:` text format instead. Don't "improve" this into a JSON schema call.
- **Never modify `schema.sql`.** It's the contract with the frontend session running in parallel. If you find a column you need that isn't there, stop and tell me — don't work around it or add one unilaterally.

**Project conventions (from my global CLAUDE.md):**
- Python via `uv` only — `uv run`, `uv add`, `uv sync`. Never pip/venv/conda.
- Never push to `main`. Work on `develop` or a feature branch off it.
- `subprocess.run()` only, never `os.system()`.
- Never delete files without asking me first.

**Coordination with the parallel frontend session:** the only files both sessions touch are `pyproject.toml` and `uv.lock`. To avoid a lockfile merge conflict, **you own the bootstrap** — do your plan's Task 1 (project scaffolding) first, commit, and push it before the frontend session starts its Task 1. Tell me when Task 1 is pushed so I can unblock the other session. After that, the two plans touch entirely disjoint files (`analyzer/` vs `webapp/`) and can run fully in parallel.

Work through the plan in order. Check in with me between tasks if something in the plan looks wrong when you actually try it — several earlier assumptions in this project turned out to be wrong only when the real commands ran, so trust what the machine tells you over what the plan says, and flag the discrepancy.
