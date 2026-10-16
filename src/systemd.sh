# detect init system
is_systemd=$(type -P systemctl)
is_openrc=$(type -P rc-service)

install_service() {
    if [[ $is_systemd ]]; then
        install_service_systemd $1
    elif [[ $is_openrc ]]; then
        install_service_openrc $1
    fi
}

install_service_systemd() {
    case $1 in
    $is_core)
        is_doc_site=https://sing-box.sagernet.org/
        cat >/lib/systemd/system/$is_core.service <<<"
[Unit]
Description=$is_core_name Service
Documentation=$is_doc_site
After=network.target nss-lookup.target

[Service]
#User=nobody
User=root
NoNewPrivileges=true
ExecStart=$is_core_bin run -c $is_config_json -C $is_conf_dir
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
#CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
#AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target"
        ;;
    caddy)
        cat >/lib/systemd/system/caddy.service <<<"
#https://github.com/caddyserver/dist/blob/master/init/caddy.service
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=root
Group=root
ExecStart=$is_caddy_bin run --environ --config $is_caddyfile --adapter caddyfile
ExecReload=$is_caddy_bin reload --config $is_caddyfile --adapter caddyfile
TimeoutStopSec=5s
LimitNPROC=10000
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
#AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target"
        ;;
    esac

    # enable, reload
    systemctl enable $1
    systemctl daemon-reload
}

install_service_openrc() {
    case $1 in
    $is_core)
        cat >/etc/init.d/$is_core <<EOF
#!/sbin/openrc-run

name="$is_core_name"
description="$is_core_name Service"

command="$is_core_bin"
command_args="run -c $is_config_json -C $is_conf_dir"
command_background=true
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/$is_core/access.log"
error_log="/var/log/$is_core/error.log"

supervisor=supervise-daemon

depend() {
    need net
    after firewall
}
EOF
        chmod +x /etc/init.d/$is_core
        # Restore protection on reinstall; fresh installs have no quota policy.
        local traffic_file=${is_traffic_file:-/var/lib/sing-box/traffic.json}
        if [[ -e $traffic_file || -L $traffic_file ]]; then
            traffic_openrc_guard install || return 1
        fi
        ;;
    caddy)
        cat >/etc/init.d/caddy <<EOF
#!/sbin/openrc-run

name="Caddy"
description="Caddy web server"

command="$is_caddy_bin"
command_args="run --environ --config $is_caddyfile --adapter caddyfile"
command_background=true
pidfile="/run/\${RC_SVCNAME}.pid"

supervisor=supervise-daemon

depend() {
    need net
    after firewall
}
EOF
        chmod +x /etc/init.d/caddy
        ;;
    esac

    # enable
    rc-update add $1 default
}

# Owned OpenRC hook; preserve the rest of the installed core service.
traffic_openrc_guard() {
    local service=/etc/init.d/${is_core:-sing-box}
    [[ -f $service ]] || {
        [[ $1 == remove ]] && return 0
        return 1
    }
    if [[ $1 == install ]]; then
        if grep -q '^# BEGIN sing-box traffic quota$' "$service"; then
            return 0
        fi
        if grep -Eq '^[[:space:]]*start_pre[[:space:]]*\(' "$service"; then
            echo "Cannot install quota guard: $service already defines start_pre." >&2
            return 1
        fi
        cat >>"$service" <<EOF

# BEGIN sing-box traffic quota
rc_need="\${rc_need:+\$rc_need }vnstat"
start_pre() {
    /bin/bash "$is_sh_dir/src/traffic.sh" guard
}
# END sing-box traffic quota
EOF
    elif [[ $1 == remove ]]; then
        if grep -q '^# BEGIN sing-box traffic quota$' "$service"; then
            sed -i '/^# BEGIN sing-box traffic quota$/,/^# END sing-box traffic quota$/d' "$service"
        fi
    else
        return 1
    fi
}

traffic_install_jobs() {
    local core=${is_core:-sing-box}
    if [[ $is_systemd ]]; then
        mkdir -p "/etc/systemd/system/$core.service.d" || return 1
        cat >"/etc/systemd/system/$core.service.d/traffic.conf" <<EOF
[Unit]
Wants=vnstat.service
After=vnstat.service

[Service]
ExecStartPre=/bin/bash "$is_sh_dir/src/traffic.sh" guard
EOF
        [[ $? == 0 ]] || return 1
        cat >/etc/systemd/system/sing-box-traffic.service <<EOF
[Unit]
Description=sing-box monthly outbound quota check
After=network.target vnstat.service

[Service]
Type=oneshot
User=root
ExecStart=/bin/bash "$is_sh_dir/src/traffic.sh" check
EOF
        [[ $? == 0 ]] || return 1
        cat >/etc/systemd/system/sing-box-traffic.timer <<EOF
[Unit]
Description=Check sing-box outbound quota every minute

[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
AccuracySec=1s
Unit=sing-box-traffic.service

[Install]
WantedBy=timers.target
EOF
        [[ $? == 0 ]] || return 1
        systemctl daemon-reload || return 1
        systemctl enable --now sing-box-traffic.timer || return 1
    elif [[ $is_openrc ]]; then
        traffic_openrc_guard install || return 1
        cat >/etc/init.d/sing-box-traffic <<EOF
#!/sbin/openrc-run

name="sing-box traffic quota"
description="Check sing-box monthly outbound quota every minute"
command="/bin/bash"
command_args="\"$is_sh_dir/src/traffic.sh\" watch"
supervisor=supervise-daemon
pidfile="/run/\${RC_SVCNAME}.pid"
respawn_delay=5
respawn_max=0
output_log="/var/log/sing-box-traffic.log"
error_log="/var/log/sing-box-traffic.log"

depend() {
    need net
    after vnstat
}
EOF
        [[ $? == 0 ]] || return 1
        chmod +x /etc/init.d/sing-box-traffic || return 1
        rc-update add sing-box-traffic default || return 1
        rc-service sing-box-traffic start || return 1
    else
        echo "Traffic quota requires systemd or OpenRC." >&2
        return 1
    fi
}

traffic_remove_jobs() {
    local core=${is_core:-sing-box} reload=
    if [[ $is_systemd ]]; then
        if [[ -f /etc/systemd/system/sing-box-traffic.timer ]]; then
            systemctl disable --now sing-box-traffic.timer || return 1
            reload=1
        fi
        if [[ -f /etc/systemd/system/sing-box-traffic.service ]]; then
            systemctl stop sing-box-traffic.service || return 1
            reload=1
        fi
        [[ -f /etc/systemd/system/$core.service.d/traffic.conf ]] && reload=1
        rm -f /etc/systemd/system/sing-box-traffic.timer /etc/systemd/system/sing-box-traffic.service \
            "/etc/systemd/system/$core.service.d/traffic.conf" || return 1
        if [[ $reload ]]; then
            systemctl daemon-reload || return 1
        fi
    elif [[ $is_openrc ]]; then
        if [[ -f /etc/init.d/sing-box-traffic ]]; then
            if rc-service sing-box-traffic status >/dev/null 2>&1; then
                rc-service sing-box-traffic stop || return 1
            fi
            if [[ -e /etc/runlevels/default/sing-box-traffic || -L /etc/runlevels/default/sing-box-traffic ]]; then
                rc-update del sing-box-traffic default || return 1
            fi
            rm -f /etc/init.d/sing-box-traffic || return 1
        fi
        traffic_openrc_guard remove || return 1
    fi
    return 0
}
