#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source src/subscription.sh
source src/traffic.sh
work=$(mktemp -d)
trap 'if [[ ${pid:-} ]]; then kill "$pid" || true; fi; rm -rf "$work"' EXIT
cat >"$work/node" <<'EOF'
{"inbounds":[{"type":"vless","listen_port":12345,"users":[{"uuid":"test-id","flow":"xtls-rprx-vision"}],"tls":{"server_name":"example.org","reality":{"enabled":true,"private_key":"SECRET","short_id":[""]}}}],"outbounds":[{},{"tag":"public_key_TEST"}]}
EOF
subscription_profile 192.0.2.1 "$work/node" >"$work/clash-test.json"
jq -e '.proxies[0]["reality-opts"]["public-key"]=="TEST" and .proxies[0].port==12345' "$work/clash-test.json"
if grep -q SECRET "$work/clash-test.json"; then exit 1; fi
cd "$work"
export XDG_DATA_HOME=$work XDG_CONFIG_HOME=$work
subscription_site 192.0.2.1 "$work" test >site
printf '{\n admin off\n}\nimport site\n' >Caddyfile
caddy validate --config Caddyfile >/dev/null
# Only exercise the handler on loopback. No ACME order is placed.
port=$(shuf -i 20000-45000 -n 1)
printf '{\n admin off\n}\nhttp://127.0.0.1:%s {\n bind 127.0.0.1\n' "$port" >Caddyfile
sed -n '/^    handle /,$p' site >>Caddyfile
echo '{"subscription":{"valid_until":4102444800,"remaining":"50 B","header":"upload=0; download=50; total=100"}}' >traffic.json
caddy run --config Caddyfile >log 2>&1 &
pid=$!
url=http://127.0.0.1:$port
curl --noproxy '*' --retry 3 --retry-connrefused -fsS -D headers "$url/test" >body || { cat log; exit 1; }
cat headers
grep -iq '^Subscription-Userinfo: upload=0; download=50; total=100' headers
jq -e '.proxies[0].name=="sing-box · 剩余 50 B" and .["proxy-groups"][0].proxies[0]==.proxies[0].name' body
[[ $(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' "$url/traffic.json") == 404 ]]
sed -i 's/4102444800/1/' traffic.json
[[ $(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' "$url/test") == 500 ]]
echo 'PASS: Caddy subscription, wrong path and expired usage'

is_traffic_file=$work/traffic.json
is_caddy_bin=$(command -v caddy)
is_caddy_dir=$work
is_caddyfile=$work/Caddyfile
is_conf_dir=$work/conf
is_http_port=80
is_systemd=mock is_openrc=
mkdir sites conf
cp node conf/test.json
printf '{\n  admin off\n}\nimport %s/sites/*.conf\n' "$work" >Caddyfile
echo '{"enabled":true,"subscription":{"header":"sample"}}' >traffic.json
traffic_status_locked() { return 0; }
subscription_restart() { return 0; }
link=$(subscription_main enable 192.0.2.1)
token=${link##*/}
[[ $token =~ ^[0-9a-f]{64}$ && -f clash-$token.json ]]
cmp clash-test.json "clash-$token.json"
grep -Fxq 'default_sni 192.0.2.1' sites/sing-box-subscription.global
caddy adapt --config Caddyfile | jq -e '..|objects|select(.default_sni=="192.0.2.1")' >/dev/null
if subscription_main enable 192.0.2.1 2>/dev/null; then exit 1; fi
subscription_main disable
[[ ! -e clash-$token.json && ! -e sites/sing-box-subscription.conf && ! -e sites/sing-box-subscription.global ]]
echo 'PASS: automatic selection, token generation and revocation'
