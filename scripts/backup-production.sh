#!/usr/bin/env bash
# Create a complete production backup. Finalize local retention ONLY after
# the caller has uploaded and verified this archive in S3. No control host.
set -Eeuo pipefail
umask 077
mode=create
label=''
backup_file=''
if [[ "${1:-}" == finalize ]]; then
    [[ $# == 2 ]] || { echo 'Usage: backup-production.sh finalize <backup-file.tgz>' >&2; exit 2; }
    mode=finalize; backup_file="$2"
    [[ "$backup_file" =~ ^lms-backup(-[a-z]+)?-[0-9]{8}T[0-9]{6}Z\.tgz$ ]] || exit 2
else
    [[ $# -le 1 ]] || { echo 'Usage: backup-production.sh [fresh|daily]' >&2; exit 2; }
    label="${1:-}"
    case "$label" in ''|fresh|daily) ;; *) exit 2 ;; esac
fi
readonly compose_dir="${TUTOR_COMPOSE_DIR:-/srv/tutor/frappe_docker}"
readonly site="${TUTOR_SITE:-learn.vladastay.ru}"
readonly backups_dir="/home/frappe/frappe-bench/sites/$site/private/backups"
readonly archive_dir="${TUTOR_BACKUP_ARCHIVE_DIR:-/tmp}"
readonly lock_file="${TUTOR_BACKUP_LOCK_FILE:-/run/lock/lms-backup-production.lock}"
exec 9>"$lock_file"
flock -w 600 9 || { echo 'FAILED: production backup lock unavailable' >&2; exit 1; }
cd "$compose_dir"
compose() {
    docker compose -f compose.yaml -f overrides/compose.mariadb.yaml \
        -f overrides/compose.redis.yaml -f overrides/compose.https.yaml "$@"
}
archive_path=''
metadata=''
cleanup_on_exit() {
    local code=$?
    if [[ "$code" -ne 0 && "$mode" == create ]]; then
        [[ -z "$archive_path" ]] || rm -f -- "$archive_path"
        [[ -z "$metadata" ]] || rm -f -- "$metadata"
    fi
}
trap cleanup_on_exit EXIT
if [[ "$mode" == create ]]; then
    # Clean up abandoned transport archives separately from Frappe sets.
    find "$archive_dir" -maxdepth 1 -name 'lms-backup-*.tgz' -mmin +60 -delete 2>/dev/null || true
    started=$(date +%s)
    compose exec -T backend bench --site "$site" backup --with-files </dev/null 2>&1 | tail -2
    cid=$(compose ps -q backend)
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    prefix=lms-backup; [[ -z "$label" ]] || prefix="$prefix-$label"
    backup_file="$prefix-$ts.tgz"
    archive_path="$archive_dir/$backup_file"
    metadata="$archive_path.retention.json"
    # Keep only the final compressed archive on the host. Docker stdout is
    # binary data, so keep diagnostics on stderr and propagate pipeline errors.
    [[ ! -e "$archive_path" && ! -L "$archive_path" && ! -e "$metadata" && ! -L "$metadata" ]] || {
        archive_path=''; metadata=''
        echo 'FAILED: archive already exists' >&2
        exit 1
    }
    set -C  # Do not overwrite another run's archive.
    docker exec -i "$cid" python3 - "$backups_dir" "$site" "$started" <<'STREAM' | gzip -c > "$archive_path"
import hashlib
import io
import os
from pathlib import Path
import re
import stat
import sys
import tarfile

folder = Path(sys.argv[1])
site = sys.argv[2].replace('.', '_')
started = int(sys.argv[3])
pattern = re.compile(
    r'(\d{8}_\d{6})-' + re.escape(site)
    + r'-(database\.sql\.gz|files\.tar(?:\.gz)?|private-files\.tar(?:\.gz)?|site_config_backup\.json)'
)
members = []
for path in folder.iterdir():
    match = pattern.fullmatch(path.name)
    if match and path.lstat().st_mtime >= started:
        members.append((match[1], match[2], path))
if len(members) != 4 or len({stamp for stamp, _, _ in members}) != 1:
    raise SystemExit('FAILED: expected one fresh backup set of four files')
kinds = {suffix.removesuffix('.gz') for _, suffix, _ in members}
if kinds != {'database.sql', 'files.tar', 'private-files.tar', 'site_config_backup.json'}:
    raise SystemExit('FAILED: incomplete backup set')


class HashingReader:
    def __init__(self, source):
        self.source = source
        self.digest = hashlib.sha256()

    def read(self, size):
        block = self.source.read(size)
        self.digest.update(block)
        return block


checks = []
with tarfile.open(fileobj=sys.stdout.buffer, mode='w|', bufsize=256 * 1024) as archive:
    for _, _, path in sorted(members):
        before = path.lstat()
        if not stat.S_ISREG(before.st_mode) or not before.st_size:
            raise SystemExit('FAILED: expected a non-empty regular file')
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as source:
            info = tarfile.TarInfo(path.name)
            info.size = before.st_size
            info.mode = 0o600
            info.mtime = int(before.st_mtime)
            reader = HashingReader(source)
            archive.addfile(info, reader)
            after = path.lstat()
            if (not os.path.samestat(before, os.fstat(source.fileno()))
                    or not os.path.samestat(before, after)
                    or before.st_ctime_ns != after.st_ctime_ns):
                raise SystemExit('FAILED: backup member changed while streaming')
            checks.append(f'{reader.digest.hexdigest()}  ./{path.name}\n')
    manifest = ''.join(checks).encode()
    info = tarfile.TarInfo('SHA256SUMS')
    info.size = len(manifest)
    info.mode = 0o600
    archive.addfile(info, io.BytesIO(manifest))
STREAM
    backup_sha256=$(sha256sum "$archive_path" | awk '{print $1}')
    backup_size=$(stat -c%s "$archive_path")
    # Read back the compressed stream without extracting any files. Verify
    # the exact bytes that will be uploaded, including the gzip trailer.
    python3 - "$archive_path" "$metadata" "$backup_sha256" <<'MANIFEST'
import gzip
import hashlib
import json
import sys
import tarfile

checks = {}
with gzip.open(sys.argv[1], 'rb') as stream:
    with tarfile.open(fileobj=stream, mode='r|', bufsize=256 * 1024) as archive:
        for member in archive:
            if not member.isfile() or not member.size or '/' in member.name or member.name in checks:
                raise SystemExit('FAILED: invalid archive member')
            source = archive.extractfile(member)
            if member.name == 'SHA256SUMS':
                expected = ''.join(f'{digest}  ./{name}\n' for name, digest in checks.items()).encode()
                if len(checks) != 4 or source.read(len(expected) + 1) != expected or archive.next():
                    raise SystemExit('FAILED: archive checksum verification failed')
                break
            digest = hashlib.sha256()
            for block in iter(lambda: source.read(1024 * 1024), b''):
                digest.update(block)
            checks[member.name] = digest.hexdigest()
        else:
            raise SystemExit('FAILED: missing SHA256SUMS')
    while stream.read(1024 * 1024):
        pass
with open(sys.argv[2], 'x') as metadata:
    json.dump({'sha256': sys.argv[3], 'members': list(checks)}, metadata)
MANIFEST
    printf 'BACKUP_FILE=%s\nBACKUP_SHA256=%s\nBACKUP_SIZE=%s\n' "$backup_file" "$backup_sha256" "$backup_size"
else
    archive_path="$archive_dir/$backup_file"
    metadata="$archive_path.retention.json"
    cid=$(compose ps -q backend)
    # Validate the retained archive before allowing any local deletion.
    python3 - "$archive_path" "$metadata" <<'CHECK'
import hashlib,json,pathlib,sys
p=pathlib.Path(sys.argv[1]);m=json.loads(pathlib.Path(sys.argv[2]).read_text())
h=hashlib.sha256()
with p.open('rb') as f:
 for b in iter(lambda:f.read(8*1024*1024),b''):h.update(b)
if h.hexdigest()!=m['sha256']:raise SystemExit('FAILED: archive changed; local sets retained')
if len(m['members'])!=4:raise SystemExit('FAILED: invalid backup manifest')
CHECK
    backup_names=()
    while IFS= read -r f; do backup_names+=("$f"); done < <(python3 -c 'import json,sys;print("\n".join(json.load(open(sys.argv[1]))["members"]))' "$metadata")
    docker exec -i "$cid" python3 - "$backups_dir" "$site" "${backup_names[@]}" <<'PY_LOCAL_RETENTION'
import pathlib
import re
import sys

folder = pathlib.Path(sys.argv[1])
site = sys.argv[2].replace('.', '_')
names = sys.argv[3:]
pattern = re.compile(
    r'^(\d{8}_\d{6})-' + re.escape(site)
    + r'-(database\.sql\.gz|files\.tar(?:\.gz)?|private-files\.tar(?:\.gz)?|site_config_backup\.json)$'
)
required = {'database', 'public', 'private', 'config'}

def kind(suffix):
    if suffix == 'database.sql.gz':
        return 'database'
    if suffix == 'site_config_backup.json':
        return 'config'
    return 'private' if suffix.startswith('private-') else 'public'

matches = [pattern.fullmatch(name) for name in names]
if len(names) != 4 or len(set(names)) != 4 or not all(matches):
    raise SystemExit('FAILED: local retention requires four canonical backup members')
stamps = {match[1] for match in matches}
if len(stamps) != 1 or {kind(match[2]) for match in matches} != required:
    raise SystemExit('FAILED: mixed or incomplete local backup set; nothing deleted')
for name in names:
    path = folder / name
    if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
        raise SystemExit('FAILED: local backup member missing/empty; nothing deleted')
keep_stamp = stamps.pop()
removed = 0
for path in folder.iterdir():
    match = pattern.fullmatch(path.name)
    if match and match[1] < keep_stamp and path.is_file() and not path.is_symlink():
        path.unlink()
        removed += 1
print(f'Local retention: kept {keep_stamp} (4 files), removed {removed} older files')
PY_LOCAL_RETENTION
    rm -f -- "$metadata"
fi
