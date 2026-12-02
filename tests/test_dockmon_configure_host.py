#!/usr/bin/env python3
"""Test harness for scripts/dockmon_configure_host.py against DockMon-like schemas."""

import os
import sqlite3
import subprocess
import sys
import tempfile

SCRIPT = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dockmon_configure_host.py"
)

DOCKER_HOSTS_DDL = """
CREATE TABLE docker_hosts (
    id VARCHAR NOT NULL PRIMARY KEY,
    name VARCHAR NOT NULL UNIQUE,
    url VARCHAR NOT NULL,
    tls_cert TEXT,
    tls_key TEXT,
    tls_ca TEXT,
    security_status VARCHAR,
    is_active BOOLEAN DEFAULT 1,
    created_at DATETIME,
    updated_at DATETIME,
    created_by INTEGER,
    updated_by INTEGER,
    tags TEXT,
    description VARCHAR,
    os_type VARCHAR,
    os_version VARCHAR,
    kernel_version VARCHAR,
    docker_version VARCHAR,
    daemon_started_at VARCHAR,
    total_memory BIGINT,
    num_cpus INTEGER,
    is_podman BOOLEAN DEFAULT 0 NOT NULL,
    connection_type VARCHAR DEFAULT 'local' NOT NULL,
    engine_id VARCHAR,
    replaced_by_host_id VARCHAR,
    host_ip TEXT
)
"""

GLOBAL_SETTINGS_DDL = """
CREATE TABLE global_settings (
    id INTEGER PRIMARY KEY,
    max_retries INTEGER DEFAULT 3,
    retry_delay INTEGER DEFAULT 30,
    default_auto_restart BOOLEAN DEFAULT 0,
    polling_interval INTEGER DEFAULT 2,
    connection_timeout INTEGER DEFAULT 10,
    event_retention_days INTEGER DEFAULT 60,
    first_run_complete BOOLEAN DEFAULT 0
)
"""

failures = []


def check(label, condition, detail=""):
    status = "PASS" if condition else "FAIL"
    print(f"[{status}] {label}" + (f" -> {detail}" if detail and not condition else ""))
    if not condition:
        failures.append(label)


def make_db(path, hosts=(), with_settings=True):
    conn = sqlite3.connect(path)
    conn.execute(DOCKER_HOSTS_DDL)
    if with_settings:
        conn.execute(GLOBAL_SETTINGS_DDL)
        conn.execute("INSERT INTO global_settings (id, first_run_complete) VALUES (1, 0)")
    for host in hosts:
        conn.execute(
            "INSERT INTO docker_hosts (id, name, url, is_active, connection_type, is_podman, "
            "created_at, updated_at) VALUES (?, ?, ?, 1, 'local', 0, '2026-01-01 00:00:00.000000', "
            "'2026-01-01 00:00:00.000000')",
            host,
        )
    conn.commit()
    conn.close()


def run(db_path, env=None):
    environment = dict(os.environ)
    environment.update({
        "DATABASE_PATH": db_path,
        "DOCKMON_PROXY_URL": "tcp://socket-proxy:2375",
        "DOCKMON_HOST_NAME": "Local Docker",
    })
    if env:
        environment.update(env)
    proc = subprocess.run([sys.executable, SCRIPT], capture_output=True, text=True, env=environment)
    return proc


def hosts_of(db_path, columns="id, name, url"):
    conn = sqlite3.connect(db_path)
    rows = conn.execute(f"SELECT {columns} FROM docker_hosts").fetchall()
    conn.close()
    return rows


FULL_COLUMNS = ("id, name, url, connection_type, security_status, is_active, is_podman, "
                "created_at, updated_at")


print("=" * 70)
print("case 1: stale unix:// host is converged to the socket-proxy")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    make_db(db, hosts=[("old-id-1", "Local Docker", "unix:///var/run/docker.sock")])
    proc = run(db)
    print(proc.stdout.strip())
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    rows = hosts_of(db, FULL_COLUMNS)
    check("single host kept", len(rows) == 1, str(rows))
    check("url points at the proxy", rows[0][2] == "tcp://socket-proxy:2375", str(rows))
    check("id preserved", rows[0][0] == "old-id-1", str(rows))
    check("name preserved", rows[0][1] == "Local Docker", str(rows))
    check("connection_type is remote", rows[0][3] == "remote", str(rows))
    check("security_status is insecure", rows[0][4] == "insecure", str(rows))
    check("is_active is set", rows[0][5] == 1, str(rows))
    check("is_podman is set", rows[0][6] == 0, str(rows))
    check("created_at is not null", rows[0][7] is not None, str(rows))
    check("updated_at is not null", rows[0][8] is not None, str(rows))
    conn = sqlite3.connect(db)
    frc = conn.execute("SELECT first_run_complete FROM global_settings").fetchone()[0]
    conn.close()
    check("first_run_complete flipped", frc == 1, str(frc))

print()
print("=" * 70)
print("case 2: empty database gets the Local Docker host created")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    make_db(db)
    proc = run(db)
    print(proc.stdout.strip())
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    rows = hosts_of(db, FULL_COLUMNS)
    check("one host created", len(rows) == 1, str(rows))
    check("named Local Docker", rows[0][1] == "Local Docker", str(rows))
    check("url points at the proxy", rows[0][2] == "tcp://socket-proxy:2375", str(rows))
    check("connection_type is remote", rows[0][3] == "remote", str(rows))
    check("id looks like a uuid", len(rows[0][0]) == 36 and rows[0][0].count("-") == 4, str(rows))

print()
print("=" * 70)
print("case 3: already configured host is left alone (idempotent)")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    make_db(db, hosts=[("keep-id", "Local Docker", "tcp://socket-proxy:2375")])
    proc = run(db)
    print(proc.stdout.strip())
    rows = hosts_of(db, FULL_COLUMNS)
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    check("no duplicate host", len(rows) == 1, str(rows))
    check("id untouched", rows[0][0] == "keep-id", str(rows))

print()
print("=" * 70)
print("case 4: unrelated remote host is not touched")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    make_db(db, hosts=[("remote-1", "Other Host", "tcp://10.0.0.9:2375")])
    proc = run(db)
    print(proc.stdout.strip())
    rows = hosts_of(db)
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    check("remote host untouched", rows[0][2] == "tcp://10.0.0.9:2375", str(rows))
    check("local host not recreated behind the operator's back", len(rows) == 1, str(rows))

print()
print("=" * 70)
print("case 5: re-running is idempotent")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    make_db(db, hosts=[("old-id-1", "Local Docker", "unix:///var/run/docker.sock")])
    run(db)
    first = hosts_of(db, FULL_COLUMNS)
    proc = run(db)
    second = hosts_of(db, FULL_COLUMNS)
    print(proc.stdout.strip())
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    check("host count stable", len(first) == len(second) == 1, f"{first} / {second}")
    check("url stable", first[0][2] == second[0][2] == "tcp://socket-proxy:2375", f"{first} / {second}")
    check("id stable", first[0][0] == second[0][0], f"{first} / {second}")

print()
print("=" * 70)
print("case 6: missing database fails soft")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "missing.db")
    proc = run(db)
    print(proc.stdout.strip())
    print(proc.stderr.strip())
    check("exit code is 0 (does not block the stack)", proc.returncode == 0, proc.stderr)
    check("error reported on stderr", "ERROR" in proc.stderr, proc.stderr)

print()
print("=" * 70)
print("case 7: schema without docker_hosts fails soft")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    conn = sqlite3.connect(db)
    conn.execute(GLOBAL_SETTINGS_DDL)
    conn.execute("INSERT INTO global_settings (id, first_run_complete) VALUES (1, 0)")
    conn.commit()
    conn.close()
    proc = run(db)
    print(proc.stdout.strip())
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    check("warning reported", "WARNING" in proc.stdout, proc.stdout)

print()
print("=" * 70)
print("case 8: legacy schema without the newer columns still works")
print("=" * 70)
with tempfile.TemporaryDirectory() as tmp:
    db = os.path.join(tmp, "dockmon.db")
    conn = sqlite3.connect(db)
    conn.execute(
        "CREATE TABLE docker_hosts (id VARCHAR NOT NULL PRIMARY KEY, name VARCHAR NOT NULL UNIQUE, "
        "url VARCHAR NOT NULL, is_active BOOLEAN DEFAULT 1)"
    )
    conn.execute(
        "INSERT INTO docker_hosts (id, name, url, is_active) VALUES ('old-id-1', 'Local Docker', "
        "'unix:///var/run/docker.sock', 1)"
    )
    conn.commit()
    conn.close()
    proc = run(db)
    print(proc.stdout.strip())
    rows = hosts_of(db)
    check("exit code is 0", proc.returncode == 0, proc.stderr)
    check("url updated", rows[0][2] == "tcp://socket-proxy:2375", str(rows))
    check("id preserved", rows[0][0] == "old-id-1", str(rows))

print()
if failures:
    print(f"FAILED: {len(failures)} check(s): {failures}")
    sys.exit(1)
print("ALL CHECKS PASSED")
