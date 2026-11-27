"""Verifikasi migrasi + uji fungsional pada PostgreSQL sungguhan (pgserver).

Memakai binary psql bawaan pgserver dengan ON_ERROR_STOP=1, dan menangkap
stdout maupun stderr sehingga error SQL tidak bisa lolos tanpa terdeteksi.

Jalankan:
    XDG_RUNTIME_DIR=/tmp/runtime-$UID python3 files/supabase/verify_migrations.py

Hapus /tmp/pgdata lebih dulu untuk memulai dari database kosong.
"""
import glob
import os
import shutil
import subprocess
import sys

import pgserver

BASE = os.path.dirname(os.path.abspath(__file__))
MIGRATIONS = sorted(glob.glob(os.path.join(BASE, "migrations", "*.sql")))
BOOTSTRAP = os.path.join(BASE, "tests", "0000_local_bootstrap.sql")
SMOKE = os.path.join(BASE, "tests", "smoke_test.sql")
DATA_DIR = os.environ.get("PGDATA_DIR", "/tmp/pgdata")


def psql_binary():
    for candidate in (
        os.path.join(os.path.dirname(pgserver.__file__), "pginstall", "bin", "psql"),
        shutil.which("psql") or "",
    ):
        if candidate and os.path.exists(candidate):
            return candidate
    raise SystemExit("psql tidak ditemukan")


def main():
    fresh = "--fresh" in sys.argv
    if fresh and os.path.isdir(DATA_DIR):
        shutil.rmtree(DATA_DIR)

    db = pgserver.get_server(DATA_DIR)
    uri = db.get_uri()
    psql = psql_binary()

    def run_file(path):
        proc = subprocess.run(
            [psql, uri, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-f", path],
            capture_output=True,
            text=True,
        )
        output = (proc.stdout or "") + (proc.stderr or "")
        return proc.returncode, output

    failures = []
    ran = 0

    for path in [BOOTSTRAP] + MIGRATIONS + [SMOKE]:
        label = os.path.relpath(path, BASE)
        code, output = run_file(path)
        ran += 1
        if code != 0:
            failures.append((label, output[-3000:]))
            print(f"FAIL {label}")
        else:
            print(f"OK   {label}")

    print("\n== ringkasan ==")
    print(f"berkas dijalankan: {ran}, gagal: {len(failures)}")
    for label, output in failures:
        print(f"\n--- {label} ---\n{output}")

    if not failures:
        proc = subprocess.run(
            [psql, uri, "-X", "-t", "-A", "-c",
             "select count(*) from pg_tables where schemaname='public';"
             " select count(*) from pg_policies where schemaname='public';"
             " select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace"
             " where n.nspname in ('public','app');"],
            capture_output=True, text=True,
        )
        counts = (proc.stdout or "").split()
        if len(counts) == 3:
            print(f"tabel public: {counts[0]}, policy RLS: {counts[1]}, fungsi: {counts[2]}")
        else:
            print("ringkasan objek tidak terbaca:", proc.stdout, proc.stderr)

    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
