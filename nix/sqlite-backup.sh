#!/usr/bin/env bash
# Nightly consistent backup of the CalCo SQLite database.
#
# Uses SQLite's online .backup API (never cp of a live WAL database),
# verifies integrity before publishing, compresses with zstd, atomically
# publishes without overwriting an existing artifact, and prunes old
# artifacts matching the backup filename pattern.
set -Eeuo pipefail
export LC_ALL=C
umask 077

db_path="${CALCO_SQLITE_DB:-/var/lib/calco/calco.db}"
backup_dir="${CALCO_BACKUP_DIR:-/var/backup/calco}"
retention_days="${CALCO_BACKUP_RETENTION_DAYS:-14}"

case "${retention_days}" in
  ''|*[!0-9]*)
    echo "calco-backup: invalid retention days: ${retention_days}" >&2
    exit 1
    ;;
esac
if [ "${retention_days}" -lt 1 ]; then
  echo "calco-backup: retention days must be positive, got ${retention_days}" >&2
  exit 1
fi

if [ ! -f "${db_path}" ]; then
  echo "calco-backup: database not found: ${db_path}" >&2
  exit 1
fi
if [ ! -d "${backup_dir}" ]; then
  echo "calco-backup: backup directory not found: ${backup_dir}" >&2
  exit 1
fi

gnu_date=0
if date -u -d @0 +%s >/dev/null 2>&1; then
  gnu_date=1
fi
format_epoch() {
  if [ "${gnu_date}" -eq 1 ]; then
    date -u -d "@$1" +%Y%m%d-%H%M%S
  else
    date -u -j -f "%s" "$1" +%Y%m%d-%H%M%S
  fi
}
parse_timestamp() {
  if [ "${gnu_date}" -eq 1 ]; then
    date -u -d "$1" +%s
  else
    date -u -j -f "%Y-%m-%d %H:%M:%S" "$1" +%s
  fi
}
file_mtime() {
  if stat -c '%Y' -- "$1" >/dev/null 2>&1; then
    stat -c '%Y' -- "$1"
  else
    stat -f '%m' -- "$1"
  fi
}

work_dir="$(mktemp -d "${backup_dir}/.calco-backup.XXXXXX")"
cleanup() {
  if [ -n "${work_dir:-}" ] && [ -d "${work_dir}" ]; then
    rm -rf -- "${work_dir}"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

snapshot="${work_dir}/snapshot.db"
# Consistent live snapshot through SQLite's backup API. The source is opened
# read-write by the sqlite3 CLI (the service runs as the database owner), but
# .backup only reads it.
sqlite3 "${db_path}" ".timeout 30000" ".backup '${snapshot}'"

integrity="$(sqlite3 "${snapshot}" 'PRAGMA integrity_check;')"
if [ "${integrity}" != "ok" ]; then
  echo "calco-backup: integrity_check failed: ${integrity}" >&2
  exit 1
fi
fk="$(sqlite3 "${snapshot}" 'PRAGMA foreign_key_check;')"
if [ -n "${fk}" ]; then
  echo "calco-backup: foreign_key_check failed" >&2
  exit 1
fi

# Publish name: UTC timestamp, sortable; advance by seconds on collision so an
# existing backup is never overwritten.
epoch="$(date -u +%s)"
stamp="$(format_epoch "${epoch}")"
dest="${backup_dir}/calco-${stamp}.db.zst"
while [ -e "${dest}" ]; do
  epoch=$((epoch + 1))
  stamp="$(format_epoch "${epoch}")"
  dest="${backup_dir}/calco-${stamp}.db.zst"
done

compressed="${work_dir}/artifact.db.zst"
zstd -q -T0 -o "${compressed}" "${snapshot}"
zstd -q -t "${compressed}"
chmod 0600 "${compressed}"
# Atomic no-clobber publish: ln fails if the destination appeared meanwhile.
ln "${compressed}" "${dest}"

# Retention: only regular files matching the exact backup filename pattern,
# never the newest matching artifact/unrelated files. A file is old when
# either its filename timestamp or its mtime is older than the retention
# window. Newest is chosen by mtime (tie-broken by name) rather than by
# filename so a future-dated filename cannot permanently shield itself from
# mtime-based pruning; the just-published artifact is also always protected.
cutoff=$((epoch - retention_days * 86400))
newest=""
newest_mtime=-1
shopt -s nullglob
matches=( "${backup_dir}"/calco-*.db.zst )
shopt -u nullglob
for file in "${matches[@]}"; do
  base="${file##*/}"
  if [[ "${base}" =~ ^calco-[0-9]{8}-[0-9]{6}\.db\.zst$ ]] && [ -f "${file}" ] && [ ! -L "${file}" ]; then
    mtime="$(file_mtime "${file}")"
    if [ -z "${newest}" ] || [ "${mtime}" -gt "${newest_mtime}" ] || { [ "${mtime}" -eq "${newest_mtime}" ] && [[ "${file}" > "${newest}" ]]; }; then
      newest="${file}"
      newest_mtime="${mtime}"
    fi
  fi
done
for file in "${matches[@]}"; do
  base="${file##*/}"
  if ! [[ "${base}" =~ ^calco-[0-9]{8}-[0-9]{6}\.db\.zst$ ]]; then
    continue
  fi
  if [ ! -f "${file}" ] || [ -L "${file}" ]; then
    continue
  fi
  if [ "${file}" = "${newest}" ] || [ "${file}" = "${dest}" ]; then
    continue
  fi
  datepart="${base#calco-}"
  datepart="${datepart%%-*}"
  timepart="${base#calco-${datepart}-}"
  timepart="${timepart%.db.zst}"
  file_ts=""
  if parsed="$(parse_timestamp "${datepart:0:4}-${datepart:4:2}-${datepart:6:2} ${timepart:0:2}:${timepart:2:2}:${timepart:4:2}" 2>/dev/null)"; then
    file_ts="${parsed}"
  fi
  mtime="$(file_mtime "${file}")"
  if { [ -n "${file_ts}" ] && [ "${file_ts}" -lt "${cutoff}" ]; } || [ "${mtime}" -lt "${cutoff}" ]; then
    rm -f -- "${file}"
  fi
done

echo "calco-backup: published ${dest}"
