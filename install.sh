#!/usr/bin/env bash
# install.sh — run once on each server, from the folder containing these files:
#   sudo ./install.sh
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }
cd "$(dirname "$0")"

ARCH=$(dpkg --print-architecture)   # amd64 / arm64 — matches release naming
apt-get update -qq
apt-get install -y -qq curl bzip2 unzip ca-certificates >/dev/null

# --- restic: the Ubuntu package is often too old (need >= 0.16), use upstream --
need_restic=true
if command -v restic >/dev/null; then
  v=$(restic version | awk '{print $2}')
  [[ "$(printf '%s\n0.16.0\n' "$v" | sort -V | head -1)" == "0.16.0" ]] && need_restic=false
fi
if $need_restic; then
  echo "Installing latest restic from GitHub…"
  url=$(curl -fsSL https://api.github.com/repos/restic/restic/releases/latest \
        | grep -o "https://[^\"]*restic_[0-9.]*_linux_${ARCH}\.bz2" | head -1)
  curl -fsSL "$url" | bunzip2 > /usr/local/bin/restic
  chmod 755 /usr/local/bin/restic
fi
restic version

# --- rclone: likewise use upstream -------------------------------------------
if ! command -v rclone >/dev/null; then
  echo "Installing rclone…"
  curl -fsSL https://rclone.org/install.sh | bash
fi
rclone version | head -1

# --- files ---------------------------------------------------------------------
install -d -m 700 /etc/restic /var/cache/restic
install -m 750 docker-backup.sh /usr/local/sbin/docker-backup.sh
[[ -e /etc/restic/restic.env ]]   || install -m 600 restic.env.example /etc/restic/restic.env
[[ -e /etc/restic/excludes.txt ]] || install -m 600 excludes.txt /etc/restic/excludes.txt
if [[ ! -e /etc/restic/password ]]; then
  (umask 077; head -c 32 /dev/urandom | base64 > /etc/restic/password)
  echo
  echo ">>> Generated /etc/restic/password. SAVE A COPY IN YOUR PASSWORD MANAGER NOW."
  echo ">>> Without it the backups cannot be restored."
fi
install -m 644 docker-backup.service docker-backup.timer /etc/systemd/system/
systemctl daemon-reload

cat <<'EOF'

Installed. Next steps:
  1. sudo rclone config --config /etc/restic/rclone.conf     (create remote "dropbox")
  2. sudo bash -c 'set -a; . /etc/restic/restic.env; restic init'
  3. sudo /usr/local/sbin/docker-backup.sh --list-paths       (review)
  4. sudo systemctl start docker-backup.service && journalctl -fu docker-backup
  5. sudo systemctl enable --now docker-backup.timer
EOF
