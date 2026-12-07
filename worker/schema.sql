CREATE TABLE IF NOT EXISTS version_metadata (
  bundle_id TEXT NOT NULL,
  version_id TEXT NOT NULL,
  display_version TEXT,
  release_date TEXT,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (bundle_id, version_id)
);

CREATE INDEX IF NOT EXISTS idx_version_metadata_bundle
  ON version_metadata (bundle_id);
