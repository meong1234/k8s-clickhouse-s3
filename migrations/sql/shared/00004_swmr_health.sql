-- +goose NO TRANSACTION
-- +goose Up
-- +goose ENVSUB ON
CREATE DATABASE IF NOT EXISTS swmr ENGINE = Atomic;

-- One logical clock row. Readers use max() while replacement parts converge.
CREATE TABLE IF NOT EXISTS swmr.writer_heartbeat
UUID '8947bbbe-978d-483c-a4e5-de777008eb4d'
(
    id UInt8,
    observed_at DateTime('UTC')
)
ENGINE = ReplacingMergeTree(observed_at)
ORDER BY id
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

CREATE SETTINGS PROFILE IF NOT EXISTS lending_application
SETTINGS
    max_threads = 2 CONST,
    max_memory_usage = 536870912 CONST,
    max_execution_time = 900 CONST,
    timeout_overflow_mode = 'throw' CONST
TO ${APP_USER};
-- +goose ENVSUB OFF

-- Report zero rows until this reader sees a recent writer heartbeat.
CREATE VIEW IF NOT EXISTS swmr.ready AS
SELECT max(observed_at) AS watermark
FROM swmr.writer_heartbeat
HAVING watermark BETWEEN now() - INTERVAL 120 SECOND AND now() + INTERVAL 5 SECOND;
