#!/usr/bin/env python3
"""Backfill historical traccar positions into gps-tracker's SQLite.

One-shot migration. Streams tc_positions from MariaDB via `docker exec`
on the mysql-traccar container, converts knots to mph, normalizes
timestamps to ISO-8601 UTC, and INSERTs into the gps-tracker schema.

Idempotency: refuses to run if any row with
`source_addr = 'backfill@traccar-mariadb'` already exists, unless --force
is given (which deletes those rows first and re-imports).
"""
from __future__ import annotations

import argparse
import os
import shlex
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timezone
from typing import Iterator

KNOTS_TO_MPH = 1.15077945
BACKFILL_SOURCE = "backfill@traccar-mariadb"

# Columns we pull from MariaDB. Casting `valid` because bit(1) round-trips
# poorly through --batch text output.
SELECT_SQL = """
SELECT
  d.uniqueid                                   AS device_id,
  DATE_FORMAT(p.fixtime, '%Y-%m-%dT%H:%i:%sZ') AS fixtime,
  p.latitude                                   AS latitude,
  p.longitude                                  AS longitude,
  p.speed                                      AS speed_knots,
  p.course                                     AS course,
  p.altitude                                   AS altitude,
  p.accuracy                                   AS accuracy,
  CAST(p.valid AS UNSIGNED)                    AS valid,
  DATE_FORMAT(p.servertime, '%Y-%m-%dT%H:%i:%sZ') AS received_at,
  p.id                                         AS legacy_id
FROM tc_positions p
JOIN tc_devices d ON d.id = p.deviceid
WHERE d.uniqueid = '{device_id}'
ORDER BY p.fixtime ASC
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mysql-container", default="mysql-traccar")
    ap.add_argument("--mysql-user", default="traccar")
    ap.add_argument("--mysql-pass", default="yFwzU2dHFTAbWLdu8Uh",
                    help="MariaDB password — defaults to the value in traccar.xml")
    ap.add_argument("--mysql-db", default="traccar")
    ap.add_argument("--sqlite", default="/srv/library/gps/positions.db")
    ap.add_argument("--device-id", default="SARA")
    ap.add_argument("--batch-size", type=int, default=5000)
    ap.add_argument("--force", action="store_true",
                    help="Delete existing backfill rows then re-import")
    ap.add_argument("--use-sudo", action="store_true", default=True,
                    help="Run docker as sudo (default true)")
    args = ap.parse_args()

    # Probe MariaDB and get the source row count.
    src_count = mariadb_count(args)
    print(f"[backfill] source: tc_positions for device '{args.device_id}' = {src_count:,} rows")

    # Open SQLite, ensure schema, handle idempotency.
    os.makedirs(os.path.dirname(args.sqlite), exist_ok=True)
    db = sqlite3.connect(args.sqlite)
    ensure_schema(db)

    existing = db.execute(
        "SELECT COUNT(*) FROM positions WHERE source_addr = ?",
        (BACKFILL_SOURCE,),
    ).fetchone()[0]
    if existing > 0:
        if not args.force:
            print(f"[backfill] {existing:,} backfill rows already present. "
                  "Pass --force to delete and re-import. Aborting.", file=sys.stderr)
            return 2
        print(f"[backfill] --force: deleting {existing:,} prior backfill rows")
        db.execute("DELETE FROM positions WHERE source_addr = ?", (BACKFILL_SOURCE,))
        db.commit()

    insert_stmt = """
        INSERT INTO positions (
          device_id, fixtime, latitude, longitude,
          speed_mph, heading_deg, altitude_m,
          fix_quality, hdop, satellites,
          valid, raw_gprmc, raw_gpgga, received_at, source_addr
        ) VALUES (
          :device_id, :fixtime, :latitude, :longitude,
          :speed_mph, :heading_deg, :altitude_m,
          NULL, NULL, NULL,
          :valid, :raw_gprmc, NULL, :received_at, :source_addr
        )
    """

    # Stream rows from MariaDB and insert into SQLite in batches.
    inserted = 0
    skipped = 0
    started = time.monotonic()
    batch: list[dict] = []

    db.execute("PRAGMA journal_mode = WAL")
    db.execute("PRAGMA synchronous = NORMAL")
    db.execute("BEGIN")

    for row in stream_mariadb(args):
        mapped = map_row(row)
        if mapped is None:
            skipped += 1
            continue
        batch.append(mapped)
        if len(batch) >= args.batch_size:
            db.executemany(insert_stmt, batch)
            db.commit()
            db.execute("BEGIN")
            inserted += len(batch)
            elapsed = time.monotonic() - started
            rate = inserted / elapsed if elapsed > 0 else 0
            print(f"[backfill] inserted {inserted:,} / {src_count:,} "
                  f"({inserted * 100 / src_count:.1f}%) "
                  f"@ {rate:.0f} rows/s",
                  flush=True)
            batch.clear()

    if batch:
        db.executemany(insert_stmt, batch)
        inserted += len(batch)
    db.commit()

    elapsed = time.monotonic() - started

    # Final sanity check.
    final = db.execute(
        "SELECT COUNT(*) FROM positions WHERE source_addr = ?",
        (BACKFILL_SOURCE,),
    ).fetchone()[0]
    db.close()

    print()
    print(f"[backfill] done in {elapsed:.1f}s")
    print(f"  source rows:      {src_count:,}")
    print(f"  inserted:         {inserted:,}")
    print(f"  skipped (bad):    {skipped:,}")
    print(f"  in sqlite now:    {final:,}")
    if final != inserted:
        print(f"  WARNING: sqlite count {final} != inserted {inserted}", file=sys.stderr)
        return 1
    return 0


def ensure_schema(db: sqlite3.Connection) -> None:
    """Create the positions table if it doesn't already exist. Mirrors the
    Dart Storage.open() schema bit-for-bit; if you change one, change both.
    """
    db.executescript("""
        CREATE TABLE IF NOT EXISTS positions (
          id           INTEGER PRIMARY KEY AUTOINCREMENT,
          device_id    TEXT NOT NULL,
          fixtime      TEXT NOT NULL,
          latitude     REAL NOT NULL,
          longitude    REAL NOT NULL,
          speed_mph    REAL,
          heading_deg  REAL,
          altitude_m   REAL,
          fix_quality  INTEGER,
          hdop         REAL,
          satellites   INTEGER,
          valid        INTEGER NOT NULL DEFAULT 1,
          raw_gprmc    TEXT NOT NULL,
          raw_gpgga    TEXT,
          received_at  TEXT NOT NULL,
          source_addr  TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_pos_device_time ON positions(device_id, fixtime);
        CREATE INDEX IF NOT EXISTS idx_pos_fixtime ON positions(fixtime);
    """)


def mariadb_count(args: argparse.Namespace) -> int:
    sql = (
        "SELECT COUNT(*) FROM tc_positions p "
        "JOIN tc_devices d ON d.id = p.deviceid "
        f"WHERE d.uniqueid = '{args.device_id}'"
    )
    out = mysql_batch(args, sql)
    line = next(iter(out.splitlines()))
    return int(line.strip())


def stream_mariadb(args: argparse.Namespace) -> Iterator[dict]:
    sql = SELECT_SQL.format(device_id=args.device_id)
    cmd = mysql_cmd(args) + ["--batch", "--silent", "--raw", "-e", sql]
    proc = subprocess.Popen(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        bufsize=8 * 1024 * 1024,
    )
    assert proc.stdout is not None
    headers = [
        "device_id", "fixtime", "latitude", "longitude",
        "speed_knots", "course", "altitude", "accuracy",
        "valid", "received_at", "legacy_id",
    ]
    for raw in proc.stdout:
        line = raw.decode("utf-8", errors="replace").rstrip("\n").rstrip("\r")
        if not line:
            continue
        fields = line.split("\t")
        if len(fields) != len(headers):
            print(f"[backfill] skipping malformed row ({len(fields)} fields): {line!r}",
                  file=sys.stderr)
            continue
        yield dict(zip(headers, fields))
    proc.wait()
    if proc.returncode != 0:
        err = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
        raise RuntimeError(f"mysql exited {proc.returncode}: {err}")


def mysql_cmd(args: argparse.Namespace) -> list[str]:
    prefix = ["sudo", "docker"] if args.use_sudo else ["docker"]
    return prefix + [
        "exec", "-i", args.mysql_container,
        "mysql", f"-u{args.mysql_user}", f"-p{args.mysql_pass}",
        args.mysql_db,
    ]


def mysql_batch(args: argparse.Namespace, sql: str) -> str:
    cmd = mysql_cmd(args) + ["--batch", "--silent", "--raw", "-e", sql]
    result = subprocess.run(cmd, capture_output=True, check=True)
    return result.stdout.decode("utf-8", errors="replace")


def map_row(row: dict) -> dict | None:
    """Map a MariaDB-shaped row to the gps-tracker SQLite schema."""
    try:
        lat = float(row["latitude"])
        lon = float(row["longitude"])
    except (TypeError, ValueError):
        return None
    # Skip 0,0 positions — traccar emits these when GPS lock is lost.
    if lat == 0 and lon == 0:
        return None

    speed_knots = _maybe_float(row["speed_knots"])
    speed_mph = speed_knots * KNOTS_TO_MPH if speed_knots is not None else None

    altitude = _maybe_float(row["altitude"])
    # Pepwave's TAIP RPV doesn't carry altitude; traccar stores 0 in that case.
    # Treat 0 as absent so we don't pollute future altitude-based queries.
    if altitude == 0:
        altitude = None

    course = _maybe_float(row["course"])
    if course == 0 and speed_knots in (None, 0):
        course = None

    valid_str = row["valid"].strip() if row.get("valid") else "0"
    valid = 1 if valid_str in ("1", "b'1'", "\x01") else 0

    return {
        "device_id": row["device_id"],
        "fixtime": row["fixtime"],
        "latitude": lat,
        "longitude": lon,
        "speed_mph": speed_mph,
        "heading_deg": course,
        "altitude_m": altitude,
        "valid": valid,
        "raw_gprmc": f"BACKFILL:{row['legacy_id']}",
        "received_at": row["received_at"],
        "source_addr": BACKFILL_SOURCE,
    }


def _maybe_float(s: str | None) -> float | None:
    if s is None or s == "" or s == "NULL":
        return None
    try:
        return float(s)
    except ValueError:
        return None


if __name__ == "__main__":
    sys.exit(main())
