CREATE INDEX IF NOT EXISTS checkpoints_expires_at_idx
  ON $SCHEMA$.checkpoints (expires_at)
  WHERE expires_at IS NOT NULL;
