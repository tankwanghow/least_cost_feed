#!/bin/bash
# Upgrade the prod Linode from Debian 12 (bookworm) to Debian 13 (trixie),
# then turn on post-quantum TLS key exchange (X25519MLKEM768) if nginx does
# not already negotiate it. Trixie ships OpenSSL 3.5; bookworm's 3.0 has no
# ML-KEM.
#
# ONE SERVER, EVERY APP. full_circle (kpsittat.com) and least_cost_feed
# (leastcostfeed.com) share this Linode, so a single run upgrades both. The
# script finds every app laid out by the deploy scripts, i.e. each
# /home/<app>/docker-compose-<app>.yml with an
# /etc/nginx/sites-available/<app>-nginx.conf, and stops, checks and restarts
# them together. Set APPS="a b" to override. The file is identical in both
# repos' deploy_to_linode/; run it once, from either.
#
# Three phases, because the upgrade needs a reboot in the middle. Run as
# root, inside tmux, so a dropped SSH session cannot kill apt halfway:
#
#   scp deploy_to_linode/upgrade_debian13_at_server.sh root@<ip>:
#   ssh root@<ip>
#   apt install -y tmux && tmux new -s upgrade
#   ./upgrade_debian13_at_server.sh preflight   # read-only checks + fresh backups
#   (take a Linode snapshot in Cloud Manager -> Backups -> Manual Snapshot)
#   ./upgrade_debian13_at_server.sh upgrade     # apps DOWN from here; ends in reboot
#   ./upgrade_debian13_at_server.sh post        # after reboot: DB, apps, PQ TLS
#
# Expect 20-40 minutes of downtime. Do it outside office hours and not near
# the 13:00 backup cron.
#
# What it protects:
#   - Every config file you changed is KEPT (dpkg --force-confold). The
#     hand-edited nginx site confs are never touched: the PQ setting goes into
#     its own file, /etc/nginx/conf.d/pq-tls.conf, and only if needed.
#   - preflight runs every app's nightly off-site backup from root's crontab
#     (/usr/local/bin/<app>_backup_db.sh) AND pg_dumps every database to
#     /root/trixie-upgrade/db/<db>.dump.
#   - /etc is archived to /root/trixie-upgrade/etc-bookworm.tar.gz.
#   - The PGDG repo is moved off the removed apt-key keyring to a signed-by
#     key (fingerprint checked), because trixie's apt 3 has no apt-key.
#   - PostgreSQL stays at 17 (no cluster upgrade). glibc moves 2.36 -> 2.41,
#     so `post` checks every database's recorded collation version and, if it
#     changed, REINDEXes and refreshes it while the apps are still down.
#
# Rollback: restore the Linode snapshot. There is no in-place downgrade.
#
# Everything is logged to /root/trixie-upgrade/upgrade.log.

set -Eeuo pipefail

WORK=/root/trixie-upgrade
LOG="$WORK/upgrade.log"
PQ_CONF=/etc/nginx/conf.d/pq-tls.conf
PGDG_KEY=/etc/apt/keyrings/apt.postgresql.org.asc
PGDG_FPR=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8
MIN_FREE_GB=4

export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none NEEDRESTART_MODE=a
APT=(apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

mkdir -p "$WORK"
exec > >(tee -a "$LOG") 2>&1

say() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*"; }
die() {
  printf '\033[1;31mERROR: %s\033[0m\n' "$*"
  exit 1
}
confirm() {
  local answer
  read -r -p "$1 Type '$2' to continue: " answer
  [[ $answer == "$2" ]] || die "aborted"
}
codename() { (. /etc/os-release && echo "$VERSION_CODENAME"); }
sources() { find /etc/apt/sources.list /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' -o -name sources.list \) 2>/dev/null; }

# --- apps --------------------------------------------------------------------

detect_apps() {
  local f app
  for f in /home/*/docker-compose-*.yml; do
    [[ -f $f ]] || continue
    app=$(basename "$f" .yml)
    app=${app#docker-compose-}
    [[ $f == "/home/$app/docker-compose-$app.yml" && -f $(site "$app") ]] && echo "$app"
  done
  return 0
}
compose() { echo "/home/$1/docker-compose-$1.yml"; }
site() { echo "/etc/nginx/sites-available/$1-nginx.conf"; }
domain() { awk '/^[ \t]*server_name/ {gsub(";", ""); print $2; exit}' "$(site "$1")"; }
app_port() { grep -oP 'proxy_pass http://(localhost|127\.0\.0\.1):\K[0-9]+' "$(site "$1")" | head -1; }

read -r -a APP_LIST <<<"${APPS:-$(detect_apps | xargs)}"

# --- checks ------------------------------------------------------------------

# Succeeds only if a handshake offering X25519MLKEM768 and nothing else
# completes, so the server must have chosen it.
pq_ok() {
  local out
  out=$(timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$1" \
    -groups X25519MLKEM768 </dev/null 2>&1) || true
  grep -qE 'Cipher is TLS_' <<<"$out"
}

app_databases() {
  sudo -u postgres psql -XAtc \
    "SELECT datname FROM pg_database
     WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres' ORDER BY 1"
}

# Runs every app's nightly backup exactly as root's crontab does
# (/usr/local/bin/<app>_backup_db.sh, env vars and all), so the off-site
# copies are fresh too.
run_offsite_backup() {
  local line cmd app found=0
  while read -r line; do
    found=1
    # Drop the 5 schedule fields; keep the env vars (RCLONE_REMOTE, ALERT_TO, ...).
    cmd=$(awk '{for (i = 6; i <= NF; i++) printf "%s ", $i}' <<<"$line")
    app=$(grep -oP '/usr/local/bin/\K\w+(?=_backup_db\.sh)' <<<"$cmd" | head -1)
    echo "nightly backup ($app): $cmd"
    bash -c "$cmd" || die "$app backup failed; read /home/$app/db_backup/backup.log"
    tail -n 6 "/home/$app/db_backup/backup.log"
  done < <(crontab -l 2>/dev/null | grep -v '^\s*#' | grep -E '/usr/local/bin/\w+_backup_db\.sh' || true)
  ((found)) || warn "no *_backup_db.sh line in root's crontab; relying on the local dumps"
  local app_name
  for app_name in "${APP_LIST[@]}"; do
    crontab -l 2>/dev/null | grep -v '^\s*#' | grep -q "/usr/local/bin/${app_name}_backup_db.sh" ||
      warn "$app_name has no nightly backup in root's crontab"
  done
}

# Pre-upgrade copies: written once, in preflight, never by post.
dump_databases() {
  local db
  mkdir -p "$WORK/db"
  for db in $(app_databases); do
    echo "pg_dump $db -> $WORK/db/$db.dump"
    sudo -u postgres pg_dump -Fc -d "$db" >"$WORK/db/$db.dump" || die "pg_dump $db failed"
  done
  ls -lh "$WORK/db"
  echo "These local dumps are also inside the snapshot. Copy them off the server if you want a second copy:"
  echo "  scp -r root@<ip>:$WORK/db ."
}

# --- phases ------------------------------------------------------------------

preflight() {
  say "Preflight (read-only, apart from fresh backups)"
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ $(codename) == bookworm ]] || die "expected Debian 12 bookworm, found '$(codename)'"
  [[ -n ${TMUX:-} || -n ${STY:-} ]] || warn "not inside tmux/screen; the upgrade phase must be"

  local free
  free=$(df --output=avail -BG / | tail -1 | tr -dc 0-9)
  echo "free space on /: ${free}G"
  ((free >= MIN_FREE_GB)) || die "need at least ${MIN_FREE_GB}G free on /"

  [[ -z $(dpkg --audit) ]] || die "dpkg --audit reports broken packages; fix them first"
  local held
  held=$(apt-mark showhold)
  [[ -z $held ]] || warn "held packages (will NOT be upgraded): $held"

  say "APT sources"
  local lines unknown
  lines=$(sources | xargs grep -hE '^\s*(deb|URIs:)' || true)
  echo "$lines"
  unknown=$(grep -vE 'debian\.org|mirrors\.linode\.com|apt\.postgresql\.org|download\.docker\.com' <<<"$lines" || true)
  [[ -z $unknown ]] || warn "repos this script does not know (they will be switched to trixie too):
$unknown"

  say "Apps"
  ((${#APP_LIST[@]} > 0)) || die "no apps found under /home/*/docker-compose-*.yml"
  local app
  for app in "${APP_LIST[@]}"; do
    [[ -f $(compose "$app") ]] || die "missing $(compose "$app")"
    [[ -f $(site "$app") ]] || die "missing $(site "$app")"
    printf '%-16s https://%s -> :%s\n' "$app" "$(domain "$app")" "$(app_port "$app")"
  done
  local orphans
  orphans=$(docker ps --format '{{.Names}}' | grep -vxF -f <(for app in "${APP_LIST[@]}"; do
    docker compose -f "$(compose "$app")" ps --format '{{.Name}}'
  done) || true)
  [[ -z $orphans ]] || warn "running containers this script will NOT stop (they restart with Docker): $orphans"

  say "Services"
  pg_lsclusters
  docker ps --format '{{.Names}}\t{{.Status}}'
  nginx -t
  openssl version
  if grep -rqs ssl_ecdh_curve /etc/nginx /etc/letsencrypt/options-ssl-nginx.conf; then
    warn "an ssl_ecdh_curve is already set, and it may block PQ after the upgrade:"
    grep -rns ssl_ecdh_curve /etc/nginx /etc/letsencrypt/options-ssl-nginx.conf || true
  fi

  say "Fresh backups"
  run_offsite_backup
  dump_databases

  echo "${APP_LIST[*]}" >"$WORK/preflight.ok"
  say "Preflight OK for: ${APP_LIST[*]}. Next: take a Linode snapshot, then run: $0 upgrade"
}

fix_pgdg_key() {
  local f=/etc/apt/sources.list.d/pgdg.list
  [[ -f $f ]] || return 0
  grep -q signed-by "$f" && return 0
  say "Moving PGDG repo to a signed-by key (apt-key is gone in trixie)"
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL -o "$PGDG_KEY" https://www.postgresql.org/media/keys/ACCC4CF8.asc
  local fpr
  fpr=$(gpg --show-keys --with-colons "$PGDG_KEY" | awk -F: '/^fpr/ {print $10; exit}')
  [[ $fpr == "$PGDG_FPR" ]] || die "PGDG key fingerprint $fpr != $PGDG_FPR"
  cp "$f" "$WORK/pgdg.list.bookworm"
  echo "deb [signed-by=$PGDG_KEY] https://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" >"$f"
}

on_upgrade_error() {
  echo
  warn "the upgrade stopped partway. The apps are DOWN. Usually it is enough to run:"
  echo "  dpkg --configure -a && apt-get -f install && apt-get full-upgrade"
  echo "then reboot and run: $0 post"
  echo "If the system is badly broken, restore the Linode snapshot."
}

upgrade() {
  say "Upgrade bookworm -> trixie"
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ $(codename) == bookworm ]] || die "expected bookworm, found '$(codename)'"
  [[ -f $WORK/preflight.ok ]] || die "run '$0 preflight' first"
  [[ $(cat "$WORK/preflight.ok") == "${APP_LIST[*]}" ]] ||
    die "apps changed since preflight ($(cat "$WORK/preflight.ok") -> ${APP_LIST[*]}); run preflight again"
  [[ -n ${TMUX:-} || -n ${STY:-} ]] || confirm "Not inside tmux/screen: a dropped SSH session can break apt." "no-tmux"
  confirm "Linode snapshot taken AFTER today's preflight backups?" "snapshot"

  trap on_upgrade_error ERR

  say "1/6 Bring bookworm fully up to date"
  apt-get update
  "${APT[@]}" full-upgrade

  say "2/6 Stop the apps (they stay down until '$0 post')"
  local app
  for app in "${APP_LIST[@]}"; do
    echo "stopping $app"
    docker compose -f "$(compose "$app")" down
  done

  say "3/6 Archive /etc"
  tar -czf "$WORK/etc-bookworm.tar.gz" -C / etc
  ls -lh "$WORK/etc-bookworm.tar.gz"

  fix_pgdg_key

  say "4/6 Switch APT sources to trixie"
  local f
  while read -r f; do
    cp "$f" "$WORK/$(basename "$f").bookworm"
    sed -i 's/\bbookworm\b/trixie/g' "$f"
  done < <(sources)
  sources | xargs grep -hE '^\s*(deb|URIs:|Suites:)' || true
  if sources | xargs grep -qs bookworm; then die "a source still says bookworm"; fi

  say "5/6 Minimal upgrade, then full upgrade"
  apt-get update
  "${APT[@]}" upgrade --without-new-pkgs
  "${APT[@]}" full-upgrade

  [[ $(codename) == trixie ]] || die "base-files did not move to trixie"
  trap - ERR
  touch "$WORK/upgrade.ok"

  say "6/6 Done. Reboot, then run: $0 post"
  local answer
  read -r -p "Reboot now? [y/N] " answer
  if [[ $answer == [yY] ]]; then systemctl reboot; fi
}

fix_collation() {
  say "PostgreSQL collation versions (glibc changed)"
  local mismatched db
  mismatched=$(sudo -u postgres psql -XAtc \
    "SELECT datname FROM pg_database
     WHERE datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)")
  if [[ -z $mismatched ]]; then
    echo "all databases match the new glibc; nothing to do"
    return
  fi
  echo "out of date: $(echo "$mismatched" | xargs)"
  echo "Text indexes are rebuilt so they match the new sort order. The apps are still down."
  confirm "REINDEX these databases now?" "reindex"
  for db in $mismatched; do
    if [[ $(sudo -u postgres psql -XAtc "SELECT datallowconn FROM pg_database WHERE datname = '$db'") == t ]]; then
      echo "reindexing $db ..."
      sudo -u postgres reindexdb --echo -d "$db" | tail -1
    fi
    sudo -u postgres psql -Xqc "ALTER DATABASE \"$db\" REFRESH COLLATION VERSION" ||
      warn "could not refresh the collation version of $db"
  done
}

start_app() {
  local app=$1 port code i
  say "Start $app"
  docker compose -f "$(compose "$app")" up -d
  port=$(app_port "$app")
  for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/" || true)
    [[ $code =~ ^[23][0-9][0-9]$ ]] && break
    sleep 2
  done
  echo "$app on :$port answers $code"
  [[ $code =~ ^[23][0-9][0-9]$ ]] ||
    die "$app did not come up; see: docker compose -f $(compose "$app") logs --tail 50"
}

all_pq_ok() {
  local app
  for app in "${APP_LIST[@]}"; do
    pq_ok "$(domain "$app")" || return 1
  done
}

enable_pq() {
  say "Post-quantum TLS"
  nginx -t
  if all_pq_ok; then
    echo "nginx already negotiates X25519MLKEM768 for every site with OpenSSL's defaults; nothing to add"
    return
  fi
  echo "not negotiated yet; adding $PQ_CONF (http level, the site confs are untouched)"
  cat >"$PQ_CONF" <<'EOF'
# Hybrid post-quantum key exchange first; classical groups kept for old clients.
# Added by upgrade_debian13_at_server.sh. Needs OpenSSL >= 3.5 (Debian 13).
ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;
EOF
  if ! nginx -t; then
    rm -f "$PQ_CONF"
    die "nginx rejected $PQ_CONF; removed it, nginx config is unchanged"
  fi
  systemctl reload nginx
  sleep 1
}

post() {
  say "Post-upgrade checks"
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ $(codename) == trixie ]] || die "expected trixie, found '$(codename)'"
  local v
  v=$(openssl version | awk '{print $2}')
  echo "OpenSSL $v, kernel $(uname -r)"
  dpkg --compare-versions "$v" ge 3.5 || die "OpenSSL $v is older than 3.5"

  local pending
  pending=$(apt-get -s full-upgrade | grep -c '^Inst' || true)
  ((pending == 0)) || warn "$pending packages still pending; run: apt-get full-upgrade"

  local s
  for s in postgresql docker nginx; do
    systemctl is-active --quiet "$s" || die "$s is not running: systemctl status $s"
  done
  pg_lsclusters

  fix_collation

  local app
  for app in "${APP_LIST[@]}"; do start_app "$app"; done

  enable_pq

  say "HTTPS through nginx, per site"
  local d bad=0
  for app in "${APP_LIST[@]}"; do
    d=$(domain "$app")
    curl -s -o /dev/null -w "https://$d/ -> %{http_code}  " --resolve "$d:443:127.0.0.1" "https://$d/" || true
    if pq_ok "$d"; then
      echo "X25519MLKEM768 ok"
    else
      echo "NO post-quantum key exchange"
      bad=1
    fi
  done
  ((bad == 0)) || warn "a site does not negotiate X25519MLKEM768; check ssl_ecdh_curve in its server block"

  local answer
  read -r -p "Run the nightly backups once now to prove pg_dump/rclone/mail still work? [y/N] " answer
  if [[ $answer == [yY] ]]; then run_offsite_backup; fi

  touch "$WORK/post.ok"
  say "All done"
  echo "- Browser: DevTools -> Security on each site should show key exchange X25519MLKEM768."
  echo "- Use the apps for a day, then remove leftovers: apt-get autoremove --purge"
  echo "- Bookworm copies of the APT sources and /etc, and the pre-upgrade DB dumps, are in $WORK"
}

case "${1:-}" in
  preflight) preflight ;;
  upgrade) upgrade ;;
  post) post ;;
  apps) printf '%s\n' "${APP_LIST[@]}" ;;
  *)
    echo "usage: $0 preflight|upgrade|post|apps   (read the header first)"
    exit 1
    ;;
esac
