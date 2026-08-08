# Idle Photo Analyst — Backend Pipeline Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Python CLI that scans a photo folder, runs a 4-stage analysis
pipeline (CV metrics → moondream triage → qwen3-vl aesthetic critique →
aggregation) against local Ollama models, gated so the expensive stages
only ever run while the Mac mini is genuinely idle, writing results to a
shared SQLite database that a separate frontend reads.

**Architecture:** Stage-batched (never per-photo interleaved) pipeline
over a per-file ledger in SQLite. Stage 0 (CV metrics) is pure code.
Stage 1 (moondream) and Stage 2 (qwen3-vl) are Ollama calls, strictly
serialized, with the model unloaded between stages. Stage 3 (aggregator)
is pure code. A `--now` CLI flag runs the whole pipeline synchronously
for development; a separate idle-probe script validates the idle gate in
isolation; `--watch` connects the two for the real deployment. Full
rationale in `docs/superpowers/specs/2026-08-08-idle-photo-analyst-design.md`.

**Tech Stack:** Python 3.12 via `uv`, `sqlite3` (stdlib), `Pillow` (image
handling), `piexif` or `Pillow.ExifTags` (EXIF read), `requests` (Ollama
REST calls), `pytest`. No web framework — that's the frontend plan's job,
sharing only `schema.sql`.

**Shared contract:** `schema.sql` at the repo root defines `photos`,
`pipeline_status` (singleton status row for the Dashboard), and
`activity_log` (append-only, feeds the Activity Log panel). This backend
writes to all three; the frontend only ever reads them — no Python
imports cross between the two packages. Do not change column names/types
without flagging it to whoever's running the frontend plan.

---

## File Structure

```
pyproject.toml
schema.sql                          (already exists — do not recreate)
analyzer/
  __init__.py
  config.py           # all thresholds/constants in one place
  db.py                # schema application + row read/write helpers
  cv_metrics.py        # Stage 0: sharpness/exposure/noise/resolution + 1-5 bucketing
  skip_detection.py    # Stage 0: screenshot + duplicate-hash detection
  taxonomy.py          # category list + fuzzy-match helper (Stage 1 support)
  moondream_stage.py   # Stage 1: caption/tags call, document detection
  idle_gate.py         # idle/load/memory checks + standalone probe entry point
  qwen_stage.py        # Stage 2: aesthetic critique call, concurrency lock, EXIF injection
  aggregator.py        # Stage 3: overall_score + flags
  cli.py               # entry point: --now, --watch, idle-probe subcommands
tests/
  test_db.py
  test_cv_metrics.py
  test_skip_detection.py
  test_taxonomy.py
  test_idle_gate.py
  test_qwen_stage.py
  test_aggregator.py
  fixtures/
    tiny.jpg           # small real/synthetic test image, checked in
```

---

## Task 1: Project scaffolding

**Files:**
- Create: `pyproject.toml`
- Create: `analyzer/__init__.py`
- Create: `tests/fixtures/tiny.jpg`

- [ ] **Step 1: Initialize the project with uv**

Run: `uv init --package --name analyzer .`

**Immediately flatten the layout** — `uv init --package` generates a
src-layout (`src/analyzer/__init__.py`), but every file path in this
plan (and the sibling frontend plan, which adds a flat `webapp/` package
next to it) assumes `analyzer/` sits directly at the repo root. Verified
empirically that hatchling auto-detects the flat layout fine with no
further pyproject.toml changes needed:

Run: `mv src/analyzer analyzer && rmdir src`

Then: `uv add pillow requests numpy scipy pillow-heif` and `uv add --dev pytest`
(numpy/scipy are used directly by `cv_metrics.py` and `skip_detection.py`
in Task 4/5; pillow-heif is required because `scan_folder` in Task 11
includes `.heic` — the default format for recent iPhone photos, plausibly
a large fraction of any real library on this Mac mini, and stock Pillow
cannot decode it — added explicitly here rather than discovered later as
a silent per-photo failure with no fixture ever catching it)

Also ensure `pyproject.toml` has pytest configured to see the repo root
on `sys.path` — needed for the sibling frontend plan's `webapp` package
(which isn't a build target, just a directory) to be importable from
`pytest`, verified empirically to fail without this regardless of which
plan's session initializes the project first:

```toml
[tool.pytest.ini_options]
pythonpath = ["."]
```
Append this to `pyproject.toml` if `[tool.pytest.ini_options]` isn't
already present (harmless no-op if the frontend session already added it).

- [ ] **Step 1b: Register the HEIC decoder**

`uv init` left `analyzer/__init__.py` with a placeholder `main()` stub
that nothing calls (Task 11 points `pyproject.toml`'s entry point directly
at `analyzer.cli:main`, not `analyzer:main`) — replace its contents
entirely:

```python
# analyzer/__init__.py
import pillow_heif
pillow_heif.register_heif_opener()  # makes PIL.Image.open() handle .heic —
                                     # must run once before any real photo
                                     # is opened; package-level import is
                                     # the one place guaranteed to run first
```

- [ ] **Step 2: Generate a tiny test fixture image**

```python
# scripts/make_fixture.py (throwaway, run once, do not commit the script)
from PIL import Image
Image.new("RGB", (400, 300), (60, 90, 120)).save("tests/fixtures/tiny.jpg", quality=85)
```

Run: `uv run python scripts/make_fixture.py && rm scripts/make_fixture.py`

- [ ] **Step 3: Verify the environment**

Run: `uv run python -c "import PIL, requests, sqlite3; print('ok')"`
Expected: `ok`

- [ ] **Step 4: Commit**

```bash
git add pyproject.toml uv.lock analyzer/__init__.py tests/fixtures/tiny.jpg .gitignore
git commit -m "chore: scaffold analyzer package with uv"
```

---

## Task 2: Config module

**Files:**
- Create: `analyzer/config.py`

- [ ] **Step 1: Write the config module directly (constants, no test needed — YAGNI)**

```python
# analyzer/config.py
from pathlib import Path

DB_PATH = Path(__file__).parent.parent / "analyzer.db"
OLLAMA_HOST = "http://localhost:11434"

MOONDREAM_MODEL = "moondream:latest"
QWEN_MODEL = "qwen3-vl:latest"
QWEN_NUM_CTX = 4096          # hard requirement — see spec hardware finding #1
QWEN_MAX_LONG_EDGE = 1024     # resolution decision — see spec

# Idle gate thresholds
IDLE_SECONDS_THRESHOLD = 600       # 10 minutes of no HID input
LOAD_AVG_THRESHOLD = 1.5           # 1-minute load average ceiling
FREE_MEMORY_FLOOR_MB = 3000        # headroom qwen3-vl needs to avoid CPU spillover

# CV metric → 1-5 score bucketing thresholds (tune against real photos later)
SHARPNESS_BUCKETS = [50, 150, 400, 800]     # Laplacian variance; below [0]->1, above [3]->5
EXPOSURE_CLIP_PCT_BUCKETS = [0.15, 0.08, 0.04, 0.01]  # fraction of clipped pixels; higher->lower score
NOISE_BUCKETS = [40, 25, 15, 8]              # stddev in flat regions; higher->lower score

SCREENSHOT_KNOWN_RESOLUTIONS = {
    (2560, 1600), (1920, 1080), (1440, 900), (1512, 982), (3024, 1964),
}

DUPLICATE_HAMMING_THRESHOLD = 4   # perceptual-hash bits that may differ and still count as a duplicate
UNUSABLE_CLIP_PCT = 0.5            # >50% of frame blown out = hard floor, distinct from the softer low_quality flag

DOCUMENT_KEYWORDS = {"receipt", "document", "invoice", "text", "screenshot", "scanned page"}

TAXONOMY = [
    "Landscape", "Architecture", "Urban", "People",
    "Food", "Cultural", "Wildlife", "Adventure",
]
```

- [ ] **Step 2: Commit**

```bash
git add analyzer/config.py
git commit -m "feat: add central config module for pipeline thresholds"
```

---

## Task 3: Database layer

**Files:**
- Create: `analyzer/db.py`
- Test: `tests/test_db.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_db.py
import json
import sqlite3
from pathlib import Path
from analyzer import db

def test_init_db_creates_photos_table(tmp_path):
    conn = db.init_db(tmp_path / "test.db")
    cur = conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='photos'")
    assert cur.fetchone() is not None

def test_upsert_photo_inserts_new_row(tmp_path):
    conn = db.init_db(tmp_path / "test.db")
    db.upsert_photo(conn, "/photos/a.jpg", file_hash="abc123")
    row = db.get_photo(conn, "/photos/a.jpg")
    assert row["path"] == "/photos/a.jpg"
    assert row["cv_status"] == "pending"

def test_upsert_photo_updates_existing_row(tmp_path):
    conn = db.init_db(tmp_path / "test.db")
    db.upsert_photo(conn, "/photos/a.jpg", file_hash="abc123")
    db.update_stage(conn, "/photos/a.jpg", "cv_status", "done",
                     cv_metrics=json.dumps({"sharpness_score": 4}))
    row = db.get_photo(conn, "/photos/a.jpg")
    assert row["cv_status"] == "done"
    assert json.loads(row["cv_metrics"])["sharpness_score"] == 4

def test_pending_for_stage_excludes_skipped(tmp_path):
    conn = db.init_db(tmp_path / "test.db")
    db.upsert_photo(conn, "/photos/a.jpg", file_hash="h1")
    db.upsert_photo(conn, "/photos/b.jpg", file_hash="h2")
    db.update_stage(conn, "/photos/b.jpg", "triage_status", "skipped")
    pending = db.pending_for_stage(conn, "triage_status")
    assert [r["path"] for r in pending] == ["/photos/a.jpg"]
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_db.py -v`
Expected: FAIL — `ModuleNotFoundError` or `AttributeError: module 'analyzer.db' has no attribute 'init_db'`

- [ ] **Step 3: Implement**

```python
# analyzer/db.py
import sqlite3
from pathlib import Path

SCHEMA_PATH = Path(__file__).parent.parent / "schema.sql"

def init_db(path) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.row_factory = sqlite3.Row
    conn.executescript(SCHEMA_PATH.read_text())
    return conn

def upsert_photo(conn, path: str, file_hash: str):
    conn.execute(
        "INSERT INTO photos (path, file_hash) VALUES (?, ?) "
        "ON CONFLICT(path) DO NOTHING",
        (path, file_hash),
    )
    conn.commit()

def get_photo(conn, path: str) -> sqlite3.Row | None:
    return conn.execute("SELECT * FROM photos WHERE path = ?", (path,)).fetchone()

def update_stage(conn, path: str, status_column: str, status_value: str, **fields):
    set_clauses = [f"{status_column} = ?"]
    values = [status_value]
    for col, val in fields.items():
        set_clauses.append(f"{col} = ?")
        values.append(val)
    set_clauses.append("updated_at = datetime('now')")
    values.append(path)
    conn.execute(f"UPDATE photos SET {', '.join(set_clauses)} WHERE path = ?", values)
    conn.commit()

def pending_for_stage(conn, status_column: str) -> list[sqlite3.Row]:
    return conn.execute(
        f"SELECT * FROM photos WHERE {status_column} = 'pending' AND "
        f"(is_skippable IS NULL) ORDER BY path"
    ).fetchall()
```

Note: `pending_for_stage` filters on `is_skippable IS NULL` — a row with
`is_skippable` set should never be "pending" for a later stage; Task 6
and Task 8 are responsible for calling `update_stage(..., 'skipped')`
immediately when they observe `is_skippable` already set, so this filter
is belt-and-suspenders, not the only enforcement.

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_db.py -v`
Expected: 4 passed

- [ ] **Step 5: Commit**

```bash
git add analyzer/db.py tests/test_db.py
git commit -m "feat: add SQLite ledger read/write layer"
```

---

## Task 4: CV metrics (Stage 0)

**Files:**
- Create: `analyzer/cv_metrics.py`
- Test: `tests/test_cv_metrics.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_cv_metrics.py
from PIL import Image
from analyzer import cv_metrics

def test_sharpness_score_high_for_sharp_edges():
    img = Image.new("L", (200, 200), 0)
    for x in range(0, 200, 2):
        for y in range(200):
            img.putpixel((x, y), 255)
    score = cv_metrics.sharpness_score(img)
    assert score >= 4

def test_sharpness_score_low_for_flat_image():
    img = Image.new("L", (200, 200), 128)
    score = cv_metrics.sharpness_score(img)
    assert score <= 2

def test_exposure_score_flags_overexposed():
    img = Image.new("RGB", (100, 100), (255, 255, 255))
    result = cv_metrics.exposure_metrics(img)
    assert result["overexposed"] is True
    assert result["exposure_score"] <= 2

def test_exposure_score_ok_for_midtone_image():
    img = Image.new("RGB", (100, 100), (120, 120, 120))
    result = cv_metrics.exposure_metrics(img)
    assert result["overexposed"] is False
    assert result["exposure_score"] >= 4

def test_resolution_flags_low_res():
    assert cv_metrics.is_low_resolution((800, 600)) is True
    assert cv_metrics.is_low_resolution((4032, 3024)) is False

def test_analyze_returns_full_metrics_dict(tmp_path):
    from PIL import Image as I
    p = tmp_path / "t.jpg"
    I.new("RGB", (1200, 900), (100, 100, 100)).save(p)
    metrics = cv_metrics.analyze(p)
    assert set(metrics) >= {
        "sharpness_score", "exposure_score", "noise_score",
        "low_resolution", "overexposed",
    }

def test_is_unusable_true_for_near_uniform_blur():
    assert cv_metrics.is_unusable({"sharpness_score": 1, "clipped_high_pct": 0, "clipped_low_pct": 0}) is True

def test_is_unusable_true_for_blown_highlights():
    assert cv_metrics.is_unusable({"sharpness_score": 4, "clipped_high_pct": 0.6, "clipped_low_pct": 0}) is True

def test_is_unusable_false_for_normal_photo():
    assert cv_metrics.is_unusable({"sharpness_score": 4, "clipped_high_pct": 0.01, "clipped_low_pct": 0}) is False
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_cv_metrics.py -v`
Expected: FAIL — `ModuleNotFoundError: No module named 'analyzer.cv_metrics'`

- [ ] **Step 3: Implement**

```python
# analyzer/cv_metrics.py
from pathlib import Path
import numpy as np
from PIL import Image
from analyzer.config import SHARPNESS_BUCKETS, EXPOSURE_CLIP_PCT_BUCKETS, NOISE_BUCKETS

def _bucket(value: float, thresholds: list[float], higher_is_better: bool) -> int:
    """Map a raw metric to a 1-5 score given 4 ascending thresholds."""
    order = thresholds if higher_is_better else list(reversed(thresholds))
    score = 1
    for i, t in enumerate(order):
        cond = value >= t if higher_is_better else value <= thresholds[i]
        if cond:
            score = i + 2
    return min(score, 5)

def sharpness_score(img: Image.Image) -> int:
    gray = np.asarray(img.convert("L"), dtype=np.float64)
    # 3x3 Laplacian via manual convolution (no OpenCV dependency)
    kernel = np.array([[0, 1, 0], [1, -4, 1], [0, 1, 0]])
    from scipy.signal import convolve2d  # add scipy via `uv add scipy` if not already present
    lap = convolve2d(gray, kernel, mode="valid")
    variance = float(lap.var())
    return _bucket(variance, SHARPNESS_BUCKETS, higher_is_better=True)

def exposure_metrics(img: Image.Image) -> dict:
    arr = np.asarray(img.convert("L"), dtype=np.uint8)
    total = arr.size
    clipped_high = float((arr == 255).sum()) / total
    clipped_low = float((arr == 0).sum()) / total
    overexposed = clipped_high > 0.05
    underexposed = clipped_low > 0.10
    worst_clip = max(clipped_high, clipped_low)
    score = _bucket(worst_clip, EXPOSURE_CLIP_PCT_BUCKETS, higher_is_better=False)
    return {
        "overexposed": overexposed,
        "underexposed": underexposed,
        "exposure_score": score,
        "clipped_high_pct": clipped_high,
        "clipped_low_pct": clipped_low,
    }

def noise_score(img: Image.Image) -> int:
    arr = np.asarray(img.convert("L"), dtype=np.float64)
    # Sample a flat-ish patch: lowest-variance 32x32 tile in a coarse grid.
    h, w = arr.shape
    best_std = None
    for y in range(0, max(h - 32, 1), 32):
        for x in range(0, max(w - 32, 1), 32):
            tile = arr[y:y + 32, x:x + 32]
            std = float(tile.std())
            if best_std is None or std < best_std:
                best_std = std
    return _bucket(best_std or 0.0, NOISE_BUCKETS, higher_is_better=False)

def is_low_resolution(size: tuple[int, int]) -> bool:
    long_edge = max(size)
    megapixels = (size[0] * size[1]) / 1_000_000
    return long_edge < 1920 or megapixels < 2

def is_unusable(metrics: dict) -> bool:
    """Hard floor (spec: 'near-uniform blur, fully blown highlights') —
    distinct from Stage 3's softer low_quality flag, which is about
    photos worth showing but scoring poorly. This is 'don't even bother
    calling a model on this.'"""
    from analyzer.config import UNUSABLE_CLIP_PCT
    return (
        metrics.get("sharpness_score", 5) <= 1
        or metrics.get("clipped_high_pct", 0) > UNUSABLE_CLIP_PCT
        or metrics.get("clipped_low_pct", 0) > UNUSABLE_CLIP_PCT
    )

def analyze(path: Path) -> dict:
    img = Image.open(path)
    exp = exposure_metrics(img)
    return {
        "sharpness_score": sharpness_score(img),
        "noise_score": noise_score(img),
        "low_resolution": is_low_resolution(img.size),
        "resolution": img.size,
        **exp,
    }
```

Run `uv add scipy` before this step if `scipy` isn't already a dependency.

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_cv_metrics.py -v`
Expected: 6 passed (tune bucket thresholds in `config.py` if the sharp/flat
test values land on the wrong side of a bucket boundary — thresholds are
explicitly approximate per the spec, this is expected tuning, not a bug)

- [ ] **Step 5: Commit**

```bash
git add analyzer/cv_metrics.py tests/test_cv_metrics.py pyproject.toml uv.lock
git commit -m "feat: add Stage 0 CV metrics (sharpness/exposure/noise/resolution)"
```

---

## Task 5: Skip detection (screenshot + duplicate)

**Files:**
- Create: `analyzer/skip_detection.py`
- Test: `tests/test_skip_detection.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_skip_detection.py
from pathlib import Path
from PIL import Image
from analyzer import skip_detection

def test_is_screenshot_matches_known_resolution(tmp_path):
    p = tmp_path / "shot.png"
    Image.new("RGB", (1920, 1080), (255, 255, 255)).save(p)
    assert skip_detection.is_screenshot(p, exif_camera_model=None) is True

def test_is_screenshot_false_when_camera_model_present(tmp_path):
    p = tmp_path / "shot.jpg"
    Image.new("RGB", (1920, 1080), (255, 255, 255)).save(p)
    assert skip_detection.is_screenshot(p, exif_camera_model="Canon EOS R5") is False

def test_perceptual_hash_matches_identical_images(tmp_path):
    p1, p2 = tmp_path / "a.jpg", tmp_path / "b.jpg"
    Image.new("RGB", (400, 300), (10, 20, 30)).save(p1)
    Image.new("RGB", (400, 300), (10, 20, 30)).save(p2)
    h1 = skip_detection.perceptual_hash(p1)
    h2 = skip_detection.perceptual_hash(p2)
    assert skip_detection.hamming_distance(h1, h2) <= 4

def test_perceptual_hash_differs_for_different_images(tmp_path):
    p1, p2 = tmp_path / "a.jpg", tmp_path / "b.jpg"
    Image.new("RGB", (400, 300), (10, 20, 30)).save(p1)
    Image.new("RGB", (400, 300), (240, 200, 5)).save(p2)
    h1 = skip_detection.perceptual_hash(p1)
    h2 = skip_detection.perceptual_hash(p2)
    assert skip_detection.hamming_distance(h1, h2) > 10

def test_hash_str_roundtrip_preserves_hamming_distance(tmp_path):
    p = tmp_path / "a.jpg"
    Image.new("RGB", (400, 300), (10, 20, 30)).save(p)
    h = skip_detection.perceptual_hash(p)
    s = skip_detection.hash_to_str(h)
    assert skip_detection.hamming_distance(h, skip_detection.hash_from_str(s)) == 0
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_skip_detection.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/skip_detection.py
from pathlib import Path
import numpy as np
from PIL import Image
from analyzer.config import SCREENSHOT_KNOWN_RESOLUTIONS

def is_screenshot(path: Path, exif_camera_model: str | None) -> bool:
    if exif_camera_model:
        return False
    with Image.open(path) as img:
        return img.size in SCREENSHOT_KNOWN_RESOLUTIONS

def perceptual_hash(path: Path, hash_size: int = 8) -> np.ndarray:
    """Simple average-hash: resize small, threshold against the mean."""
    with Image.open(path) as img:
        small = img.convert("L").resize((hash_size, hash_size))
        arr = np.asarray(small, dtype=np.float64)
    return (arr > arr.mean()).flatten()

def hamming_distance(h1: np.ndarray, h2: np.ndarray) -> int:
    return int(np.count_nonzero(h1 != h2))

def hash_to_str(h: np.ndarray) -> str:
    """Serializes a hash for storage in cv_metrics JSON — SQLite has no
    array type, and this is simple enough not to need bit-packing."""
    return "".join("1" if b else "0" for b in h)

def hash_from_str(s: str) -> np.ndarray:
    return np.array([c == "1" for c in s])
```

Cross-photo duplicate detection (comparing a new photo's hash against
every already-hashed photo in the ledger) is wired in **Task 11's CLI**,
not here — this module is intentionally just the hash primitive plus the
screenshot check and its string serialization, kept independently
testable.

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_skip_detection.py -v`
Expected: 5 passed

- [ ] **Step 5: Commit**

```bash
git add analyzer/skip_detection.py tests/test_skip_detection.py
git commit -m "feat: add screenshot and perceptual-hash duplicate detection"
```

---

## Task 6: Taxonomy fuzzy matching

**Files:**
- Create: `analyzer/taxonomy.py`
- Test: `tests/test_taxonomy.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_taxonomy.py
from analyzer import taxonomy

def test_match_exact_category():
    assert taxonomy.match_category("Landscape") == "Landscape"

def test_match_case_insensitive_and_close_spelling():
    assert taxonomy.match_category("landscpae") == "Landscape"

def test_match_from_free_text_tag_list():
    assert taxonomy.match_category_from_tags(["mountain view", "wildlife", "nature"]) == "Wildlife"

def test_match_returns_none_when_nothing_close():
    assert taxonomy.match_category("xyzzy_not_a_thing") is None

def test_document_keyword_detection():
    assert taxonomy.looks_like_document(["receipt", "text on paper"]) is True
    assert taxonomy.looks_like_document(["sunset", "beach"]) is False
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_taxonomy.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/taxonomy.py
import difflib
from analyzer.config import TAXONOMY, DOCUMENT_KEYWORDS

def match_category(text: str, cutoff: float = 0.7) -> str | None:
    matches = difflib.get_close_matches(text.title(), TAXONOMY, n=1, cutoff=cutoff)
    return matches[0] if matches else None

def match_category_from_tags(tags: list[str]) -> str | None:
    for tag in tags:
        for category in TAXONOMY:
            if category.lower() in tag.lower():
                return category
    for tag in tags:
        match = match_category(tag)
        if match:
            return match
    return None

def looks_like_document(tags: list[str]) -> bool:
    joined = " ".join(tags).lower()
    return any(keyword in joined for keyword in DOCUMENT_KEYWORDS)
```

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_taxonomy.py -v`
Expected: 5 passed

- [ ] **Step 5: Commit**

```bash
git add analyzer/taxonomy.py tests/test_taxonomy.py
git commit -m "feat: add fuzzy taxonomy matching for moondream's free-text tags"
```

---

## Task 7: Idle gate

**Files:**
- Create: `analyzer/idle_gate.py`
- Test: `tests/test_idle_gate.py`

- [ ] **Step 1: Write failing tests (mocking the three OS signals — the gate logic is what's under test, not macOS itself)**

```python
# tests/test_idle_gate.py
from unittest.mock import patch
from analyzer import idle_gate

@patch("analyzer.idle_gate.hid_idle_seconds", return_value=700)
@patch("analyzer.idle_gate.load_average_1min", return_value=0.5)
@patch("analyzer.idle_gate.free_memory_mb", return_value=4000)
def test_is_idle_true_when_all_three_pass(m1, m2, m3):
    assert idle_gate.is_idle() is True

@patch("analyzer.idle_gate.hid_idle_seconds", return_value=30)
@patch("analyzer.idle_gate.load_average_1min", return_value=0.5)
@patch("analyzer.idle_gate.free_memory_mb", return_value=4000)
def test_is_idle_false_when_recently_used(m1, m2, m3):
    assert idle_gate.is_idle() is False

@patch("analyzer.idle_gate.hid_idle_seconds", return_value=700)
@patch("analyzer.idle_gate.load_average_1min", return_value=3.0)
@patch("analyzer.idle_gate.free_memory_mb", return_value=4000)
def test_is_idle_false_when_load_high_despite_hid_idle(m1, m2, m3):
    """Catches the SSH/remote-activity case named explicitly in the spec."""
    assert idle_gate.is_idle() is False

@patch("analyzer.idle_gate.hid_idle_seconds", return_value=700)
@patch("analyzer.idle_gate.load_average_1min", return_value=0.5)
@patch("analyzer.idle_gate.free_memory_mb", return_value=500)
def test_is_idle_false_when_memory_too_low(m1, m2, m3):
    assert idle_gate.is_idle() is False
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_idle_gate.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/idle_gate.py
import os
import re
import subprocess
from analyzer.config import IDLE_SECONDS_THRESHOLD, LOAD_AVG_THRESHOLD, FREE_MEMORY_FLOOR_MB

def hid_idle_seconds() -> float:
    out = subprocess.run(["ioreg", "-c", "IOHIDSystem"], capture_output=True, text=True).stdout
    match = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', out)
    return int(match.group(1)) / 1_000_000_000 if match else 0.0

def load_average_1min() -> float:
    return os.getloadavg()[0]

def free_memory_mb() -> float:
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    page_size = 16384
    free_pages = int(re.search(r"Pages free:\s+(\d+)", out).group(1))
    return (free_pages * page_size) / (1024 * 1024)

def is_idle() -> bool:
    return (
        hid_idle_seconds() > IDLE_SECONDS_THRESHOLD
        and load_average_1min() < LOAD_AVG_THRESHOLD
        and free_memory_mb() > FREE_MEMORY_FLOOR_MB
    )

def probe_loop(interval_seconds: float = 5.0):
    """Standalone diagnostic — prints all three signals, touches no model,
    processes no photos. Run this before ever wiring idle detection to the
    pipeline (see spec, 'Idle detection')."""
    import time
    while True:
        idle_s, load, free_mb = hid_idle_seconds(), load_average_1min(), free_memory_mb()
        gate = is_idle()
        print(f"idle={idle_s:7.1f}s  load={load:5.2f}  free_mem={free_mb:6.0f}MB  "
              f"gate={'PASS' if gate else 'blocked'}")
        time.sleep(interval_seconds)
```

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_idle_gate.py -v`
Expected: 4 passed

- [ ] **Step 5: Manual verification against the real machine**

Run: `uv run python -c "from analyzer.idle_gate import probe_loop; probe_loop()"`
Watch it print real numbers; Ctrl-C to stop. Confirm `idle` climbs while
you're away from the keyboard and resets when you touch it — this is the
actual acceptance test for the idle gate, per the spec's testing strategy.

- [ ] **Step 6: Commit**

```bash
git add analyzer/idle_gate.py tests/test_idle_gate.py
git commit -m "feat: add idle gate (HID idle time + load average + free memory)"
```

---

## Task 8: Moondream stage (Stage 1)

**Files:**
- Create: `analyzer/moondream_stage.py`
- Test: `tests/test_moondream_stage.py`

- [ ] **Step 1: Write failing tests (mock the Ollama HTTP call — no live model in unit tests)**

```python
# tests/test_moondream_stage.py
from unittest.mock import patch
from analyzer import moondream_stage

@patch("analyzer.moondream_stage._call_moondream")
def test_triage_sets_document_when_tags_match_keywords(mock_call):
    mock_call.return_value = {"caption": "a printed receipt on a table", "tags": ["receipt", "text"]}
    result = moondream_stage.triage("/photos/a.jpg")
    assert result["is_skippable"] == "document"

@patch("analyzer.moondream_stage._call_moondream")
def test_triage_matches_category_from_tags(mock_call):
    mock_call.return_value = {"caption": "a mountain range at sunset", "tags": ["mountain", "landscape"]}
    result = moondream_stage.triage("/photos/b.jpg")
    assert result["category"] == "Landscape"
    assert result["is_skippable"] is None

@patch("analyzer.moondream_stage._call_moondream")
def test_triage_handles_unmatched_category_gracefully(mock_call):
    mock_call.return_value = {"caption": "an abstract pattern", "tags": ["xyzzy"]}
    result = moondream_stage.triage("/photos/c.jpg")
    assert result["category"] is None

@patch("analyzer.moondream_stage.requests.post")
def test_unload_sends_keep_alive_zero(mock_post):
    moondream_stage.unload()
    _, kwargs = mock_post.call_args
    assert kwargs["json"]["keep_alive"] == 0
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_moondream_stage.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/moondream_stage.py
import base64
import json
import re
from pathlib import Path
import requests
from analyzer.config import OLLAMA_HOST, MOONDREAM_MODEL
from analyzer.taxonomy import match_category_from_tags, looks_like_document

PROMPT = (
    "Describe this photo in one caption. Then list 2-4 short subject tags. "
    'Respond as: CAPTION: <text>\\nTAGS: <tag1>, <tag2>, <tag3>'
)

def _call_moondream(path: str) -> dict:
    """Real Ollama call. Note: moondream's JSON output is unreliable
    (spec hardware finding #3) — we deliberately ask for a simple
    CAPTION:/TAGS: text format instead of JSON, and parse it with a
    regex, rather than trusting a JSON schema it won't reliably fill."""
    with open(path, "rb") as f:
        b64 = base64.b64encode(f.read()).decode()
    resp = requests.post(
        f"{OLLAMA_HOST}/api/generate",
        json={"model": MOONDREAM_MODEL, "prompt": PROMPT, "images": [b64], "stream": False},
        timeout=120,
    )
    resp.raise_for_status()
    text = resp.json().get("response", "")
    caption_match = re.search(r"CAPTION:\s*(.+)", text)
    tags_match = re.search(r"TAGS:\s*(.+)", text)
    caption = caption_match.group(1).strip() if caption_match else text.strip()
    tags = [t.strip() for t in tags_match.group(1).split(",")] if tags_match else []
    return {"caption": caption, "tags": tags}

def triage(path: str) -> dict:
    raw = _call_moondream(path)
    tags = raw["tags"]
    is_document = looks_like_document(tags) or looks_like_document([raw["caption"]])
    return {
        "caption": raw["caption"],
        "tags": tags,
        "category": None if is_document else match_category_from_tags(tags),
        "is_skippable": "document" if is_document else None,
    }

def unload():
    """Force-unloads moondream immediately (keep_alive=0, no prompt).
    Must be called after Stage 1 finishes and before Stage 2 starts
    loading qwen3-vl — two resident vision models do not fit in 8GB
    (spec hardware finding #2). Called from cli.py, not automatically
    from triage(), since triage() runs once per photo and unloading
    between every single photo would defeat the point of batching."""
    requests.post(f"{OLLAMA_HOST}/api/generate",
                  json={"model": MOONDREAM_MODEL, "keep_alive": 0}, timeout=30)
```

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_moondream_stage.py -v`
Expected: 4 passed

- [ ] **Step 5: Commit**

```bash
git add analyzer/moondream_stage.py tests/test_moondream_stage.py
git commit -m "feat: add Stage 1 moondream triage (text-format parsing, not JSON)"
```

---

## Task 9: Qwen3-VL stage (Stage 2) — the concurrency-critical one

**Files:**
- Create: `analyzer/qwen_stage.py`
- Test: `tests/test_qwen_stage.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_qwen_stage.py
import threading
import time
from unittest.mock import patch
from analyzer import qwen_stage

# NOTE: critique() calls _downscale(path), which does Image.open(path),
# BEFORE it ever reaches _post_generate. Every test here must pass a real
# image file — the checked-in tests/fixtures/tiny.jpg from Task 1 — or
# _downscale raises FileNotFoundError inside the thread/call before the
# mocked function is ever exercised, silently no-opping the test.
FIXTURE = "tests/fixtures/tiny.jpg"

@patch("analyzer.qwen_stage._post_generate")
def test_critique_pins_num_ctx(mock_post):
    mock_post.return_value = {"response": '{"composition":4,"framing":4,"lighting":3,"subject_interest":4,"notes":"ok"}'}
    qwen_stage.critique(FIXTURE, exif={})
    _, kwargs = mock_post.call_args
    assert kwargs["json"]["options"]["num_ctx"] == 4096

def test_only_one_call_in_flight_at_a_time():
    """Reproduces the exact swap-thrashing scenario from the spec's
    hardware finding #2 — two threads calling critique() concurrently
    must serialize, never overlap."""
    order = []
    def fake_post(*a, **k):
        order.append("start")
        time.sleep(0.05)
        order.append("end")
        return {"response": '{"composition":3,"framing":3,"lighting":3,"subject_interest":3,"notes":"x"}'}

    with patch("analyzer.qwen_stage._post_generate", side_effect=fake_post):
        threads = [threading.Thread(target=qwen_stage.critique, args=(FIXTURE,), kwargs={"exif": {}})
                   for _ in range(3)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
    # Serialized calls produce start,end,start,end,start,end — never start,start,...
    assert order == ["start", "end"] * 3

@patch("analyzer.qwen_stage._post_generate")
def test_critique_injects_exif_into_prompt(mock_post):
    mock_post.return_value = {"response": '{"composition":4,"framing":4,"lighting":4,"subject_interest":4,"notes":"n"}'}
    qwen_stage.critique(FIXTURE, exif={"iso": 400, "aperture": "f/1.8"})
    args, kwargs = mock_post.call_args
    assert "400" in kwargs["json"]["prompt"]
    assert "f/1.8" in kwargs["json"]["prompt"]
```

If the concurrency test above ever passes trivially (e.g. `order` stays
`[]` and the assertion still somehow reports green), stop and treat that
as a bug in the test harness, not a passing result — re-verify by adding
a temporary `assert order != []` first, per the note above about silent
thread failures.

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_qwen_stage.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/qwen_stage.py
import base64
import json
import threading
from io import BytesIO
from pathlib import Path
from PIL import Image
import requests
from analyzer.config import OLLAMA_HOST, QWEN_MODEL, QWEN_NUM_CTX, QWEN_MAX_LONG_EDGE

# Hardware finding #2: overlapping calls to qwen3-vl thrash the machine
# into swap. This lock is the enforcement point — every call to critique()
# goes through it, no matter how many callers exist.
_inference_lock = threading.Lock()

PROMPT_TEMPLATE = """TASK: Analyze this travel photograph and provide aesthetic assessment scores.

Evaluate the image across these dimensions:
Composition (1-5): Rule of thirds, leading lines, balance, golden ratio
Framing (1-5): Subject placement, negative space, cropping effectiveness
Lighting Quality (1-5): Direction, color temperature, mood, golden/blue hour quality
Subject Interest (1-5): Uniqueness, emotional impact, storytelling potential

Image metadata:
Capture time: {capture_datetime}
Camera: {camera_model}
Lens: {lens}
ISO: {iso}
Aperture: {aperture}
Shutter: {shutter}
Focal length: {focal_length}

RESPONSE FORMAT: Provide your response as a JSON object with this exact structure:
{{"composition": <1-5>, "framing": <1-5>, "lighting": <1-5>, "subject_interest": <1-5>, "notes": "<brief analysis>"}}
"""

def _downscale(path: str) -> bytes:
    img = Image.open(path)
    img.thumbnail((QWEN_MAX_LONG_EDGE, QWEN_MAX_LONG_EDGE))
    buf = BytesIO()
    img.convert("RGB").save(buf, format="JPEG", quality=90)
    return buf.getvalue()

def _post_generate(**kwargs) -> dict:
    resp = requests.post(f"{OLLAMA_HOST}/api/generate", **kwargs, timeout=300)
    resp.raise_for_status()
    return resp.json()

def critique(path: str, exif: dict) -> dict:
    prompt = PROMPT_TEMPLATE.format(
        capture_datetime=exif.get("capture_datetime", "unknown"),
        camera_model=exif.get("camera_model", "unknown"),
        lens=exif.get("lens", "unknown"),
        iso=exif.get("iso", "unknown"),
        aperture=exif.get("aperture", "unknown"),
        shutter=exif.get("shutter", "unknown"),
        focal_length=exif.get("focal_length", "unknown"),
    )
    image_bytes = _downscale(path)
    payload = {
        "model": QWEN_MODEL,
        "prompt": prompt,
        "images": [base64.b64encode(image_bytes).decode()],
        "stream": False,
        "options": {"num_ctx": QWEN_NUM_CTX},
    }
    with _inference_lock:
        result = _post_generate(json=payload)
    return json.loads(result["response"])
```

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_qwen_stage.py -v`
Expected: 3 passed. The concurrency test is the one that matters most —
if it's flaky or fails, do not proceed past this task; re-read spec
hardware finding #2 before touching the lock.

- [ ] **Step 5: One real call against the live Ollama server**

Run:
```
uv run python -c "
from analyzer.qwen_stage import critique
print(critique('tests/fixtures/tiny.jpg', exif={}))
"
```
Expected: a dict with `composition`/`framing`/`lighting`/`subject_interest`/`notes`
keys, completing in roughly 20-40s (per spec's clean single-call
measurement). If it hangs past ~2 minutes, stop and run `ollama ps` in
another terminal — a second runner appearing means something outside
this module is issuing a concurrent call.

- [ ] **Step 6: Commit**

```bash
git add analyzer/qwen_stage.py tests/test_qwen_stage.py
git commit -m "feat: add Stage 2 qwen3-vl critique with serialized-call lock"
```

**Also required (deployment-level, not code):** set `OLLAMA_NUM_PARALLEL=1`
and `OLLAMA_MAX_LOADED_MODELS=1` in the launchd plist's environment
(Task 11) — the in-process lock only protects against overlap from
*this* process; the env vars stop Ollama itself from ever trying to run
two model instances regardless of caller.

---

## Task 10: Aggregator (Stage 3)

**Files:**
- Create: `analyzer/aggregator.py`
- Test: `tests/test_aggregator.py`

- [ ] **Step 1: Write failing tests**

```python
# tests/test_aggregator.py
from analyzer import aggregator

def test_overall_score_is_mean_of_four_dimensions():
    scores = {"composition": 4, "framing": 4, "lighting": 2, "subject_interest": 2}
    assert aggregator.overall_score(scores) == 3.0

def test_flags_includes_overexposed_from_cv_metrics():
    cv = {"overexposed": True, "sharpness_score": 4, "noise_score": 4, "low_resolution": False}
    flags = aggregator.compute_flags(cv_metrics=cv, has_gps=True, category="Landscape", overall=4.0)
    assert "overexposed" in flags

def test_flags_includes_blurry_and_noisy_from_low_scores():
    cv = {"overexposed": False, "sharpness_score": 1, "noise_score": 1, "low_resolution": False}
    flags = aggregator.compute_flags(cv_metrics=cv, has_gps=True, category="Landscape", overall=4.0)
    assert "blurry" in flags and "noisy" in flags

def test_flags_includes_missing_gps_and_uncategorized():
    cv = {"overexposed": False, "sharpness_score": 4, "noise_score": 4, "low_resolution": False}
    flags = aggregator.compute_flags(cv_metrics=cv, has_gps=False, category=None, overall=4.0)
    assert "missing_gps" in flags
    assert "uncategorized" in flags

def test_flags_includes_low_aesthetic_below_threshold():
    cv = {"overexposed": False, "sharpness_score": 4, "noise_score": 4, "low_resolution": False}
    flags = aggregator.compute_flags(cv_metrics=cv, has_gps=True, category="Landscape", overall=2.0)
    assert "low_aesthetic" in flags

def test_low_quality_is_composite_of_technical_flags():
    cv = {"overexposed": True, "sharpness_score": 1, "noise_score": 4, "low_resolution": False}
    flags = aggregator.compute_flags(cv_metrics=cv, has_gps=True, category="Landscape", overall=4.0)
    assert "low_quality" in flags
```

- [ ] **Step 2: Run to verify failure**

Run: `uv run pytest tests/test_aggregator.py -v`
Expected: FAIL — module not found

- [ ] **Step 3: Implement**

```python
# analyzer/aggregator.py

def overall_score(aesthetic_scores: dict) -> float:
    dims = ["composition", "framing", "lighting", "subject_interest"]
    return round(sum(aesthetic_scores[d] for d in dims) / len(dims), 2)

def compute_flags(cv_metrics: dict, has_gps: bool, category: str | None, overall: float | None) -> list[str]:
    flags = []
    if cv_metrics.get("overexposed"):
        flags.append("overexposed")
    if cv_metrics.get("underexposed"):
        flags.append("underexposed")
    if cv_metrics.get("sharpness_score", 5) <= 2:
        flags.append("blurry")
    if cv_metrics.get("noise_score", 5) <= 2:
        flags.append("noisy")
    if cv_metrics.get("low_resolution"):
        flags.append("low_resolution")
    technical_issue_count = sum(f in flags for f in ("overexposed", "underexposed", "blurry", "noisy", "low_resolution"))
    if technical_issue_count >= 2:
        flags.append("low_quality")
    if not has_gps:
        flags.append("missing_gps")
    if category is None:
        flags.append("uncategorized")
    if overall is not None and overall < 3:
        flags.append("low_aesthetic")
    if "low_quality" in flags and "low_aesthetic" in flags:
        flags.append("manual_review")
    return flags
```

- [ ] **Step 4: Run to verify pass**

Run: `uv run pytest tests/test_aggregator.py -v`
Expected: 6 passed

- [ ] **Step 5: Commit**

```bash
git add analyzer/aggregator.py tests/test_aggregator.py
git commit -m "feat: add Stage 3 aggregator (overall_score + flags)"
```

---

## Task 11: CLI — `--now` mode

**Files:**
- Create: `analyzer/cli.py`
- Modify: `pyproject.toml` (add `[project.scripts]` entry point)

- [ ] **Step 1: Write the CLI (integration-level; exercised manually in Step 3, not unit-tested — the pieces it wires together are already covered)**

```python
# analyzer/cli.py
import argparse
import hashlib
import json
from pathlib import Path
from PIL import Image, ExifTags
from analyzer import db, cv_metrics, skip_detection, moondream_stage, qwen_stage, aggregator, idle_gate, config
from analyzer.config import DB_PATH

def _file_hash(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()[:65536]).hexdigest()

def _json_safe(value):
    """Pillow returns EXIF numeric fields (FNumber, ExposureTime,
    FocalLength, and everything inside GPSInfo) as IFDRational, which
    json.dumps cannot serialize. Real photos hit this on essentially
    every field; the synthetic tests/fixtures/tiny.jpg has no EXIF at
    all, so this bug is invisible to every test/manual-check in this
    plan unless sanitized here, at the source."""
    from PIL.TiffImagePlugin import IFDRational
    if isinstance(value, IFDRational):
        return float(value)
    if isinstance(value, bytes):
        return value.hex()
    if isinstance(value, dict):
        return {k: _json_safe(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_json_safe(v) for v in value]
    return value

def _read_exif(path: Path) -> dict:
    try:
        img = Image.open(path)
        raw = img._getexif() or {}
        tags = {ExifTags.TAGS.get(k, k): v for k, v in raw.items()}
        exif = {
            "camera_model": tags.get("Model"),
            "lens": tags.get("LensModel"),
            "iso": tags.get("ISOSpeedRatings"),
            "aperture": tags.get("FNumber"),
            "shutter": tags.get("ExposureTime"),
            "focal_length": tags.get("FocalLength"),
            "capture_datetime": tags.get("DateTimeOriginal"),
            "gps": tags.get("GPSInfo"),
        }
        return _json_safe(exif)
    except Exception:
        return {}

def scan_folder(folder: Path, conn):
    for path in sorted(folder.rglob("*")):
        if path.suffix.lower() not in {".jpg", ".jpeg", ".png", ".heic"}:
            continue
        db.upsert_photo(conn, str(path), file_hash=_file_hash(path))

def _log_activity(conn, path: str, message: str):
    """Feeds the Dashboard's Activity Log panel — see schema.sql,
    activity_log. Frontend polls this table directly; no shared code."""
    conn.execute("INSERT INTO activity_log (path, message) VALUES (?, ?)", (path, message))
    conn.commit()

def _update_pipeline_status(conn, **fields):
    """Feeds the Dashboard's status banner / progress bars — see
    schema.sql, pipeline_status (singleton row, id=1)."""
    set_clauses = ", ".join(f"{k} = ?" for k in fields)
    conn.execute(f"UPDATE pipeline_status SET {set_clauses}, updated_at = datetime('now') WHERE id = 1",
                 list(fields.values()))
    conn.commit()

def _stage_counts(conn, status_column: str) -> tuple[int, int]:
    total = conn.execute(f"SELECT COUNT(*) FROM photos WHERE {status_column} != 'pending'").fetchone()[0]
    done = conn.execute(f"SELECT COUNT(*) FROM photos WHERE {status_column} = 'done'").fetchone()[0]
    return done, total

def _find_duplicate(conn, phash_str: str) -> str | None:
    """Compares against already-processed, non-skipped photos only —
    duplicates chain to the original, not to each other."""
    from analyzer.config import DUPLICATE_HAMMING_THRESHOLD
    candidate = skip_detection.hash_from_str(phash_str)
    rows = conn.execute(
        "SELECT path, cv_metrics FROM photos WHERE cv_status='done' AND is_skippable IS NULL"
    ).fetchall()
    for r in rows:
        existing_hash = json.loads(r["cv_metrics"] or "{}").get("phash")
        if not existing_hash:
            continue
        dist = skip_detection.hamming_distance(candidate, skip_detection.hash_from_str(existing_hash))
        if dist <= DUPLICATE_HAMMING_THRESHOLD:
            return r["path"]
    return None

def run_stage0(conn):
    for row in db.pending_for_stage(conn, "cv_status"):
        path = Path(row["path"])
        try:
            exif = _read_exif(path)
            metrics = cv_metrics.analyze(path)
            metrics["phash"] = skip_detection.hash_to_str(skip_detection.perceptual_hash(path))

            is_skip = None
            if skip_detection.is_screenshot(path, exif.get("camera_model")):
                is_skip = "screenshot"
            else:
                dup_path = _find_duplicate(conn, metrics["phash"])
                if dup_path:
                    is_skip = f"duplicate_of:{dup_path}"
                elif cv_metrics.is_unusable(metrics):
                    is_skip = "unusable"
        except Exception as e:
            db.update_stage(conn, row["path"], "cv_status", "failed")
            _log_activity(conn, row["path"], f"stage0 failed: {e}")
            print(f"[stage0] {row['path']} FAILED: {e}")
            continue

        db.update_stage(conn, row["path"], "cv_status", "done",
                         cv_metrics=json.dumps(metrics),
                         exif=json.dumps(exif),
                         is_skippable=is_skip)
        if is_skip:
            db.update_stage(conn, row["path"], "triage_status", "skipped")
            db.update_stage(conn, row["path"], "deep_status", "skipped")
        print(f"[stage0] {row['path']} -> {metrics}")

def run_stage1(conn):
    for row in db.pending_for_stage(conn, "triage_status"):
        try:
            result = moondream_stage.triage(row["path"])
        except Exception as e:
            db.update_stage(conn, row["path"], "triage_status", "failed")
            _log_activity(conn, row["path"], f"stage1 failed: {e}")
            print(f"[stage1] {row['path']} FAILED: {e}")
            continue
        db.update_stage(conn, row["path"], "triage_status", "done",
                         moondream_caption=result["caption"],
                         moondream_tags=json.dumps(result["tags"]),
                         category=result["category"],
                         is_skippable=result["is_skippable"])
        if result["is_skippable"]:
            db.update_stage(conn, row["path"], "deep_status", "skipped")
        done, total = _stage_counts(conn, "triage_status")
        _update_pipeline_status(conn, stage1_done=done, stage1_total=total)
        print(f"[stage1] {row['path']} -> {result}")

def run_stage2(conn):
    for row in db.pending_for_stage(conn, "deep_status"):
        try:
            exif = json.loads(row["exif"] or "{}")
            scores = qwen_stage.critique(row["path"], exif=exif)
        except Exception as e:
            db.update_stage(conn, row["path"], "deep_status", "failed")
            _log_activity(conn, row["path"], f"stage2 failed: {e}")
            print(f"[stage2] {row['path']} FAILED: {e}")
            continue
        db.update_stage(conn, row["path"], "deep_status", "done",
                         aesthetic_scores=json.dumps(scores))
        done, total = _stage_counts(conn, "deep_status")
        _update_pipeline_status(conn, stage2_done=done, stage2_total=total)
        print(f"[stage2] {row['path']} -> {scores}")

def run_stage3(conn):
    rows = conn.execute(
        "SELECT * FROM photos WHERE deep_status = 'done' AND overall_score IS NULL"
    ).fetchall()
    for row in rows:
        try:
            scores = json.loads(row["aesthetic_scores"])
            overall = aggregator.overall_score(scores)
            cv = json.loads(row["cv_metrics"])
            exif = json.loads(row["exif"] or "{}")
            flags = aggregator.compute_flags(
                cv_metrics=cv, has_gps=bool(exif.get("gps")),
                category=row["category"], overall=overall,
            )
        except Exception as e:
            _log_activity(conn, row["path"], f"stage3 failed: {e}")
            print(f"[stage3] {row['path']} FAILED: {e}")
            continue
        conn.execute(
            "UPDATE photos SET overall_score=?, flags=? WHERE path=?",
            (overall, json.dumps(flags), row["path"]),
        )
        conn.commit()
        _log_activity(conn, row["path"],
                      f"-> {overall}/5, {row['category'] or 'uncategorized'}"
                      + (f", {flags[0]}" if flags else ""))
        print(f"[stage3] {row['path']} -> score={overall} flags={flags}")

def run_now(folder: str):
    conn = db.init_db(DB_PATH)
    _update_pipeline_status(conn, state="idle_running", folder=folder)
    scan_folder(Path(folder), conn)
    run_stage0(conn)
    run_stage1(conn)
    moondream_stage.unload()
    _verify_unloaded(config.MOONDREAM_MODEL)
    run_stage2(conn)
    run_stage3(conn)
    _update_pipeline_status(conn, state="waiting")

def _verify_unloaded(model: str, timeout_s: int = 15) -> bool:
    """Polls `ollama ps` after moondream_stage.unload() — spec Architecture
    requires verifying the unload before Stage 2 loads qwen3-vl, not just
    firing the unload request and hoping."""
    import subprocess
    import time
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        out = subprocess.run(["ollama", "ps"], capture_output=True, text=True).stdout
        if model.split(":")[0] not in out:
            return True
        time.sleep(1)
    print(f"[warn] {model} still shows in `ollama ps` after {timeout_s}s — "
          f"proceeding to Stage 2 anyway, watch for swap-thrashing (hardware finding #2)")
    return False

def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    now_cmd = sub.add_parser("now", help="Run the full pipeline immediately, ignoring idle state")
    now_cmd.add_argument("folder")
    sub.add_parser("idle-probe", help="Print idle/load/memory signals in a loop, no processing")
    args = parser.parse_args()

    if args.command == "now":
        run_now(args.folder)
    elif args.command == "idle-probe":
        idle_gate.probe_loop()

if __name__ == "__main__":
    main()
```

Per-photo failures set the stage's status column to `failed` (a fourth
value beyond `schema.sql`'s documented `pending | done | skipped` — no
schema change needed, it's a plain TEXT column) and log the error to
`activity_log` rather than crashing the batch. `pending_for_stage` only
selects `'pending'` rows, so a `failed` photo is not retried on the next
run — a deliberate simplification (ponytail: no retry/backoff system for
v1) rather than an oversight; add retry logic later if failures turn out
to be transient often enough to matter.

- [ ] **Step 2: Wire the entry point**

`uv init` (Task 1) already wrote a `[project.scripts]` block pointing at
the unused `analyzer:main` stub — **replace it** (TOML doesn't allow a
duplicate `[project.scripts]` table, so don't just append a second one):
```toml
[project.scripts]
analyzer = "analyzer.cli:main"
```
Run: `uv sync`

- [ ] **Step 3: Manual end-to-end run against a small real folder**

Run: `mkdir -p /tmp/test_photos && cp tests/fixtures/tiny.jpg /tmp/test_photos/`

Also copy in **one real photo with real camera EXIF (aperture/shutter/
GPS)** — `tiny.jpg` has none, so it never exercises `_json_safe()`, and
this exact bug class (works on the synthetic fixture, breaks on the
first real photo) has already hit this plan once. Any JPEG straight off
a phone or camera works.

Run: `uv run analyzer now /tmp/test_photos`
Expected: prints `[stage0]`, `[stage1]`, `[stage2]`, `[stage3]` lines for
`tiny.jpg` with no exceptions. Inspect the result:
Run: `uv run python -c "from analyzer import db; from analyzer.config import DB_PATH; c=db.init_db(DB_PATH); print(dict(db.get_photo(c, '/tmp/test_photos/tiny.jpg')))"`

- [ ] **Step 4: Commit**

```bash
git add analyzer/cli.py pyproject.toml uv.lock
git commit -m "feat: add --now CLI wiring the full 4-stage pipeline"
```

---

## Task 12: launchd + `--watch` mode

**Files:**
- Create: `analyzer/cli.py` (modify — add `watch` subcommand)
- Create: `deploy/com.user.idlephotoanalyst.plist`

- [ ] **Step 1: Add the watch loop to `cli.py`**

```python
# add to analyzer/cli.py

def run_watch(folder: str, poll_seconds: int = 300):
    import time
    from analyzer import db as _db
    conn = _db.init_db(DB_PATH)
    while True:
        if idle_gate.is_idle():
            print("[watch] idle gate open — running one pipeline pass")
            run_now(folder)
        else:
            _update_pipeline_status(conn, state="paused", folder=folder)
            print("[watch] not idle, skipping this tick")
        time.sleep(poll_seconds)
```

**Explicit v1 decision, not an oversight:** `is_idle()` is checked once
per tick, then `run_now()` processes the *entire* pending backlog with no
idle recheck mid-batch — if the user sits back down mid-run, the current
stage's batch still finishes rather than pausing immediately. Acceptable
for v1 given Stage 2 calls are ~25-40s each (not minutes), so worst case
is a short delay, not the machine staying busy for hours. A per-photo
idle recheck inside `run_stage0`/`run_stage1`/`run_stage2`'s loops would
close this gap if it turns out to matter in practice — note it as a
known follow-up rather than silently discovering it later.

Add to `main()`:
```python
watch_cmd = sub.add_parser("watch", help="Run the pipeline only while the machine is idle")
watch_cmd.add_argument("folder")
...
elif args.command == "watch":
    run_watch(args.folder)
```

- [ ] **Step 2: Write the launchd plist**

```xml
<!-- deploy/com.user.idlephotoanalyst.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.user.idlephotoanalyst</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/bin/uv</string>
        <string>run</string>
        <string>--project</string>
        <string>/REPLACE/WITH/REPO/PATH</string>
        <string>analyzer</string>
        <string>watch</string>
        <string>/REPLACE/WITH/PHOTO/FOLDER</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>OLLAMA_NUM_PARALLEL</key><string>1</string>
        <key>OLLAMA_MAX_LOADED_MODELS</key><string>1</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>/tmp/idlephotoanalyst.log</string>
    <key>StandardErrorPath</key><string>/tmp/idlephotoanalyst.err.log</string>
</dict>
</plist>
```

- [ ] **Step 3: Manual verification (do not load into launchd without user confirmation — this makes the process persistent across reboots)**

Run: `uv run analyzer watch /tmp/test_photos` in the foreground first,
confirm it logs `not idle, skipping this tick` while you're actively
using the machine, and `idle gate open` after being away for the
configured threshold. Only after this manual check does loading the
plist with `launchctl load` become a reasonable next step — flag it to
the user rather than doing it automatically.

- [ ] **Step 4: Commit**

```bash
git add analyzer/cli.py deploy/com.user.idlephotoanalyst.plist
git commit -m "feat: add --watch mode and launchd plist for idle-gated scheduling"
```

---

## Definition of Done

- All tests pass: `uv run pytest -v`
- `uv run analyzer now <folder>` completes end-to-end on a small real
  folder without exceptions and produces sensible rows in `analyzer.db`
- `uv run analyzer idle-probe` prints plausible-looking numbers that
  respond to you actually walking away from the machine
- The qwen3-vl concurrency test (Task 9) passes and the manual live-call
  check completed in well under a minute, not multiple minutes
- All four `is_skippable` states are actually reachable: run `--now`
  against a folder containing a screenshot, a duplicate pair, an
  extremely blurry/blown-out shot, and a photo of a receipt — confirm
  each lands on `screenshot` / `duplicate_of:...` / `unusable` / `document`
  respectively, not just that the detector functions pass in isolation
- After Stage 1 completes during a `--now` run, `ollama ps` briefly shows
  moondream gone before Stage 2's qwen3-vl entry appears — confirms the
  unload/verify step is actually being honored, not just present in code
- A `.heic` file in the test folder processes without a `cv_status='failed'`
  row — confirms `pillow-heif` registration in `analyzer/__init__.py` is
  actually taking effect
- `analyzer/` sits flat at the repo root (not `src/analyzer/`) and
  `uv run analyzer now <folder>` works via the entry point, not just
  `uv run python -m analyzer.cli`
- `schema.sql` was not modified — if it needed to change, the frontend
  plan/agent needs to know before proceeding
