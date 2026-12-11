CREATE SCHEMA IF NOT EXISTS $SCHEMA$;
--SPLIT--
CREATE TABLE $SCHEMA$.checkpoints (
  key text PRIMARY KEY,
  payload bytea NOT NULL,
  expires_at timestamptz
);
