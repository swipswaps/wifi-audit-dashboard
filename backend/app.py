"""
FastAPI backend for SQLite WAL state, backup snapshots, and point-in-time recovery.
Uses subprocess.Popen (never subprocess.run) when invoking diagnostic commands.
"""

from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
from typing import Any, Dict

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel

DATA_DIR = Path(os.environ.get("WIFI_APP_DATA_DIR", "/data"))
DB_FILE = Path(os.environ.get("WIFI_APP_DB_PATH", str(DATA_DIR / "state.sqlite3")))
BACKUP_DIR = Path(os.environ.get("WIFI_APP_BACKUP_DIR", str(DATA_DIR / "backups")))

DATA_DIR.mkdir(parents=True, exist_ok=True)
BACKUP_DIR.mkdir(parents=True, exist_ok=True)


class NoteCreate(BaseModel):
    title: str
    category: str = "failover"
    details: str


class RestoreRequest(BaseModel):
    backup_name: str


def _connect_db() -> sqlite3.Connection:
    conn = sqlite3.connect(str(DB_FILE), timeout=10.0)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA foreign_keys=ON")
    return conn


def _init_schema() -> None:
    conn = _connect_db()
    try:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS records (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at TEXT NOT NULL,
                title TEXT NOT NULL,
                category TEXT NOT NULL,
                details TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS backup_audit (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at TEXT NOT NULL,
                backup_name TEXT NOT NULL,
                sha256_hex TEXT NOT NULL,
                record_count INTEGER NOT NULL,
                action_type TEXT NOT NULL
            );
            """
        )
        count = conn.execute("SELECT COUNT(*) FROM records").fetchone()[0]
        if count == 0:
            now = datetime.now(timezone.utc).isoformat()
            conn.execute(
                "INSERT INTO records (created_at, title, category, details) VALUES (?, ?, ?, ?)",
                (now, "Baseline Dual-NIC Profile", "policy", "Primary wlp0s20u2 active; secondary wlp2s0b1 standby"),
            )
        conn.commit()
    finally:
        conn.close()


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _popen_capture(cmd: list) -> Dict[str, Any]:
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    out, err = proc.communicate(timeout=5)
    return {"rc": proc.returncode, "stdout": out.strip(), "stderr": err.strip()}


_init_schema()

app = FastAPI(title="Wireless Triage & SQLite Backup/Recovery API", version="1.0.0")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.get("/api/health")
def health() -> Dict[str, Any]:
    conn = _connect_db()
    try:
        mode = conn.execute("PRAGMA journal_mode").fetchone()[0]
        rec_count = conn.execute("SELECT COUNT(*) FROM records").fetchone()[0]
        bkp_count = conn.execute("SELECT COUNT(*) FROM backup_audit").fetchone()[0]
    finally:
        conn.close()
    uname_info = _popen_capture(["uname", "-srnm"])
    return {
        "status": "ok",
        "sqlite_journal_mode": mode,
        "records": rec_count,
        "backups_logged": bkp_count,
        "host_info": uname_info["stdout"],
    }


@app.get("/api/records")
def list_records() -> Dict[str, Any]:
    conn = _connect_db()
    try:
        rows = conn.execute(
            "SELECT id, created_at, title, category, details FROM records ORDER BY id DESC LIMIT 100"
        ).fetchall()
    finally:
        conn.close()
    items = [
        {"id": r[0], "created_at": r[1], "title": r[2], "category": r[3], "details": r[4]}
        for r in rows
    ]
    return {"records": items}


@app.post("/api/records")
def create_record(payload: NoteCreate) -> Dict[str, Any]:
    now = datetime.now(timezone.utc).isoformat()
    conn = _connect_db()
    try:
        cur = conn.execute(
            "INSERT INTO records (created_at, title, category, details) VALUES (?, ?, ?, ?)",
            (now, payload.title, payload.category, payload.details),
        )
        conn.commit()
        new_id = cur.lastrowid
    finally:
        conn.close()
    return {"id": new_id, "created_at": now, "status": "created"}


@app.get("/api/backups")
def list_backups() -> Dict[str, Any]:
    files = sorted(
        [p.name for p in BACKUP_DIR.glob("backup_*.sqlite3")],
        reverse=True,
    )
    conn = _connect_db()
    try:
        audits = conn.execute(
            "SELECT id, created_at, backup_name, sha256_hex, record_count, action_type FROM backup_audit ORDER BY id DESC LIMIT 50"
        ).fetchall()
    finally:
        conn.close()
    return {
        "files": files,
        "audit": [
            {
                "id": a[0],
                "created_at": a[1],
                "backup_name": a[2],
                "sha256": a[3],
                "record_count": a[4],
                "action_type": a[5],
            }
            for a in audits
        ],
    }


@app.post("/api/backup")
def create_backup() -> Dict[str, Any]:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    bname = f"backup_{stamp}.sqlite3"
    bpath = BACKUP_DIR / bname

    src_conn = _connect_db()
    dst_conn = sqlite3.connect(str(bpath))
    try:
        src_conn.execute("PRAGMA wal_checkpoint(PASSIVE)")
        src_conn.backup(dst_conn)
        dst_conn.commit()
        rec_count = src_conn.execute("SELECT COUNT(*) FROM records").fetchone()[0]
    finally:
        dst_conn.close()
        src_conn.close()

    digest = _sha256_file(bpath)
    now = datetime.now(timezone.utc).isoformat()
    conn = _connect_db()
    try:
        conn.execute(
            "INSERT INTO backup_audit (created_at, backup_name, sha256_hex, record_count, action_type) VALUES (?, ?, ?, ?, ?)",
            (now, bname, digest, rec_count, "backup_create"),
        )
        conn.commit()
    finally:
        conn.close()

    return {"status": "backed_up", "backup_name": bname, "sha256": digest, "record_count": rec_count}


@app.post("/api/restore")
def restore_backup(req: RestoreRequest) -> Dict[str, Any]:
    safe_name = os.path.basename(req.backup_name)
    if not safe_name.startswith("backup_") or not safe_name.endswith(".sqlite3"):
        raise HTTPException(status_code=400, detail="Invalid backup file name")
    bpath = BACKUP_DIR / safe_name
    if not bpath.exists():
        raise HTTPException(status_code=404, detail="Backup snapshot not found")

    pre_stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    pre_backup = BACKUP_DIR / f"backup_pre_restore_{pre_stamp}.sqlite3"
    shutil.copy2(str(DB_FILE), str(pre_backup))

    src_conn = sqlite3.connect(str(bpath))
    dst_conn = _connect_db()
    try:
        src_conn.backup(dst_conn)
        dst_conn.commit()
        restored_count = dst_conn.execute("SELECT COUNT(*) FROM records").fetchone()[0]
    finally:
        dst_conn.close()
        src_conn.close()

    digest = _sha256_file(bpath)
    now = datetime.now(timezone.utc).isoformat()
    conn = _connect_db()
    try:
        conn.execute(
            "INSERT INTO backup_audit (created_at, backup_name, sha256_hex, record_count, action_type) VALUES (?, ?, ?, ?, ?)",
            (now, safe_name, digest, restored_count, "backup_restore"),
        )
        conn.commit()
    finally:
        conn.close()

    return {
        "status": "restored",
        "backup_name": safe_name,
        "pre_restore_snapshot": pre_backup.name,
        "record_count": restored_count,
    }
