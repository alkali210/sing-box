#!/bin/bash

# Only export client fields. Never serve the inbound file or its Reality private key.
subscription_profile() {
    jq -ce --arg ip "$1" '
        .outbounds[1].tag as $tag | .inbounds[0] |
        select(.type=="vless" and .tls.reality.enabled and .transport==null
            and (.users|length)==1 and .users[0].uuid and .tls.server_name
            and ($tag|startswith("public_key_"))) |
        "sing-box · 剩余 __TX_LEFT__" as $name |
        {proxies:[{name:$name,type:"vless",server:$ip,port:.listen_port,
            uuid:.users[0].uuid,flow:.users[0].flow,network:"tcp",udp:true,tls:true,
            servername:.tls.server_name,"client-fingerprint":"chrome",
            "reality-opts":{"public-key":($tag|ltrimstr("public_key_")),
                            "short-id":(.tls.reality.short_id[0] // "")}}],
         "proxy-groups":[{name:"PROXY",type:"select",proxies:[$name,"DIRECT"]}],
         rules:["MATCH,PROXY"]}
    ' "$2"
}

subscription_site() {
    local address=$1 directory=$2 token=$3
    cat <<EOF
https://$address:8443 {
    tls {
        issuer acme https://acme-v02.api.letsencrypt.org/directory {
            profile shortlived
            disable_tlsalpn_challenge
        }
    }
    handle /$token {
        root * $directory
        header Cache-Control "private, no-store"
        header Content-Type "text/plain; charset=utf-8"
        templates {
            between [[ ]]
        }
        respond \`[[\$s := (mustFromJson (readFile "traffic.json")).subscription]]
            [[- if ge (int64 (unixEpoch now)) (int64 \$s.valid_until)]][[fail "stale quota"]][[end]]
            [[- .RespHeader.Set "Subscription-Userinfo" \$s.header]]
            [[- readFile "clash-$token.json" | replace "__TX_LEFT__" \$s.remaining]]\`
    }
    handle {
        respond 404
    }
}
EOF
}

subscription_restart() {
    if [[ $is_systemd ]]; then
        traffic_without_lock systemctl restart caddy
    else
        traffic_without_lock rc-service caddy restart
    fi
}

subscription_disable() {
    local site=$is_caddy_dir/sites/sing-box-subscription.conf token
    [[ -f $site ]] || return 0
    token=$(sed -n 's|^    handle /\([a-f0-9]\{64\}\) {$|\1|p' "$site")
    [[ $token =~ ^[a-f0-9]{64}$ ]] || { traffic_error '订阅配置异常，请检查 Caddy 站点。'; return 1; }
    # Revoke the file first, even if the running Caddy cannot restart.
    rm -f -- "${is_traffic_file%/*}/clash-$token.json" "$site" "${site%.conf}.global" || return 1
    subscription_restart || { traffic_error '已撤销订阅，请检查 Caddy 服务。'; return 1; }
}

subscription_enable() {
    local address=$1 node=${2:-} directory=${is_traffic_file%/*}
    local site=$is_caddy_dir/sites/sing-box-subscription.conf token profile file
    local -a matches=()
    [[ ! -e $site ]] || { traffic_error '已有订阅，请先执行 sing-box subscription disable。'; return 1; }
    jq -en --arg ip "$address" '$ip|split(".")|length==4 and all(.[]; test("^(0|[1-9][0-9]{0,2})$") and tonumber<=255)' >/dev/null ||
        { traffic_error '请输入服务器公网 IPv4。'; return 1; }
    if [[ ! $node ]]; then
        for file in "$is_conf_dir"/*.json; do
            [[ -f $file ]] && subscription_profile "$address" "$file" >/dev/null 2>&1 && matches+=("${file##*/}")
        done
        ((${#matches[@]} == 1)) || { traffic_error '请指定一个 VLESS Reality TCP 节点文件名。'; return 1; }
        node=${matches[0]}
    fi
    [[ $node == *.json && $node != */* && -f $is_conf_dir/$node && ! -L $is_conf_dir/$node ]] ||
        { traffic_error '请使用 conf 目录内的节点文件名。'; return 1; }
    profile=$(subscription_profile "$address" "$is_conf_dir/$node") ||
        { traffic_error '仅支持脚本生成的单用户 VLESS Reality TCP 节点。'; return 1; }
    [[ -f $is_traffic_file ]] && traffic_locked traffic_status_locked >/dev/null &&
        jq -e '.enabled and .subscription.header' "$is_traffic_file" >/dev/null ||
        { traffic_error '请先启用流量保护并确认统计正常。'; return 1; }
    if [[ ! -e $is_caddyfile && ! -e $is_caddy_bin && ! -d $is_caddy_dir ]] && ! command -v caddy >/dev/null; then
        # Require normal certificate verification for the new Caddy download.
        ( _wget() { wget "$@"; }; get install-caddy ) || return 1
        load caddy.sh || return 1
        is_https_port=8443 caddy_config new
    fi
    [[ -x $is_caddy_bin && -d $is_caddy_dir/sites && $is_http_port == 80 ]] &&
        grep -Fxq "import $is_caddy_dir/sites/*.conf" "$is_caddyfile" ||
        { traffic_error '需要本脚本管理的 Caddy，HTTP 验证端口为 80。'; return 1; }
    umask 077
    # A client connecting to an IP sends no SNI. Behind NAT the local address
    # differs from the public certificate, so Caddy needs a fallback name.
    if grep -Eq '^[[:space:]]*default_sni[[:space:]]' "$is_caddyfile"; then
        traffic_error '已有 default_sni 配置，请先检查 Caddyfile。'
        return 1
    fi
    if ! grep -Fxq "  import $is_caddy_dir/sites/*.global" "$is_caddyfile"; then
        # Older script-generated Caddyfiles lack the global options import.
        grep -Fxq '  admin off' "$is_caddyfile" &&
            sed -i "/^  admin off$/a\\  import $is_caddy_dir/sites/*.global" "$is_caddyfile" || return 1
    fi
    token=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    [[ $token =~ ^[a-f0-9]{64}$ ]] || return 1
    file=$directory/clash-$token.json
    if ! printf '%s\n' "$profile" >"$file" ||
        ! printf 'default_sni %s\n' "$address" >"${site%.conf}.global" ||
        ! subscription_site "$address" "$directory" "$token" >"$site" ||
        ! "$is_caddy_bin" validate --config "$is_caddyfile" --adapter caddyfile >/dev/null; then
        rm -f -- "$file" "$site" "${site%.conf}.global"
        traffic_error '订阅配置失败，请检查 Caddy 版本及配置。'
        return 1
    fi
    if ! subscription_restart; then
        subscription_disable
        traffic_error '启动订阅失败，请检查端口占用和 Caddy 日志。'
        return 1
    fi
    printf '已发布 %s，首次签发证书可能需要几分钟。请保密订阅链接：\nhttps://%s:8443/%s\n' "$node" "$address" "$token"
}

subscription_main() (
    traffic_defaults
    case ${1:-} in
    enable) if (( $# == 2 || $# == 3 )); then traffic_lifecycle subscription_enable "${@:2}"; return $?; fi ;;
    disable) if (( $# == 1 )); then traffic_lifecycle subscription_disable; return $?; fi ;;
    esac
    printf '用法：sing-box subscription enable <公网IPv4> [节点文件名] | disable\n' >&2
    return 1
)
