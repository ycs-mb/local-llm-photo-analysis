-- Shared contract between the backend pipeline and the frontend dashboard.
-- Single source of truth for the `photos` table — see
-- docs/superpowers/specs/2026-08-08-idle-photo-analyst-design.md ("Data model")
-- for the full field-by-field rationale.

CREATE TABLE IF NOT EXISTS photos (
  path TEXT PRIMARY KEY,
  file_hash TEXT,

  cv_status TEXT NOT NULL DEFAULT 'pending',      -- pending | done
  cv_metrics TEXT,                                  -- JSON: raw sharpness/exposure/noise/
                                                     -- resolution values + sharpness_score/
                                                     -- exposure_score/noise_score (1-5)

  is_skippable TEXT,                                -- screenshot | document |
                                                     -- duplicate_of:<path> | unusable | NULL

  triage_status TEXT NOT NULL DEFAULT 'pending',    -- pending | done | skipped
  moondream_caption TEXT,
  moondream_tags TEXT,                              -- JSON array, free text

  deep_status TEXT NOT NULL DEFAULT 'pending',       -- pending | done | skipped
  aesthetic_scores TEXT,                             -- JSON: composition/framing/lighting/
                                                     -- subject_interest/notes (each 1-5)
  overall_score REAL,                                -- mean of the 4 aesthetic_scores dims

  category TEXT,
  flags TEXT,                                        -- JSON array, see spec Stage 3
  exif TEXT,                                         -- JSON snapshot at time of processing
  updated_at TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE INDEX IF NOT EXISTS idx_photos_overall_score ON photos(overall_score);
CREATE INDEX IF NOT EXISTS idx_photos_category ON photos(category);

-- Second half of the shared contract: lets the frontend show live status
-- without importing anything from the backend package. Singleton row,
-- updated in place by the backend on every stage tick / idle check.
CREATE TABLE IF NOT EXISTS pipeline_status (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  state TEXT NOT NULL DEFAULT 'waiting',   -- idle_running | paused | waiting
  folder TEXT,
  stage1_done INTEGER NOT NULL DEFAULT 0,
  stage1_total INTEGER NOT NULL DEFAULT 0,
  stage2_done INTEGER NOT NULL DEFAULT 0,
  stage2_total INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL DEFAULT (datetime('now'))
);
INSERT OR IGNORE INTO pipeline_status (id) VALUES (1);

-- Append-only, newest-first on read. One row per per-photo result the
-- backend produces — this is the Dashboard's "Activity Log" panel.
CREATE TABLE IF NOT EXISTS activity_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  timestamp TEXT NOT NULL DEFAULT (datetime('now')),
  path TEXT,
  message TEXT NOT NULL
);
