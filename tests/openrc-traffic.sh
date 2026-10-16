#!/bin/bash
# Exercise generated OpenRC services without touching the host's services.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/init.d"
# Redirect service files into the sandbox, retaining the real hook installer.
# Init-system detection may return nonzero on hosts without OpenRC.
source <(sed "s|/etc/init.d/|$work/init.d/|g" "$repo/src/systemd.sh") || true
rc-update() { return 0; }
is_core=sing-box
is_core_name=sing-box
is_core_bin=/usr/local/bin/sing-box
is_config_json=/etc/sing-box/config.json
is_conf_dir=/etc/sing-box/conf
is_sh_dir=$repo
is_traffic_file=$work/traffic.json
service=$work/init.d/sing-box

install_service_openrc sing-box
if grep -Eq 'vnstat|start_pre|traffic quota' "$service"; then
    echo 'FAIL: fresh OpenRC install requires traffic protection'
    exit 1
fi
echo 'PASS: fresh OpenRC install has no quota hook or vnStat dependency'

# Policy contents are validated by the guard, including damaged policy files.
printf '{"enabled":true}\n' >"$is_traffic_file"
install_service_openrc sing-box
grep -q '^rc_need=.*vnstat' "$service"
grep -q '^start_pre()' "$service"
grep -Fq '/src/traffic.sh" guard' "$service"
echo 'PASS: reinstall restores the quota hook for an existing policy'

traffic_openrc_guard remove
rm "$is_traffic_file"
install_service_openrc sing-box
if grep -Eq 'vnstat|start_pre|traffic quota' "$service"; then
    echo 'FAIL: disabled protection leaves a quota dependency'
    exit 1
fi
echo 'PASS: reinstall after disabling protection has no quota dependency'
