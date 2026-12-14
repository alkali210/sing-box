#!/bin/bash
# Linux regression coverage for quota accounting; no real services are modified.
set -euo pipefail
export TZ=UTC LC_ALL=C
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export VNSTAT_FIXTURE="$work/vnstat.json" TEST_NOW=1792155600
export TEST_ROTATE=1
cat >"$work/bin/vnstat" <<'EOF'
#!/bin/bash
case " $* " in
*' --version '*) echo 'vnStat 2.13';;
*' --showconfig '*) printf 'MonthRotate %s\nSaveInterval 5\nUpdateInterval 20\nOfflineSaveInterval 30\nUseUTC 0\n' "$TEST_ROTATE";;
*' --json '*) cat "$VNSTAT_FIXTURE";;
*) exit 0;;
esac
EOF
cat >"$work/bin/date" <<'EOF'
#!/bin/bash
for arg in "$@"; do
    case "$arg" in -d|--date|--date=*|-r|--reference|--reference=*) exec /bin/date "$@";; esac
done
exec /bin/date --date="@$TEST_NOW" "$@"
EOF
printf '#!/bin/bash\nexit 0\n' >"$work/bin/ip"
printf '#!/bin/bash\nexit 0\n' >"$work/bin/systemctl"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
is_traffic_file="$work/traffic.json"
is_sh_dir="$repo"
is_systemd="$work/bin/systemctl"
is_openrc=
source "$repo/src/traffic.sh"
traffic_install_jobs() { return 0; }
traffic_remove_jobs() { return 0; }

fixture() {
    local tx=$1 month=${2:-10} year=${3:-2026} updated=${4:-$TEST_NOW}
    local stamp
    stamp=$(/bin/date -d "$year-$month-01" +%s)
    jq -n --argjson tx "$tx" --argjson month "$month" --argjson year "$year" \
        --argjson now "$updated" --argjson stamp "$stamp" \
        '{vnstatversion:"2.13",jsonversion:"2",interfaces:[{name:"quota-test0",created:{timestamp:1790784001},updated:{timestamp:$now},traffic:{total:{rx:9000000000,tx:9000000000},month:[{id:2,date:{year:$year,month:$month},timestamp:$stamp,rx:9000000000,tx:$tx}]}}]}' >"$VNSTAT_FIXTURE"
}
setup() {
    rm -f "$is_traffic_file"
    export TEST_NOW=1792155600 TEST_ROTATE=1
    fixture 10
    traffic_main enable quota-test0 100B >/dev/null
}
allow() { traffic_guard >/dev/null 2>&1 || { echo "FAIL: $1 (unexpected refusal)"; exit 1; }; }
deny() { if traffic_guard >/dev/null 2>&1; then echo "FAIL: $1 (unexpected permission)"; exit 1; fi; }
pass() { printf 'PASS: %s\n' "$1"; }

[[ $(traffic_format_bytes -1234567) == '-1,234,567' ]]
[[ $(traffic_format_bytes 1000) == '1,000' ]]
[[ $(traffic_format_bytes 0) == '0' ]]

setup
allow 'below quota'
[[ $(jq -r '.subscription.header' "$is_traffic_file") == 'upload=0; download=10; total=100' ]]
fixture 100
deny 'exact quota boundary'
fixture 101
deny 'over quota'
[[ $(jq -r '.subscription.header' "$is_traffic_file") == 'upload=0; download=100; total=100' ]]
[[ $(jq -r '.subscription.remaining' "$is_traffic_file") == '0 B' ]]
[[ $(traffic_main status) == *'剩余 TX：0 B'* ]]
pass 'TX < quota allowed; TX == quota refused regardless of RX'

setup
traffic_main limit 900GB >/dev/null
traffic_main used 120GB >/dev/null
[[ $(jq -r '.subscription.remaining' "$is_traffic_file") == '780.00 GB' ]]
pass 'Clash label follows the calibrated balance'

setup
traffic_main limit 1GB >/dev/null
fixture 1000000000
deny 'decimal GB boundary'
traffic_main limit 1GiB >/dev/null
allow 'binary GiB remains above decimal GB'
pass 'decimal GB and binary GiB use distinct billing boundaries'

setup
jq '.interfaces[0].traffic.month += [{id:1,date:{year:2026,month:9},timestamp:1788220800,rx:0,tx:999999999}]' "$VNSTAT_FIXTURE" >"$work/next.json"
mv "$work/next.json" "$VNSTAT_FIXTURE"
allow 'unordered month rows'
pass 'selects current month rather than first/last history row'

setup
fixture 1 9
deny 'old month only'
fixture 1 11
deny 'future month only'
pass 'old-only or future-only month data cannot create a zero-usage bypass'

setup
fixture 10 10 2026 "$((TEST_NOW - 3600))"
deny 'stale persisted counters'
pass 'stale accounting fails closed'

setup
printf '{not-json' >"$VNSTAT_FIXTURE"
deny 'unreadable accounting'
pass 'invalid accounting fails closed'

setup
fixture 20
allow 'new monthly high-water mark'
fixture 19
deny 'monthly counter regression'
pass 'same-period counter regression cannot reset usage'

setup
jq '.interfaces[0].created.timestamp += 1' "$VNSTAT_FIXTURE" >"$work/next.json"
mv "$work/next.json" "$VNSTAT_FIXTURE"
deny 'recreated vnStat database'
pass 'database recreation cannot silently erase billed usage'

setup
printf '{not-json' >"$is_traffic_file"
deny 'damaged policy'
pass 'malformed policy cannot silently disable protection'

setup
traffic_main used 80B >/dev/null
allow 'calibrated current usage'
[[ $(jq -r '.subscription.header' "$is_traffic_file") == 'upload=0; download=80; total=100' ]]
fixture 30
deny 'provider correction plus subsequent traffic'
pass 'provider calibration retains subsequent TX increments'

setup
traffic_main used 80B >/dev/null
traffic_main limit 80B >/dev/null
# limit may immediately enforce, but may not erase the calibration.
deny 'limit edit retained calibrated usage'
pass 'changing limit does not reset used traffic'

setup
traffic_main used 80B >/dev/null
export TEST_NOW=1794834000
fixture 1 11
allow 'new cycle starts without prior correction'
[[ $(jq -r '.subscription.header' "$is_traffic_file") == 'upload=0; download=1; total=100' ]]
pass 'provider correction expires in the next billing period'

rm -f "$is_traffic_file"
export TEST_NOW=1792155600 TEST_ROTATE=20
fixture 10 9
traffic_main enable quota-test0 100B >/dev/null
allow 'rotated billing month before day 20'
pass 'vnStat MonthRotate is respected'

rm -f "$is_traffic_file"
export TEST_NOW=$(/bin/date -d '2027-01-16 12:00:00 UTC' +%s) TEST_ROTATE=20
fixture 10 12 2026
traffic_main enable quota-test0 100B >/dev/null
allow 'January before rotation belongs to prior December'
pass 'rotated billing period crosses the calendar year correctly'

setup
if traffic_main limit 0B >/dev/null 2>&1; then echo 'FAIL: zero quota accepted'; exit 1; fi
if traffic_main limit 999999999999999999999TB >/dev/null 2>&1; then echo 'FAIL: overflowing quota accepted'; exit 1; fi
allow 'rejected quota edits leave prior policy intact'
pass 'invalid quota input cannot replace valid policy'

setup
traffic_main disable >/dev/null
printf '{not-json' >"$VNSTAT_FIXTURE"
allow 'explicitly disabled policy'
pass 'explicit disable removes accounting startup restriction'
