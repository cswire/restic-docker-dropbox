#!/usr/bin/env bash
# docker-backup.sh — back up Docker volumes, bind mounts, compose projects and
# database dumps to a restic repository (Dropbox via rclone).
#
# Usage:
#   docker-backup.sh               run a backup (+ retention, + weekly check)
#   docker-backup.sh --list-paths  show what would be backed up, then exit
#   docker-backup.sh --dumps-only  only produce the database dumps
#
# Config: /etc/restic/restic.env  (override with ENV_FILE=/path)

set -Eeuo pipefail

ENV_FILE="${ENV_FILE:-/etc/restic/restic.env}"
[[ -r "$ENV_FILE" ]] || { echo "Cannot read $ENV_FILE" >&2; exit 1; }
# shellcheck source=/dev/null
source "$ENV_FILE"

# ---- defaults (override any of these in restic.env) -------------------------
: "${RESTIC_REPOSITORY:=rclone:dropbox:restic/$(hostname -s)}"
: "${RESTIC_PASSWORD_FILE:=/etc/restic/password}"
: "${RCLONE_CONFIG:=/etc/restic/rclone.conf}"
: "${RESTIC_BIN:=restic}"
: "${DOCKER_VOLUMES_DIR:=/var/lib/docker/volumes}"
: "${EXTRA_PATHS:=}"                 # space-separated extra paths, e.g. "/opt/stacks /srv"
: "${AUTO_BIND_MOUNTS:=true}"        # include every container's bind-mount sources
: "${AUTO_COMPOSE_DIRS:=true}"       # include every compose project's directory
: "${DUMP_DATABASES:=true}"          # pg_dumpall / mysqldump / mongodump before backup
: "${DUMP_DIR:=/var/backups/docker-db-dumps}"
: "${STOP_CONTAINERS:=false}"        # stop running containers during the file backup
: "${STOP_EXCLUDE:=}"                # space-separated container names never stopped
: "${EXCLUDE_FILE:=/etc/restic/excludes.txt}"
: "${KEEP_DAILY:=7}" "${KEEP_WEEKLY:=4}" "${KEEP_MONTHLY:=6}" "${KEEP_YEARLY:=1}"
: "${CHECK_WEEKDAY:=7}"              # 1=Mon … 7=Sun; run 'restic check' that day
: "${CHECK_SUBSET:=5%}"              # how much pack data to verify on check day
: "${HEALTHCHECK_URL:=}"             # optional healthchecks.io-style ping URL

export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE RCLONE_CONFIG
[[ -n "${RESTIC_PACK_SIZE:-}" ]] && export RESTIC_PACK_SIZE
[[ -n "${RESTIC_COMPRESSION:-}" ]] && export RESTIC_COMPRESSION

log()  { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
warn() { log "WARNING: $*" >&2; WARNINGS=$((WARNINGS + 1)); }
WARNINGS=0

ping_hc() {  # ping_hc [suffix]   e.g. /start, /fail, ""
  [[ -z "$HEALTHCHECK_URL" ]] && return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${1:-}" || true
}

# ---- single-instance lock ----------------------------------------------------
exec 9>/run/docker-backup.lock
flock -n 9 || { echo "Another backup is already running." >&2; exit 1; }

# ---- path discovery ----------------------------------------------------------
is_skipped_path() {
  case "$1" in
    ""|"<no value>"|/|/proc*|/sys*|/dev*|/run*|/var/run*|/tmp|/etc/localtime|/etc/timezone|/etc/hosts|/etc/resolv.conf) return 0 ;;
    "$DOCKER_VOLUMES_DIR"*) return 0 ;;  # already covered
  esac
  return 1
}

collect_paths() {
  local -a paths=()
  [[ -d "$DOCKER_VOLUMES_DIR" ]] && paths+=("$DOCKER_VOLUMES_DIR")
  [[ "$DUMP_DATABASES" == true ]] && paths+=("$DUMP_DIR")

  local p
  for p in $EXTRA_PATHS; do
    [[ -e "$p" ]] && paths+=("$p") || warn "EXTRA_PATHS entry not found: $p"
  done

  local ids
  ids=$(docker ps -aq)
  if [[ -n "$ids" ]]; then
    if [[ "$AUTO_BIND_MOUNTS" == true ]]; then
      while IFS= read -r p; do
        is_skipped_path "$p" || { [[ -e "$p" ]] && paths+=("$p"); }
      done < <(docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{println .Source}}{{end}}{{end}}' $ids)
    fi
    if [[ "$AUTO_COMPOSE_DIRS" == true ]]; then
      while IFS= read -r p; do
        is_skipped_path "$p" || { [[ -d "$p" ]] && paths+=("$p"); }
      done < <(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' $ids)
    fi
  fi

  # de-duplicate, and drop paths nested inside another selected path
  printf '%s\n' "${paths[@]}" | sed 's#/*$##' | sort -u | awk '
    { keep = 1
      for (i = 1; i <= n; i++) if (index($0, sel[i] "/") == 1) { keep = 0; break }
      if (keep) sel[++n] = $0 }
    END { for (i = 1; i <= n; i++) print sel[i] }'
}

# ---- database dumps ----------------------------------------------------------
dump_one() {  # dump_one <id> <name> <image>
  local id=$1 name=$2 image=$3 out
  case "$image" in
    *postgres*|*postgis*|*timescale*|*pgvector*)
      out="$DUMP_DIR/$name.postgres.sql.gz"
      docker exec "$id" sh -c 'exec pg_dumpall -U "${POSTGRES_USER:-postgres}"' | gzip > "$out" ;;
    *mariadb*|*mysql*)
      out="$DUMP_DIR/$name.mysql.sql.gz"
      docker exec "$id" sh -c '
        pw="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"
        d=mysqldump; command -v mariadb-dump >/dev/null 2>&1 && d=mariadb-dump
        exec "$d" --all-databases --single-transaction --routines --events --triggers -uroot -p"$pw"' \
        | gzip > "$out" ;;
    *mongo*)
      out="$DUMP_DIR/$name.mongo.archive.gz"
      docker exec "$id" sh -c '
        if [ -n "${MONGO_INITDB_ROOT_USERNAME:-}" ]; then
          exec mongodump --archive --gzip --authenticationDatabase admin \
            -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD"
        else exec mongodump --archive --gzip; fi' > "$out" ;;
    *) return 0 ;;
  esac
  log "  dumped $name -> $(basename "$out") ($(du -h "$out" | cut -f1))"
}

dump_databases() {
  log "Dumping databases to $DUMP_DIR"
  rm -rf "$DUMP_DIR"; install -d -m 700 "$DUMP_DIR"
  local id name image
  for id in $(docker ps -q); do
    name=$(docker inspect --format '{{.Name}}' "$id"); name=${name#/}
    image=$(docker inspect --format '{{.Config.Image}}' "$id")
    if ! dump_one "$id" "$name" "$image"; then
      warn "dump failed for container '$name' ($image)"
      rm -f "$DUMP_DIR/$name".*
    fi
  done
}

# ---- optional container stop/start -------------------------------------------
STOPPED=()
stop_containers() {
  local id name
  for id in $(docker ps -q); do
    name=$(docker inspect --format '{{.Name}}' "$id"); name=${name#/}
    [[ " $STOP_EXCLUDE " == *" $name "* ]] && continue
    STOPPED+=("$id")
  done
  if ((${#STOPPED[@]})); then
    log "Stopping ${#STOPPED[@]} container(s)"
    docker stop -t 60 "${STOPPED[@]}" >/dev/null
  fi
}
start_containers() {
  ((${#STOPPED[@]})) || return 0
  log "Starting ${#STOPPED[@]} container(s)"
  docker start "${STOPPED[@]}" >/dev/null || warn "some containers failed to restart — check 'docker ps -a'"
  STOPPED=()
}

on_exit() {
  local rc=$?
  start_containers
  if ((rc != 0)); then log "Backup FAILED (exit $rc)"; ping_hc /fail; fi
}
trap on_exit EXIT

# ---- main --------------------------------------------------------------------
case "${1:-}" in
  --list-paths) collect_paths; exit 0 ;;
  --dumps-only) dump_databases; exit 0 ;;
  "") ;;
  *) echo "Unknown option: $1" >&2; exit 2 ;;
esac

ping_hc /start
log "Repository: $RESTIC_REPOSITORY"

[[ "$DUMP_DATABASES" == true ]] && dump_databases

mapfile -t PATHS < <(collect_paths)
((${#PATHS[@]})) || { log "Nothing to back up."; exit 1; }
log "Backing up:"; printf '    %s\n' "${PATHS[@]}"

[[ "$STOP_CONTAINERS" == true ]] && stop_containers

EXCLUDE_ARGS=()
[[ -r "$EXCLUDE_FILE" ]] && EXCLUDE_ARGS=(--exclude-file "$EXCLUDE_FILE")

set +e
"$RESTIC_BIN" backup --host "$(hostname -s)" --tag docker \
  --exclude-caches "${EXCLUDE_ARGS[@]}" "${PATHS[@]}"
rc=$?
set -e
start_containers

# restic exit 3 = snapshot created but some files were unreadable
if ((rc == 3)); then warn "some files could not be read (snapshot still saved)"
elif ((rc != 0)); then exit "$rc"; fi

log "Applying retention policy"
"$RESTIC_BIN" forget --host "$(hostname -s)" --tag docker --prune \
  --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" \
  --keep-monthly "$KEEP_MONTHLY" --keep-yearly "$KEEP_YEARLY"

if [[ "$(date +%u)" == "$CHECK_WEEKDAY" ]]; then
  log "Weekly integrity check (read-data-subset=$CHECK_SUBSET)"
  "$RESTIC_BIN" check --read-data-subset="$CHECK_SUBSET"
fi

if ((WARNINGS)); then
  log "Backup finished with $WARNINGS warning(s)"
  ping_hc /fail
else
  log "Backup finished OK"
  ping_hc
fi
