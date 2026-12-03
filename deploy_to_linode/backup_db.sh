#!/bin/bash
# Nightly production backup of least_cost_feed: dump, verify, rotate, copy
# off-site. Adapted from full_circle's deploy_to_linode/backup_db.sh (same
# Linode); this copy has no uploads step, because the app stores no files.
#
# Install (as root on the Linode):
#
#   install -m 750 backup_db.sh /usr/local/bin/leastcostfeed_backup_db.sh
#   # Both apps log in as the same `deployer` role, so reuse full_circle's
#   # ~/.pgpass password for this database. The password is not typed or shown:
#   grep -q ':leastcostfeed:' /root/.pgpass ||
#     sed -n 's/^\(localhost:5432:\)fullcircle:/\1leastcostfeed:/p' /root/.pgpass >>/root/.pgpass
#   # crontab -e  -> add ONE line, at 13:30 so it does not share 13:00 with
#   # full_circle's run:
#   30 13 * * * RCLONE_REMOTE=gcrypt:lcf_db ALERT_TO=<you@example.com> /usr/local/bin/leastcostfeed_backup_db.sh
#   # then run that command once by hand and read the log:
#   tail /home/leastcostfeed/db_backup/backup.log
#
# Off-site: the server's existing `gcrypt` rclone remote (set up for
# full_circle, encrypted, on Google Drive) gets its own folder, lcf_db.
# Never point this at gcrypt:db: each script prunes `backup_at_*` files older
# than OFFSITE_DAYS in its folder, so the two apps' dumps must not mix.
# No new rclone config and no new passwords are needed.
#
# Files are named backup_at_YYYYmmddHHMMSS.tar (pg_dump -Ft), like
# full_circle's.
#
# Retention: newest KEEP_DAILY dumps in BACKUP_DIR, plus the first dump of each
# month hard-linked into BACKUP_DIR/monthly (newest KEEP_MONTHLY kept).
# Rotation is by count, never by age: if dumps start failing, nothing is deleted.
#
# Failure email: ALERT_TO on the crontab line. Any failed run mails the last
# 30 log lines there through least_cost_feed's own SMTP account (MAIL_* read
# from MAIL_COMPOSE, the app's compose file). To test it once:
#   DB_NAME=no_such_db ALERT_TO=<you@example.com> /usr/local/bin/leastcostfeed_backup_db.sh
# A run that never starts (cron gone, server down) sends nothing: read
# backup.log now and then.
#
# Restore into the local dev database (any machine with the same rclone.conf):
#   rclone copy gcrypt:lcf_db/backup_at_<stamp>.tar.gz . && gunzip backup_at_<stamp>.tar.gz
#   dropdb -h localhost -U postgres --if-exists least_cost_feed_dev
#   createdb -h localhost -U postgres least_cost_feed_dev
#   pg_restore -h localhost -U postgres --no-owner --no-acl -d least_cost_feed_dev backup_at_<stamp>.tar
#   mix ecto.migrate   # if the code has migrations newer than the dump
set -euo pipefail

DB_NAME="${DB_NAME:-leastcostfeed}"
DB_USER="${DB_USER:-deployer}"
DB_HOST="${DB_HOST:-localhost}"
BACKUP_DIR="${BACKUP_DIR:-/home/leastcostfeed/db_backup}"
KEEP_DAILY="${KEEP_DAILY:-14}"
KEEP_MONTHLY="${KEEP_MONTHLY:-12}"
RCLONE_REMOTE="${RCLONE_REMOTE:-}"
ALERT_TO="${ALERT_TO:-}"
MAIL_COMPOSE="${MAIL_COMPOSE:-/home/leastcostfeed/docker-compose-leastcostfeed.yml}"
OFFSITE_DAYS="${OFFSITE_DAYS:-30}"
LOG_FILE="${LOG_FILE:-$BACKUP_DIR/backup.log}"

mkdir -p "$BACKUP_DIR/monthly"
exec >>"$LOG_FILE" 2>&1

log() { echo "$(date '+%F %T') $*"; }

# `      - MAIL_HOST=smtp.gmail.com` in the compose file -> smtp.gmail.com
mail_setting() { sed -n "s/^[[:space:]]*- $1=//p" "$MAIL_COMPOSE" | head -n 1; }

# Never fails the run: a broken alert is logged, the run's own result stands.
alert() {
  [ -n "$ALERT_TO" ] || return 0
  [ -r "$MAIL_COMPOSE" ] || { log "WARN: no alert sent: cannot read $MAIL_COMPOSE"; return 0; }
  local host port user pass from scheme=smtp
  host="$(mail_setting MAIL_HOST)"
  port="$(mail_setting MAIL_PORT)"
  user="$(mail_setting MAIL_USERNAME)"
  pass="$(mail_setting MAIL_PASSWORD)"
  from="$(mail_setting MAIL_FROM)"
  [ "$port" = 465 ] && scheme=smtps
  pass="${pass//\\/\\\\}"
  pass="${pass//\"/\\\"}"
  # The login goes to curl through -K, not argv, so `ps` never shows it.
  if {
    printf 'From: LeastCostFeed backup <%s>\nTo: %s\nSubject: [backup] %s FAILED on %s: %s\nDate: %s\n\n' \
      "$from" "$ALERT_TO" "$DB_NAME" "$(hostname)" "$1" "$(date -R)"
    tail -n 30 "$LOG_FILE"
  } | sed 's/$/\r/' | curl -sS --max-time 60 --ssl-reqd --url "$scheme://$host:$port" \
    --mail-from "$from" --mail-rcpt "$ALERT_TO" --upload-file - \
    -K <(printf 'user = "%s:%s"\n' "$user" "$pass"); then
    log "alert sent to $ALERT_TO"
  else
    log "WARN: alert email to $ALERT_TO failed"
  fi
}

alerted=0
fail() {
  log "FAILED: $*"
  alerted=1
  alert "$*"
  exit 1
}

# Also catches a step that fails without `|| fail` (set -e): no silent exits.
on_exit() {
  local rc=$?
  rm -f "${partial:-}" "${gz:-}"
  if [ "$rc" -ne 0 ] && [ "$alerted" -eq 0 ]; then
    log "FAILED: exited $rc"
    alert "exited $rc"
  fi
}
trap on_exit EXIT

# One run at a time (a slow dump must not overlap the next one).
exec 9>"$BACKUP_DIR/.lock"
flock -n 9 || fail "another backup is still running"

stamp="$(date +%Y%m%d%H%M%S)"
final="$BACKUP_DIR/backup_at_${stamp}.tar"
partial="$final.partial"
gz="$final.gz"

log "dump $DB_NAME -> $final"
pg_dump -w -U "$DB_USER" -h "$DB_HOST" -d "$DB_NAME" -Ft -f "$partial" \
  || fail "pg_dump exited $?"

# A readable table of contents proves the archive is complete, not truncated.
toc="$(pg_restore -l "$partial")" || fail "pg_restore -l cannot read the archive"
toc_entries="$(grep -vc '^;' <<<"$toc" || true)"
[ "$toc_entries" -gt 0 ] || fail "archive has an empty table of contents"

mv "$partial" "$final"
log "ok: $(du -h "$final" | cut -f1), $toc_entries TOC entries"

# First dump of the month also goes to monthly/ (hard link: no extra space).
month="${stamp:0:6}"
if ! compgen -G "$BACKUP_DIR/monthly/backup_at_${month}*.tar" >/dev/null; then
  ln "$final" "$BACKUP_DIR/monthly/"
  log "monthly: kept $(basename "$final")"
fi

# Keep the newest N by name (the timestamp sorts chronologically).
prune() {
  local dir=$1 keep=$2
  find "$dir" -maxdepth 1 -type f -name 'backup_at_*.tar' -printf '%f\n' \
    | sort -r | tail -n +"$((keep + 1))" \
    | while read -r f; do rm -f -- "$dir/$f"; log "pruned $dir/$f"; done
}
prune "$BACKUP_DIR" "$KEEP_DAILY"
prune "$BACKUP_DIR/monthly" "$KEEP_MONTHLY"

if [ -n "$RCLONE_REMOTE" ]; then
  # Compressed for the trip only: the local dump stays a plain .tar for
  # scripts/restore_backup.sh (gunzip an off-site copy first).
  gzip -c "$final" >"$gz" || fail "gzip for off-site copy"
  rclone copy "$gz" "$RCLONE_REMOTE" || fail "off-site copy to $RCLONE_REMOTE"
  rm -f "$gz"
  rclone delete "$RCLONE_REMOTE" --min-age "${OFFSITE_DAYS}d" --include 'backup_at_*.tar*' \
    || log "WARN: off-site prune failed (copy succeeded)"
  log "off-site: copied to $RCLONE_REMOTE"
fi

log "done"
