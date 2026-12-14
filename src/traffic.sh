#!/bin/bash
# vnStat 2 JSON counters are bytes. Never reset or remove its database here.

traffic_defaults() {
    : "${is_core:=sing-box}"
    : "${is_core_dir:=/etc/sing-box}"
    : "${is_sh_dir:=$is_core_dir/sh}"
    : "${is_traffic_file:=/var/lib/sing-box/traffic.json}"
    [[ ${is_systemd+x} ]] || is_systemd=$(type -P systemctl)
    [[ ${is_openrc+x} ]] || is_openrc=$(type -P rc-service)
}

traffic_error() {
    printf '流量保护错误：%s\n' "$*" >&2
    return 1
}

traffic_dependencies() {
    local command version
    for command in "$@"; do
        if ! command -v "$command" >/dev/null 2>&1; then
            traffic_error "缺少 $command。Debian/Ubuntu：apt-get install vnstat jq util-linux iproute2；Alpine：apk add vnstat jq util-linux iproute2；其他系统请用包管理器安装对应软件。"
            return 1
        fi
    done
    for command in "$@"; do
        [[ $command == vnstat ]] || continue
        version=$(LC_ALL=C vnstat --version 2>/dev/null) || {
            traffic_error '无法读取 vnStat 版本，请安装 vnStat 2 或更新版本。'
            return 1
        }
        if [[ ! $version =~ vnStat[[:space:]]+([0-9]+)\. ]] || ((10#${BASH_REMATCH[1]} < 2)); then
            traffic_error '需要 vnStat >= 2；vnStat 1 的计数单位和 JSON 不受支持，请升级软件包。'
            return 1
        fi
    done
}

# Limit all JSON arithmetic to the exact integer range shared by jq and Bash.
traffic_size() {
    local amount unit multiplier maximum=9007199254740991
    if [[ ! $1 =~ ^([0-9]+)(B|MB|MiB|GB|GiB|TB|TiB)$ ]]; then
        traffic_error '请输入整数及明确单位，例如 800GB、1TiB、500MiB 或 0B；GB=10^9 字节，GiB=2^30 字节。'
        return 1
    fi
    amount=${BASH_REMATCH[1]} unit=${BASH_REMATCH[2]}
    while [[ ${#amount} -gt 1 && $amount == 0* ]]; do amount=${amount#0}; done
    if ((${#amount} > 16)); then
        traffic_error '数值过大；支持的精确范围为 0..9007199254740991 字节。'
        return 1
    fi
    case $unit in
    B) multiplier=1 ;;
    MB) multiplier=1000000 ;;
    MiB) multiplier=1048576 ;;
    GB) multiplier=1000000000 ;;
    GiB) multiplier=1073741824 ;;
    TB) multiplier=1000000000000 ;;
    TiB) multiplier=1099511627776 ;;
    esac
    amount=$((10#$amount))
    if ((amount > maximum / multiplier)); then
        traffic_error '数值过大；支持的精确范围为 0..9007199254740991 字节。'
        return 1
    fi
    traffic_bytes=$((amount * multiplier))
}

traffic_interface_valid() {
    [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.:-]{0,14}$ ]] || {
        traffic_error '接口名无效；请使用 ip link 显示的单个真实接口名，不支持接口相加或别名匹配。'
        return 1
    }
}

# Each public operation takes a separate, stable lock; atomic rename never replaces it.
traffic_locked() (
    local action=$1 traffic_lock_fd directory
    shift
    traffic_defaults
    traffic_dependencies flock || return 1
    directory=${is_traffic_file%/*}
    [[ $directory != "$is_traffic_file" ]] || directory=.
    [[ ! -L $is_traffic_file && ! -L $is_traffic_file.lock ]] || {
        traffic_error '策略文件或锁文件不能是符号链接。'
        return 1
    }
    mkdir -p -- "$directory" || { traffic_error "无法创建策略目录：$directory"; return 1; }
    umask 077
    exec {traffic_lock_fd}>"$is_traffic_file.lock" || { traffic_error '无法打开策略锁文件。'; return 1; }
    flock -x -w 30 "$traffic_lock_fd" || { traffic_error '等待策略锁超时，拒绝不受保护的操作。'; return 1; }
    "$action" "$@"
)

# Service operations use a different lock: a checker never waits on this lock.
traffic_lifecycle() (
    local traffic_jobs_fd directory
    traffic_defaults
    traffic_dependencies flock || return 1
    directory=${is_traffic_file%/*}
    [[ $directory != "$is_traffic_file" ]] || directory=.
    mkdir -p -- "$directory" || return 1
    [[ ! -L $is_traffic_file.jobs.lock ]] || { traffic_error '任务锁不能是符号链接。'; return 1; }
    umask 077
    exec {traffic_jobs_fd}>"$is_traffic_file.jobs.lock" || return 1
    flock -x -w 30 "$traffic_jobs_fd" || { traffic_error '等待流量任务操作锁超时。'; return 1; }
    "$@"
)

# Do not leak our lock into an OpenRC-supervised daemon or its background children.
traffic_without_lock() (
    [[ ! ${traffic_lock_fd:-} ]] || exec {traffic_lock_fd}>&-
    [[ ! ${traffic_jobs_fd:-} ]] || exec {traffic_jobs_fd}>&-
    "$@"
)

traffic_read_state() {
    traffic_dependencies jq || return 1
    [[ -f $is_traffic_file && -r $is_traffic_file && ! -L $is_traffic_file ]] || {
        traffic_error "无法读取策略：$is_traffic_file"
        return 1
    }
    traffic_state=$(jq -sce '
        def uint: type == "number" and . >= 0 and . <= 9007199254740991 and floor == .;
        def sint: type == "number" and . >= -9007199254740991 and . <= 9007199254740991 and floor == .;
        select(length == 1) | .[0] |
        select(type == "object" and .version == 1 and (.enabled | type == "boolean")
            and (.interface | type == "string" and test("^[a-zA-Z0-9_][a-zA-Z0-9_.:-]{0,14}$"))
            and (.limit_bytes | uint and . > 0)
            and (.correction.period | uint) and (.correction.bytes | sint)
            and (.sample.period | uint) and (.sample.tx | uint)
            and (.sample.total_tx | uint) and (.sample.created | uint and . > 0)
            and (.sample.updated | uint and . > 0)
            and (.month_rotate | uint and . >= 1 and . <= 28)
            and (.use_utc == 0 or .use_utc == 1))
    ' "$is_traffic_file" 2>/dev/null) || {
        traffic_error "策略格式损坏或版本不支持：$is_traffic_file；请修复文件，或明确执行 sing-box traffic disable 后重新启用。"
        return 1
    }
    traffic_enabled=$(jq -r '.enabled' <<<"$traffic_state")
    traffic_iface=$(jq -r '.interface' <<<"$traffic_state")
    traffic_limit=$(jq -r '.limit_bytes' <<<"$traffic_state")
}

traffic_write_state() {
    local temporary
    temporary=$(mktemp "$is_traffic_file.tmp.XXXXXX") || { traffic_error '无法创建策略临时文件。'; return 1; }
    if ! printf '%s\n' "$traffic_state" >"$temporary" || ! chmod 600 "$temporary" || ! mv -f -- "$temporary" "$is_traffic_file"; then
        rm -f -- "$temporary"
        traffic_error '无法原子保存流量策略，拒绝继续。'
        return 1
    fi
}

traffic_vnstat_config() {
    local config key value rest
    traffic_rotate=1 traffic_save=5 traffic_offline=5 traffic_update=30 traffic_utc=0 traffic_monthly=12
    config=$(LC_ALL=C vnstat --showconfig 2>/dev/null) || {
        traffic_error '无法读取 vnStat 生效配置（vnstat --showconfig）。'
        return 1
    }
    # --showconfig comments out defaults with a semicolon. Parse both defaults
    # and active values, never source this external configuration as shell code.
    while read -r key value rest; do
        [[ $key == \#* || ! $key ]] && continue
        key=${key#;}
        value=${value#\"} value=${value%\"}
        case $key in
        MonthRotate|SaveInterval|OfflineSaveInterval|UpdateInterval|UseUTC|MonthlyMonths)
            [[ $value =~ ^-?[0-9]+$ && ${#value} -le 6 ]] || {
                traffic_error "vnStat 配置项 $key 无法解析。"
                return 1
            }
            case $key in
            MonthRotate) traffic_rotate=$value ;;
            SaveInterval) traffic_save=$value ;;
            OfflineSaveInterval) traffic_offline=$value ;;
            UpdateInterval) traffic_update=$value ;;
            UseUTC) traffic_utc=$value ;;
            MonthlyMonths) traffic_monthly=$value ;;
            esac
            ;;
        esac
    done <<<"$config"
    if ((traffic_rotate < 1 || traffic_rotate > 28 || traffic_save < 1 || traffic_save > 60 || traffic_offline < 1 || traffic_offline > 60 || traffic_update < 1 || traffic_update > 300 || traffic_utc < 0 || traffic_utc > 1 || traffic_monthly == 0)); then
        traffic_error 'vnStat 月轮转/保存间隔配置不受支持，或 MonthlyMonths=0 已关闭月统计；请修复 vnStat 配置并重启 vnstat。'
        return 1
    fi
    traffic_freshness=$((traffic_save * 60 + traffic_update * 2 + 120))
}

traffic_period() {
    local today year month day
    today=$(date +%Y-%m-%d) || return 1
    IFS=- read -r year month day <<<"$today"
    year=$((10#$year)) month=$((10#$month)) day=$((10#$day))
    if ((day < traffic_rotate)); then
        month=$((month - 1))
        if ((month == 0)); then month=12; year=$((year - 1)); fi
    fi
    traffic_year=$year traffic_month=$month
    printf -v traffic_period_date '%04d-%02d-%02d' "$year" "$month" "$traffic_rotate"
    traffic_period_start=$(date -d "$traffic_period_date 00:00:00" +%s) || return 1
    month=$((month + 1))
    if ((month == 13)); then month=1; year=$((year + 1)); fi
    printf -v traffic_period_end_date '%04d-%02d-%02d' "$year" "$month" "$traffic_rotate"
    traffic_period_end=$(date -d "$traffic_period_end_date 00:00:00" +%s) || return 1
}

traffic_daemon_active() {
    if [[ $is_systemd ]]; then
        systemctl is-active --quiet vnstat
    elif [[ $is_openrc ]]; then
        rc-service vnstat status >/dev/null 2>&1
    else
        traffic_error '未发现 systemd 或 OpenRC，无法确认 vnstat 守护进程。'
    fi
}

traffic_prepare_vnstat() {
    local names name registered=0 added=0
    ip link show dev "$traffic_iface" >/dev/null 2>&1 || { traffic_error "接口不存在：$traffic_iface（请用 ip link 确认）。"; return 1; }
    names=$(LC_ALL=C vnstat --dbiflist 1 2>/dev/null) || names=
    while IFS= read -r name; do
        [[ $name != "$traffic_iface" ]] || registered=1
    done <<<"$names"
    if (( ! registered )); then
        LC_ALL=C vnstat --add -i "$traffic_iface" || {
            traffic_error "无法注册 vnStat 接口 $traffic_iface；请检查 vnstat 数据库权限和 vnstat --dbiflist。"
            return 1
        }
        added=1
    fi
    if [[ $is_systemd ]]; then
        traffic_without_lock systemctl enable --now vnstat || { traffic_error '无法启用 vnstat.service；请检查 systemctl status vnstat。'; return 1; }
        if ((added)); then
            traffic_without_lock systemctl restart vnstat || { traffic_error '注册后重启 vnstat 失败。'; return 1; }
        fi
    elif [[ $is_openrc ]]; then
        traffic_without_lock rc-update add vnstat default || { traffic_error '无法为 vnstat 配置 OpenRC 开机启动。'; return 1; }
        if ((added)); then
            traffic_without_lock rc-service vnstat restart || { traffic_error '无法重启 vnstat 服务。'; return 1; }
        else
            traffic_without_lock rc-service vnstat start || { traffic_error '无法启动 vnstat 服务。'; return 1; }
        fi
    else
        traffic_error '仅支持 systemd / OpenRC；请先安装并启用相应 init 系统的 vnstat 服务。'
        return 1
    fi
    traffic_daemon_active || { traffic_error 'vnstat 守护进程未运行，请检查 vnstat 服务日志。'; return 1; }
}

traffic_load_hooks() {
    if ! declare -F traffic_install_jobs >/dev/null || ! declare -F traffic_remove_jobs >/dev/null; then
        [[ -r $is_sh_dir/src/systemd.sh ]] || { traffic_error "找不到任务安装模块：$is_sh_dir/src/systemd.sh"; return 1; }
        . "$is_sh_dir/src/systemd.sh" || return 1
    fi
    declare -F traffic_install_jobs >/dev/null && declare -F traffic_remove_jobs >/dev/null || {
        traffic_error '当前脚本缺少流量任务安装/移除函数，请完整更新部署脚本。'
        return 1
    }
}

# Read only the selected interface and select the exact logical billing month.
# vnStat labels a rotated month with its FIRST day, not MonthRotate itself.
traffic_snapshot() {
    local json fields created updated total_tx total_rx count old_created old_updated old_total old_period old_tx row_timestamp row_date
    local TZ=${TZ-}
    traffic_dependencies vnstat jq ip || return 1
    traffic_vnstat_config || return 1
    if ((traffic_utc)); then TZ=UTC0; export TZ; fi
    traffic_now=$(date +%s) || { traffic_error '无法读取系统时间。'; return 1; }
    traffic_period || { traffic_error '无法计算当前月账期（需要支持 date -d 的系统 date）。'; return 1; }
    traffic_daemon_active || { traffic_error 'vnstat 守护进程未运行，拒绝使用可能漏计的流量数据。'; return 1; }
    ip link show dev "$traffic_iface" >/dev/null 2>&1 || { traffic_error "受保护接口不可用：$traffic_iface"; return 1; }
    json=$(LC_ALL=C vnstat --json m 0 -i "$traffic_iface" 2>/dev/null) || {
        traffic_error "无法读取 $traffic_iface 的 vnStat JSON 数据。"
        return 1
    }
    json=$(jq -ce --arg interface "$traffic_iface" '
        def uint: type == "number" and . >= 0 and . <= 9007199254740991 and floor == .;
        select((.jsonversion | tostring) == "2") |
        [.interfaces[] | select(.name == $interface)] | select(length == 1) | .[0] |
        select((.traffic.month | type == "array") and (.traffic.total.tx | uint)
            and (.traffic.total.rx | uint) and all(.traffic.month[];
                (.date.year | uint and . >= 1970 and . <= 9999)
                and (.date.month | uint and . >= 1 and . <= 12) and (.tx | uint)
                and ((.timestamp == null) or (.timestamp | uint))))
    ' <<<"$json" 2>/dev/null) || { traffic_error 'vnStat JSON 结构、接口名或字节计数无效（只支持 JSON API 2）。'; return 1; }
    # Older vnStat 2 releases have date/time objects but no epoch timestamp.
    created=$(traffic_json_time "$json" created) || { traffic_error 'vnStat 创建时间无效。'; return 1; }
    updated=$(traffic_json_time "$json" updated) || { traffic_error 'vnStat 更新时间无效。'; return 1; }
    if ((created > updated || updated > traffic_now || traffic_now - updated > traffic_freshness)); then
        traffic_error "vnStat 数据过期或时间异常（最后更新 $updated，允许滞后 ${traffic_freshness} 秒）；请检查 vnstat 服务、保存间隔和系统时钟。"
        return 1
    fi
    fields=$(jq -r --argjson year "$traffic_year" --argjson month "$traffic_month" '
        [.traffic.month[] | select(.date.year == $year and .date.month == $month)] as $rows |
        [.traffic.total.tx, .traffic.total.rx, ($rows | length), ($rows[0].tx // 0), ($rows[0].timestamp // 0),
         ([.traffic.month[] | select(.date.year > $year or (.date.year == $year and .date.month > $month))] | length),
         (.traffic.month | length)] | @tsv
    ' <<<"$json") || return 1
    local future monthly_count
    IFS=$'\t' read -r total_tx total_rx count traffic_raw row_timestamp future monthly_count <<<"$fields"
    if ((future > 0 || count > 1)); then
        traffic_error 'vnStat 含未来月份或重复当前月份，拒绝不确定的月计数。'
        return 1
    fi
    if ((count == 0)); then
        # Only an entirely empty, freshly created interface can prove a zero.
        # Old-only rows, stale creation dates and disappeared rows fail closed.
        if ((monthly_count != 0 || total_tx != 0 || total_rx != 0 || created != updated || created < traffic_period_start || traffic_now - created > traffic_freshness)); then
            traffic_error 'vnStat 缺少当前账期月记录，不能将旧数据或漏计当作零；请等待守护进程保存当前月数据并检查 MonthlyMonths。'
            return 1
        fi
        traffic_raw=0
    elif ((row_timestamp > 0)); then
        row_date=$(date -d "@$row_timestamp" '+%Y-%m-%d %H:%M:%S') || return 1
        local expected_date
        printf -v expected_date '%04d-%02d-01 00:00:00' "$traffic_year" "$traffic_month"
        [[ $row_date == "$expected_date" && $row_timestamp -le $traffic_now ]] || { traffic_error 'vnStat 月记录时间戳与月份起点不一致。'; return 1; }
    fi
    ((updated >= traffic_period_start)) || { traffic_error 'vnStat 尚未更新到当前账期，拒绝使用上一账期数据。'; return 1; }
    ((traffic_raw <= total_tx)) || { traffic_error 'vnStat 月 TX 大于累计 TX，数据库异常。'; return 1; }
    if [[ ${traffic_state:-} ]]; then
        fields=$(jq -r '[.sample.created,.sample.updated,.sample.total_tx,.sample.period,.sample.tx,.month_rotate,.use_utc] | @tsv' <<<"$traffic_state") || return 1
        local old_rotate old_utc
        IFS=$'\t' read -r old_created old_updated old_total old_period old_tx old_rotate old_utc <<<"$fields"
        if ((old_rotate != traffic_rotate || old_utc != traffic_utc)); then
            traffic_error 'vnStat 的 MonthRotate/UseUTC 已改变，已有月数据不会重算；请恢复原配置，或 disable 后重新启用并用 traffic used 校准。'
            return 1
        fi
        if ((created != old_created || updated < old_updated || total_tx < old_total || traffic_period_start < old_period || (traffic_period_start == old_period && traffic_raw < old_tx))); then
            traffic_error 'vnStat 数据库身份或计数倒退，可能已重建/清空；拒绝把丢失的流量视为零。'
            return 1
        fi
    fi
    traffic_created=$created traffic_updated=$updated traffic_total_tx=$total_tx
}

traffic_json_time() {
    local json=$1 key=$2 timestamp fields year month day hour minute value
    timestamp=$(jq -r --arg key "$key" '.[$key].timestamp // empty' <<<"$json") || return 1
    if [[ $timestamp ]]; then
        [[ $timestamp =~ ^[0-9]+$ && ${#timestamp} -le 12 ]] || return 1
        ((timestamp > 0)) || return 1
        printf '%s\n' "$timestamp"
        return
    fi
    fields=$(jq -er --arg key "$key" '.[$key] | [.date.year,.date.month,.date.day,(.time.hour // 0),(.time.minute // 0)] | @tsv' <<<"$json") || return 1
    IFS=$'\t' read -r year month day hour minute <<<"$fields"
    for value in "$year" "$month" "$day" "$hour" "$minute"; do
        [[ $value =~ ^[0-9]+$ && ${#value} -le 4 ]] || return 1
    done
    printf -v fields '%04d-%02d-%02d %02d:%02d:00' "$year" "$month" "$day" "$hour" "$minute"
    date -d "$fields" +%s 2>/dev/null
}

traffic_update_sample() {
    traffic_state=$(jq -c --argjson period "$traffic_period_start" --argjson tx "$traffic_raw" \
        --argjson total "$traffic_total_tx" --argjson created "$traffic_created" --argjson updated "$traffic_updated" '
        .sample = {period:$period,tx:$tx,total_tx:$total,created:$created,updated:$updated} |
        if .correction.period != $period then .correction = {period:$period,bytes:0} else . end
    ' <<<"$traffic_state") || return 1
    traffic_correction=$(jq -r '.correction.bytes' <<<"$traffic_state") || return 1
    traffic_used=$((traffic_raw + traffic_correction))
    if ((traffic_used < 0 || traffic_used > 9007199254740991)); then
        traffic_error '校准后的 TX 超出精确范围，拒绝继续。'
        return 1
    fi
    # Keep the subscription header and its freshness bound in the same atomic snapshot.
    local until=$((traffic_updated + traffic_freshness)) billed=$traffic_used remaining
    if ((until > traffic_period_end)); then until=$traffic_period_end; fi
    if ((billed > traffic_limit)); then billed=$traffic_limit; fi
    remaining=$(traffic_remaining)
    if ((remaining >= 1000000000)); then
        printf -v remaining '%d.%02d GB' "$((remaining / 1000000000))" "$((remaining / 10000000 % 100))"
    elif ((remaining >= 1000000)); then
        remaining="$((remaining / 1000000)) MB"
    else
        remaining="$remaining B"
    fi
    traffic_state=$(jq -c --argjson until "$until" --arg remaining "$remaining" \
        --arg header "upload=0; download=$billed; total=$traffic_limit" \
        '.subscription={valid_until:$until,header:$header,remaining:$remaining}' <<<"$traffic_state") || return 1
    traffic_write_state
}

# 0 = disabled/known below quota, 1 = accounting/config failure, 2 = quota reached.
traffic_evaluate() {
    traffic_enabled=false
    [[ -e $is_traffic_file || -L $is_traffic_file ]] || return 0
    traffic_read_state || return 1
    [[ $traffic_enabled == true ]] || return 0
    traffic_snapshot || return 1
    traffic_update_sample || return 1
    if ((traffic_used >= traffic_limit)); then
        return 2
    fi
    return 0
}

traffic_stop_core() {
    if [[ $is_systemd ]]; then
        traffic_without_lock systemctl stop sing-box || { traffic_error '停止 sing-box 失败，请立即检查 systemctl status sing-box。'; return 1; }
    elif [[ $is_openrc ]]; then
        traffic_without_lock rc-service sing-box stop || { traffic_error '停止 sing-box 失败，请立即检查 rc-service sing-box status。'; return 1; }
    else
        traffic_error '无可用服务管理器，无法停止 sing-box。'
        return 1
    fi
}

traffic_guard_locked() {
    local result=0
    traffic_evaluate || result=$?
    if ((result == 2)); then
        traffic_error "拒绝启动：接口 $traffic_iface 本账期 TX $(traffic_format_bytes "$traffic_used") B 已达到配额 $(traffic_format_bytes "$traffic_limit") B。"
    fi
    return "$result"
}

traffic_guard() (
    traffic_defaults
    [[ -e $is_traffic_file || -L $is_traffic_file ]] || return 0
    traffic_locked traffic_guard_locked
)

traffic_check_locked() {
    local result=0
    traffic_evaluate || result=$?
    if ((result == 2)); then
        printf '流量保护：%s 本账期 TX %s B 已达到配额 %s B。\n' "$traffic_iface" "$(traffic_format_bytes "$traffic_used")" "$(traffic_format_bytes "$traffic_limit")" >&2
    fi
    return "$result"
}

traffic_check() (
    local result=0
    traffic_defaults
    [[ -e $is_traffic_file || -L $is_traffic_file ]] || return 0
    traffic_locked traffic_check_locked || result=$?
    ((result != 0)) || return 0
    if ((result == 2)); then
        printf '流量保护：已达配额，停止 sing-box。\n' >&2
    else
        printf '流量保护：账务数据无法可靠读取，按安全策略停止 sing-box。\n' >&2
    fi
    # Release the state lock before stopping a service with an ExecStartPre guard.
    traffic_stop_core
)

traffic_remaining() {
    if ((traffic_used >= traffic_limit)); then
        printf '0'
    else
        printf '%s' "$((traffic_limit - traffic_used))"
    fi
}

traffic_format_bytes() {
    local sign= value=$1 out=
    if [[ $value == -* ]]; then
        sign=-
        value=${value#-}
    fi
    while ((${#value} > 3)); do
        out=",${value: -3}$out"
        value=${value%???}
    done
    printf '%s%s%s' "$sign" "$value" "$out"
}

traffic_print_status() {
    local start end updated zone=${TZ:-服务器本地时区}
    if ((traffic_utc)); then zone=UTC; fi
    if ((traffic_utc)); then
        start=$(TZ=UTC0 date -d "@$traffic_period_start" '+%F %T %Z')
        end=$(TZ=UTC0 date -d "@$traffic_period_end" '+%F %T %Z')
        updated=$(TZ=UTC0 date -d "@$traffic_updated" '+%F %T %Z')
    else
        start=$(date -d "@$traffic_period_start" '+%F %T %Z')
        end=$(date -d "@$traffic_period_end" '+%F %T %Z')
        updated=$(date -d "@$traffic_updated" '+%F %T %Z')
    fi
    printf '月度出站流量保护：已启用\n接口：%s\n' "$traffic_iface"
    printf '本账期已用 TX：%s B；配额：%s B\nvnStat 月 TX：%s B；本期校准：%s B\n' \
        "$(traffic_format_bytes "$traffic_used")" "$(traffic_format_bytes "$traffic_limit")" \
        "$(traffic_format_bytes "$traffic_raw")" "$(traffic_format_bytes "$traffic_correction")"
    printf '本账期剩余 TX：%s B\n' "$(traffic_format_bytes "$(traffic_remaining)")"
    printf '账期：[%s, %s)；MonthRotate=%s（%s）\n最后保存的计数：%s\n' "$start" "$end" "$traffic_rotate" "$zone" "$updated"
    if ((traffic_used >= traffic_limit)); then printf '状态：已达配额\n'; else printf '状态：未达配额\n'; fi
}

traffic_status_locked() {
    local result=0
    traffic_evaluate || result=$?
    if [[ $traffic_enabled != true ]]; then
        ((result == 0)) && printf '月度出站流量保护：未启用。\n'
        return "$result"
    fi
    ((result != 1)) || return 1
    traffic_print_status
}

traffic_enable_commit() {
    [[ ! -e $is_traffic_file && ! -L $is_traffic_file ]] || { traffic_error '已有流量策略，不能重复启用。'; return 1; }
    traffic_snapshot || return 1
    traffic_state=$(jq -cn --arg interface "$traffic_iface" --argjson limit "$traffic_limit" \
        --argjson period "$traffic_period_start" --argjson tx "$traffic_raw" --argjson total "$traffic_total_tx" \
        --argjson created "$traffic_created" --argjson updated "$traffic_updated" \
        --argjson rotate "$traffic_rotate" --argjson utc "$traffic_utc" '
        {version:1,enabled:true,interface:$interface,limit_bytes:$limit,month_rotate:$rotate,use_utc:$utc,
         correction:{period:$period,bytes:0},sample:{period:$period,tx:$tx,total_tx:$total,created:$created,updated:$updated}}
    ') || return 1
    traffic_write_state || return 1
    traffic_enabled=true traffic_correction=0 traffic_used=$traffic_raw
    traffic_print_status
    return 0
}

traffic_enable_operation() {
    local limit=$2
    traffic_dependencies vnstat jq ip || return 1
    traffic_interface_valid "$1" || return 1
    traffic_size "$limit" || return 1
    ((traffic_bytes > 0)) || { traffic_error '配额必须大于 0。'; return 1; }
    if [[ -e $is_traffic_file || -L $is_traffic_file ]]; then
        traffic_error '已有流量策略；修改配额请用 traffic limit，切换接口请先 traffic disable。'
        return 1
    fi
    traffic_iface=$1 traffic_limit=$traffic_bytes traffic_state=
    traffic_load_hooks || return 1
    traffic_prepare_vnstat || return 1
    traffic_snapshot || return 1
    if ! traffic_without_lock traffic_install_jobs; then
        traffic_without_lock traffic_remove_jobs || traffic_error '任务安装失败且回滚不完整；请执行 traffic disable 清理任务。'
        traffic_error '定时检查/启动守卫安装失败，流量保护未启用。'
        return 1
    fi
    if ! traffic_locked traffic_enable_commit; then
        traffic_without_lock traffic_remove_jobs || traffic_error '策略保存失败，任务回滚不完整；请执行 traffic disable。'
        return 1
    fi
    traffic_check
}

traffic_adjust_locked() {
    local action=$1 bytes=$2
    traffic_read_state || return 1
    [[ $traffic_enabled == true ]] || { traffic_error '流量保护未启用。'; return 1; }
    if [[ $action == limit ]]; then
        traffic_limit=$bytes
        traffic_state=$(jq -c --argjson bytes "$bytes" '.limit_bytes=$bytes | del(.subscription)' <<<"$traffic_state") || return 1
        traffic_write_state || return 1
    fi
    traffic_snapshot || return 1
    if [[ $action == used ]]; then
        traffic_state=$(jq -c --argjson period "$traffic_period_start" --argjson bytes "$((bytes - traffic_raw))" \
            '.correction={period:$period,bytes:$bytes}' <<<"$traffic_state") || return 1
    fi
    traffic_update_sample || return 1
    traffic_print_status
    return 0
}

traffic_delete_state() {
    rm -f -- "$is_traffic_file" || { traffic_error '无法删除流量策略。'; return 1; }
}

traffic_disable_operation() {
    local is_caddy_dir=${is_caddy_dir:-/etc/caddy}
    if [[ -f $is_caddy_dir/sites/sing-box-subscription.conf ]]; then
        . "$is_sh_dir/src/subscription.sh" && subscription_disable || return 1
    fi
    traffic_load_hooks || return 1
    traffic_without_lock traffic_remove_jobs || {
        traffic_error '流量检查任务移除失败，保留原策略以免错误放行；请修复服务管理器后重试。'
        return 1
    }
    traffic_locked traffic_delete_state || return 1
    printf '月度出站流量保护：已禁用。\n'
}

traffic_usage() {
    printf '%s\n' '用法：sing-box traffic [status]' \
        '      sing-box traffic enable <接口> <配额>' \
        '      sing-box traffic limit <配额>' \
        '      sing-box traffic used <供应商本账期已用TX>' \
        '      sing-box traffic check | disable' \
        '流量值需整数和单位：B、MB、MiB、GB、GiB、TB、TiB；例如 800GB。'
}

traffic_main() (
    traffic_defaults
    local action=${1:-status}
    (($# == 0)) || shift
    case $action in
    status)
        (($# == 0)) || { traffic_usage; return 1; }
        if [[ ! -e $is_traffic_file && ! -L $is_traffic_file ]]; then
            printf '月度出站流量保护：未启用。使用 sing-box traffic enable <接口> <配额> 启用。\n'
            return 0
        fi
        traffic_locked traffic_status_locked
        ;;
    enable)
        (($# == 2)) || { traffic_usage; return 1; }
        traffic_lifecycle traffic_enable_operation "$@"
        ;;
    limit|used)
        (($# == 1)) || { traffic_usage; return 1; }
        traffic_size "$1" || return 1
        [[ $action != limit ]] || ((traffic_bytes > 0)) || { traffic_error '配额必须大于 0。'; return 1; }
        if ! traffic_locked traffic_adjust_locked "$action" "$traffic_bytes"; then
            traffic_check
            return 1
        fi
        traffic_check
        ;;
    check)
        (($# == 0)) || { traffic_usage; return 1; }
        traffic_check
        ;;
    disable)
        (($# == 0)) || { traffic_usage; return 1; }
        traffic_lifecycle traffic_disable_operation
        ;;
    *) traffic_usage; return 1 ;;
    esac
)

traffic_watch() {
    while :; do
        traffic_check || printf '流量保护：检查/停止失败，请立即检查 vnstat 和 sing-box 服务。\n' >&2
        sleep 60
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1:-} in
    guard) shift; (($# == 0)) && traffic_guard ;;
    check) shift; (($# == 0)) && traffic_check ;;
    watch) shift; (($# == 0)) && traffic_watch ;;
    *) traffic_usage; exit 1 ;;
    esac
fi
