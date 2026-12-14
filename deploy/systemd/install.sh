#!/usr/bin/env bash
# Installs system_health.sh plus the systemd service and timer on a Linux host.
# Usage: sudo ./deploy/systemd/install.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
	echo "Run as root (sudo)." >&2
	exit 1
fi

install -m 0755 "${repo_root}/scripts/system_health.sh" /usr/local/bin/system_health.sh
install -m 0644 "${repo_root}/deploy/systemd/system-health.service" /etc/systemd/system/system-health.service
install -m 0644 "${repo_root}/deploy/systemd/system-health.timer" /etc/systemd/system/system-health.timer
if [[ ! -f /etc/default/system-health ]]; then
	install -m 0600 /dev/null /etc/default/system-health
	echo '# HEALTH_WEBHOOK_URL=https://hooks.slack.com/services/...' >/etc/default/system-health
fi

systemctl daemon-reload
systemctl enable --now system-health.timer
systemctl list-timers system-health.timer --no-pager
