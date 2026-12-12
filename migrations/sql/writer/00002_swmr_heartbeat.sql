-- +goose NO TRANSACTION
-- +goose Up

CREATE MATERIALIZED VIEW IF NOT EXISTS swmr.publish_heartbeat
REFRESH EVERY 30 SECOND APPEND
TO swmr.writer_heartbeat
AS SELECT toUInt8(1) AS id, now('UTC') AS observed_at;
