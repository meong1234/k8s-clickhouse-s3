"""Run real Goose migrations and close SQL on disposable loopback ClickHouse servers."""
import contextlib
import hashlib
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
CH = os.environ.get("CLICKHOUSE_BIN") or shutil.which("clickhouse")
GOOSE = os.environ.get("GOOSE_BIN") or shutil.which("goose")
PASSWORD = uuid.uuid4().hex


@contextlib.contextmanager
def server():
    with tempfile.TemporaryDirectory(prefix="lending-close-") as directory:
        work = Path(directory)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        (work / "users.xml").write_text("""<clickhouse><profiles><default/></profiles>
<users><default><password/><networks><ip>127.0.0.1</ip></networks><profile>default</profile>
<quota>default</quota><access_management>1</access_management></default></users>
<quotas><default/></quotas></clickhouse>""")
        (work / "config.xml").write_text(f"""<clickhouse><path>{work}/data/</path>
<access_control_path>{work}/access/</access_control_path><users_config>{work}/users.xml</users_config>
<listen_host>127.0.0.1</listen_host><tcp_port>{port}</tcp_port>
<logger><level>warning</level><console>1</console></logger>
<storage_configuration><policies><shared_storage><volumes><main><disk>default</disk></main>
</volumes></shared_storage></policies></storage_configuration></clickhouse>""")
        with (work / "log").open("w") as log:
            proc = subprocess.Popen([CH, "server", "--config-file", "config.xml"],
                                    cwd=work, stdout=log, stderr=log)
            try:
                for _ in range(200):
                    if proc.poll() is not None:
                        raise RuntimeError((work / "log").read_text()[-3000:])
                    try:
                        with socket.create_connection(("127.0.0.1", port), 0.2):
                            break
                    except OSError:
                        time.sleep(0.1)
                else:
                    raise TimeoutError("ClickHouse startup exceeded 20 seconds")
                yield port
            finally:
                proc.terminate()
                try:
                    proc.wait(10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


def migrate(port, role):
    writer = role == "writer"
    digest = hashlib.sha256(PASSWORD.encode()).hexdigest()
    env = dict(os.environ, GOOSE_DRIVER="clickhouse",
               GOOSE_DBSTRING=f"clickhouse://default@127.0.0.1:{port}/default",
               REFRESH_INTERVAL="0", APP_USER="ingest" if writer else "analytics",
               APP_PRIVILEGE="INSERT" if writer else "SELECT", APP_READONLY=str(int(not writer)),
               APP_PASSWORD_HASH=digest, CLOSE_PASSWORD_HASH=digest)
    streams = [("shared", "lending_schema_version")]
    if writer:
        streams.append(("writer", "lending_writer_version"))
    for folder, version_table in streams:
        subprocess.run([GOOSE, "-dir", str(ROOT / "migrations" / "sql" / folder),
                        "-table", version_table, "up"], env=env, check=True)


def client(port, query, user="default", **params):
    cmd = [CH, "client", "--port", str(port), "--user", user, "--multiquery"]
    cmd += [f"--param_{k}={v}" for k, v in params.items()]
    result = subprocess.run(cmd, input=query, capture_output=True, text=True,
                            env=dict(os.environ, CLICKHOUSE_PASSWORD="" if user == "default" else PASSWORD))
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def publish(port, start, end, cutoff):
    run = str(uuid.uuid4())
    client(port, (ROOT / "close/build.sql").read_text(), "portfolio_close",
           start_date=start, end_date=end, cutoff=cutoff, run=run, reason="integration test")
    return run


def inspect(port, release, day, table, fields, user="default"):
    return client(port, f"""SELECT {fields} FROM lending.{table}
        WHERE business_date={{day:Date}} AND run_id IN
        (SELECT run_id FROM lending.published_run(day={{day:Date}},release={{release:UInt64}}))
        FORMAT TSV""", user=user, day=day, release=release)


def test_close():
    if not CH or not GOOSE:
        raise RuntimeError("Set CLICKHOUSE_BIN and GOOSE_BIN or install both on PATH")
    with server() as reader, server() as port:
        migrate(reader, "reader")
        assert client(reader, "SELECT count() FROM system.tables WHERE database='lending' AND engine='MaterializedView'") == "0"
        migrate(port, "writer")
        assert client(port, "SELECT count() FROM system.tables WHERE database='lending' AND engine='MaterializedView'") == "3"
        for _ in range(2):
            client(port, (ROOT / "tests/close/original.sql").read_text(), "ingest")
        publish(port, "2026-03-27", "2026-04-01", "2026-04-01 23:59:59")
        fields = "toInt64(closing_principal),toInt64(closing_unapplied),toInt64(overdue_amount),days_past_due,dpd_bucket"
        original = "800\t5\t0\t0\tcurrent"
        assert inspect(port, 1, "2026-03-31", "snap_loan_daily", fields) == original
        for _ in range(2):
            client(port, (ROOT / "tests/close/reversal.sql").read_text(), "ingest")
        try:
            publish(port, "2026-03-31", "2026-03-31", "2026-04-02 12:00:00")
        except RuntimeError as error:
            assert "Earlier facts changed" in str(error), error
            assert client(port, "SELECT count() FROM lending.close_publication") == "1"
        else:
            raise AssertionError("Partial restatement accepted a stale opening balance")
        publish(port, "2026-03-28", "2026-03-28", "2026-04-02 12:00:00")
        assert inspect(port, 1, "2026-03-31", "snap_loan_daily", fields) == original
        for day, dpd, bucket in [("2026-03-30",30,"1-30"),("2026-03-31",31,"31-60"),("2026-04-01",32,"31-60")]:
            assert inspect(port, 2, day, "snap_loan_daily", fields) == f"1000\t0\t220\t{dpd}\t{bucket}"
        for release, expected in [(1,"1\t0"),(2,"2\t220")]:
            assert inspect(port, release, "2026-03-31", "snap_installment_daily",
                           "count(),toInt64(sum(overdue_amount))") == expected
        # Simulate the order in which shared tables can become visible on an
        # independent reader. This checks the SQL gate, independent of transport.
        for table in ["close_publication", "snap_loan_daily", "snap_installment_daily"]:
            rows = client(port, f"SELECT * FROM lending.{table} FORMAT JSONEachRow")
            client(reader, f"INSERT INTO lending.{table} FORMAT JSONEachRow\n{rows}\n")
            result = inspect(reader, 2, "2026-03-31", "snap_loan_daily", fields, user="analytics")
            if table == "snap_installment_daily":
                assert result == "1000\t0\t220\t31\t31-60"
            else:
                assert result == ""
        assert inspect(reader, 1, "2026-03-31", "snap_loan_daily", fields, user="analytics") == original
        print("Original release preserved; both restated snapshots reconcile through April 1.")


if __name__ == "__main__":
    test_close()
