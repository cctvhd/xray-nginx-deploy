#!/usr/bin/env bash
# ============================================================
# modules/firewall.sh
# nftables 防火墙安装与配置
# ============================================================

_firewall_os_family() {
    local os_id os_like
    os_id=$(grep "^ID=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
    os_like=$(grep "^ID_LIKE=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')

    case "$os_id" in
        debian|ubuntu) echo "debian"; return ;;
        rhel|centos|rocky|almalinux|fedora) echo "rhel"; return ;;
    esac
    if echo "$os_like" | grep -qiE 'debian|ubuntu'; then
        echo "debian"
    elif echo "$os_like" | grep -qiE 'rhel|fedora|centos'; then
        echo "rhel"
    else
        echo "unknown"
    fi
}

_firewall_install_pkg() {
    local pkg="$1"
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq >/dev/null 2>&1 || true
        apt-get install -y "$pkg"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$pkg"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "$pkg"
    else
        log_error "未找到支持的包管理器，无法安装 ${pkg}"
        return 1
    fi
}

_firewall_remove_pkg_if_installed() {
    local pkg="$1"
    if command -v dpkg-query >/dev/null 2>&1; then
        dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed" || return 0
        apt-get purge -y "$pkg" || apt-get remove -y "$pkg" || true
    elif command -v rpm >/dev/null 2>&1; then
        rpm -q "$pkg" >/dev/null 2>&1 || return 0
        if command -v dnf >/dev/null 2>&1; then
            dnf remove -y "$pkg" || true
        elif command -v yum >/dev/null 2>&1; then
            yum remove -y "$pkg" || true
        fi
    fi
}

_firewall_disable_service() {
    local service="$1"
    systemctl list-unit-files "${service}.service" >/dev/null 2>&1 || return 0
    if systemctl is-active --quiet "$service" 2>/dev/null; then
        systemctl stop "$service" || true
    fi
    systemctl disable "$service" >/dev/null 2>&1 || true
    systemctl mask "$service" >/dev/null 2>&1 || true
    log_info "已停用 ${service}.service"
}

_firewall_cleanup_non_nft() {
    log_step "检测并清理非 nftables 防火墙..."

    _firewall_disable_service "ufw"
    _firewall_disable_service "firewalld"
    _firewall_disable_service "iptables"
    _firewall_disable_service "ip6tables"
    _firewall_disable_service "netfilter-persistent"

    if command -v apt-get >/dev/null 2>&1; then
        _firewall_remove_pkg_if_installed "ufw"
        _firewall_remove_pkg_if_installed "firewalld"
        _firewall_remove_pkg_if_installed "iptables-persistent"
        _firewall_remove_pkg_if_installed "netfilter-persistent"
    else
        _firewall_remove_pkg_if_installed "firewalld"
        _firewall_remove_pkg_if_installed "iptables-services"
    fi
}

_firewall_detect_nft_config_path() {
    local unit_path family
    unit_path=$(systemctl cat nftables.service 2>/dev/null \
        | sed -nE 's/.*nft[[:space:]].*-f[[:space:]]+([^[:space:];]+).*/\1/p' \
        | tail -1)
    if [[ -n "$unit_path" ]]; then
        echo "$unit_path"
        return
    fi

    family=$(_firewall_os_family)
    case "$family" in
        rhel) echo "/etc/sysconfig/nftables.conf" ;;
        *) echo "/etc/nftables.conf" ;;
    esac
}

_firewall_current_ssh_ports() {
    local ports dropin="/etc/ssh/sshd_config.d/10-xray-deploy-security.conf"

    if [[ -f "$dropin" ]]; then
        ports=$(awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2 }' "$dropin" \
            | sort -n -u \
            | tr '\n' ' ' \
            | sed 's/[[:space:]]*$//')
        if [[ -n "$ports" ]]; then
            echo "$ports"
            return
        fi
    fi

    ports=$(get_state "SSH_PORTS" "")
    if [[ -n "$ports" ]]; then
        echo "$ports"
        return
    fi
    ports=$(ss -tlnp 2>/dev/null \
        | awk '/sshd|ssh/{print $4}' \
        | grep -oE '[0-9]+$' \
        | sort -n -u \
        | tr '\n' ' ' \
        | sed 's/[[:space:]]*$//')
    [[ -n "$ports" ]] && echo "$ports" || echo "22"
}

_firewall_validate_ports() {
    local port
    [[ -n "${1:-}" ]] || return 0
    for port in $1; do
        [[ "$port" =~ ^[0-9]+$ ]] || return 1
        (( port >= 1 && port <= 65535 )) || return 1
    done
}

_firewall_ports_to_set() {
    local ports="$1"
    printf '%s' "$ports" | tr ' ' ',' | sed 's/,,*/,/g;s/^,//;s/,$//'
}

_firewall_build_extra_tcp() {
    local ports="$1"
    [[ -z "$ports" ]] && return 0
    echo "        tcp dport { $(_firewall_ports_to_set "$ports") } ct state new accept"
}

_firewall_build_extra_udp() {
    local ports="$1"
    [[ -z "$ports" ]] && return 0
    echo "        udp dport { $(_firewall_ports_to_set "$ports") } accept"
}

# Hysteria2 端口跳跃 UDP 段放行（从状态文件读取范围）
# 注意：当前 hysteria 自建 nft redirect 表（prerouting 阶段把跳跃段改写为 443），
# 包进 input 链时 dport 已是 443，本规则命中不到，属防御性纵深——
# 仅当未来 hysteria 改用 DNAT/不自建表时才参与转发。不可据此认为它「修复了端口跳跃」。
_firewall_build_porthopping_udp() {
    local start end
    start=$(get_state "HYSTERIA2_PH_START" "")
    end=$(get_state "HYSTERIA2_PH_END" "")
    [[ -z "$start" || -z "$end" ]] && return 0
    [[ "$start" =~ ^[0-9]+$ && "$end" =~ ^[0-9]+$ ]] || return 0
    (( start >= 1 && end <= 65535 && start < end )) || return 0
    echo "        udp dport ${start}-${end} accept"
}

_firewall_build_ipv6_rules() {
    local dual_stack="$1"
    [[ "$dual_stack" == "true" ]] || return 0
    cat <<'CONF'

    set blacklist_v6 {
        type ipv6_addr; flags interval;
    }
CONF
}

_firewall_build_ipv6_input() {
    local dual_stack="$1"
    [[ "$dual_stack" == "true" ]] || return 0
    cat <<'CONF'
        ip6 saddr @blacklist_v6 drop
        ip6 nexthdr ipv6-icmp icmpv6 type echo-request limit rate 10/second burst 20 packets accept
        ip6 nexthdr ipv6-icmp icmpv6 type {
            echo-reply,
            destination-unreachable,
            packet-too-big,
            time-exceeded,
            parameter-problem,
            nd-router-solicit,
            nd-router-advert,
            nd-neighbor-solicit,
            nd-neighbor-advert,
            nd-redirect,
            mld-listener-query,
            mld-listener-report,
            mld-listener-done
        } accept
CONF
}

_firewall_write_nft_config() {
    local config="$1" ssh_ports="$2" extra_tcp="$3" extra_udp="$4" dual_stack="$5"
    local ssh_set
    ssh_set=$(_firewall_ports_to_set "$ssh_ports")
    mkdir -p "$(dirname "$config")"
    [[ -f "$config" ]] && cp -f "$config" "${config}.bak.$(date +%Y%m%d%H%M%S)"

    cat > "$config" << CONF
#!/usr/sbin/nft -f
# Auto-generated by xray-nginx-deploy firewall module
# Generated at: $(date '+%Y-%m-%d %H:%M:%S')

flush ruleset

table inet filter {
    set blacklist_v4 {
        type ipv4_addr; flags interval;
    }
$(_firewall_build_ipv6_rules "$dual_stack")
    chain input {
        type filter hook input priority 0; policy drop;

        ip saddr @blacklist_v4 drop
$(_firewall_build_ipv6_input "$dual_stack")
        iif "lo" accept
        ct state { established, related } accept
        ct state invalid drop

        ip protocol icmp icmp type echo-request limit rate 10/second burst 20 packets accept
        ip protocol icmp icmp type != echo-request accept

        # SSH 限速仅 IPv4（ip saddr meter）；IPv6 SSH 有意不放行，避免双栈暴露面
        tcp dport { ${ssh_set} } ct state new meter ssh_meter { ip saddr limit rate 10/minute burst 5 packets } accept
        tcp dport { ${ssh_set} } ct state new reject with tcp reset

        tcp dport { 80, 443 } ct state new accept
        udp dport 443 accept
$(_firewall_build_extra_tcp "$extra_tcp")
$(_firewall_build_extra_udp "$extra_udp")
$(_firewall_build_porthopping_udp)
        limit rate 10/second burst 30 packets log prefix "[nft drop in] " flags all level warn
        drop
    }

    chain forward {
        type filter hook forward priority 0; policy drop;
        ct state invalid drop
        ct state { established, related } accept
        ip6 nexthdr ipv6-icmp accept
        log prefix "[nft drop fwd] " limit rate 2/second drop
    }

    chain output {
        type filter hook output priority 0; policy accept;
    }
}
CONF
}

# 写配置 + 验证 + 加载 + 重启相关服务（hysteria / crowdsec bouncer）。
# 供交互入口 run_firewall_nftables 和无交互刷新 firewall_refresh_from_state 共用。
_firewall_apply_config() {
    local config="$1" ssh_ports="$2" extra_tcp="$3" extra_udp="$4" dual_stack="$5"
    _firewall_write_nft_config "$config" "$ssh_ports" "$extra_tcp" "$extra_udp" "$dual_stack"
    log_step "验证 nftables 配置..."
    if ! nft -c -f "$config"; then
        log_error "nftables 配置验证失败: ${config}"
        return 1
    fi

    systemctl enable nftables >/dev/null 2>&1 || true
    systemctl restart nftables
    nft -f "$config"

    # flush ruleset 会清掉 hysteria 启动时自建的端口跳跃 redirect 表，
    # 以及 crowdsec bouncer 自建的封禁表。
    # 端口跳跃启用时需重启 hysteria 让其重建；
    # crowdsec bouncer 不会在 flush 后自动重建表（实测：flush 后等几分钟
    # 表仍不存在，必须重启 bouncer 才会重建），所以这里也重启它。
    if [[ -n "$(get_state "HYSTERIA2_PH_START" "")" ]] \
        && systemctl is-active --quiet hysteria-server 2>/dev/null; then
        log_step "重启 hysteria-server 以重建端口跳跃 redirect 表..."
        systemctl restart hysteria-server
    fi

    if systemctl is-active --quiet crowdsec-firewall-bouncer 2>/dev/null; then
        log_step "重启 crowdsec-firewall-bouncer 以重建封禁表..."
        systemctl restart crowdsec-firewall-bouncer
    fi

    save_state "FIREWALL_BACKEND" "nftables"
    save_state "FIREWALL_NFT_CONFIG" "$config"
    save_state "FIREWALL_SSH_PORTS" "$ssh_ports"
    save_state "FIREWALL_EXTRA_TCP" "$extra_tcp"
    save_state "FIREWALL_EXTRA_UDP" "$extra_udp"
    save_state "FIREWALL_DUAL_STACK" "$dual_stack"
    save_state "CONF_FIREWALL" "1"
    return 0
}

# 用 state 里已存的值（无交互）重新生成并加载防火墙配置。
# 供 hysteria2 换跳跃段后调用，清理旧段的放行规则。
# 若从未配过防火墙（无 state），按当前 SSH 端口 + 默认双栈生成。
firewall_refresh_from_state() {
    local config ssh_ports extra_tcp extra_udp dual_stack
    if ! command -v nft >/dev/null 2>&1; then
        log_step "安装 nftables..."
        _firewall_install_pkg "nftables"
    fi
    config=$(_firewall_detect_nft_config_path)
    ssh_ports=$(get_state "FIREWALL_SSH_PORTS" "")
    [[ -z "$ssh_ports" ]] && ssh_ports=$(_firewall_current_ssh_ports)
    extra_tcp=$(get_state "FIREWALL_EXTRA_TCP" "")
    extra_udp=$(get_state "FIREWALL_EXTRA_UDP" "")
    dual_stack=$(get_state "FIREWALL_DUAL_STACK" "true")
    _firewall_apply_config "$config" "$ssh_ports" "$extra_tcp" "$extra_udp" "$dual_stack"
}

run_firewall_nftables() {
    log_step "========== nftables 防火墙安装与配置 =========="

    local config ssh_ports extra_tcp extra_udp dual_stack
    _firewall_cleanup_non_nft

    if ! command -v nft >/dev/null 2>&1; then
        log_step "安装 nftables..."
        _firewall_install_pkg "nftables"
    fi

    config=$(_firewall_detect_nft_config_path)
    ssh_ports=$(_firewall_current_ssh_ports)

    echo ""
    log_info "nftables 配置文件: ${config}"
    log_info "默认放行（无需填写，模板固定写入）: TCP 80, 443 / UDP 443"
    log_info "SSH 放行端口: ${ssh_ports}"
    if command -v nft >/dev/null 2>&1 && nft list chain inet filter input >/dev/null 2>&1; then
        log_info "当前已放行端口（live 规则）:"
        nft list chain inet filter input 2>/dev/null | grep -E "dport.*accept" | sed "s/^[[:space:]]*/    /"
    else
        log_info "当前无 live nftables input 规则（尚未配置）"
    fi
    local _saved_tcp _saved_udp
    _saved_tcp=$(get_state "FIREWALL_EXTRA_TCP" "")
    _saved_udp=$(get_state "FIREWALL_EXTRA_UDP" "")
    [[ -n "$_saved_tcp" ]] && log_info "已保存的额外 TCP 端口: ${_saved_tcp}"
    [[ -n "$_saved_udp" ]] && log_info "已保存的额外 UDP 端口: ${_saved_udp}"
    local _default_ssh="$ssh_ports"
    while true; do
        read -rp "SSH 放行端口（填数字，多个用空格分隔，回车保持默认 ${_default_ssh}）: " input_ssh
        ssh_ports="${input_ssh:-$_default_ssh}"
        _firewall_validate_ports "$ssh_ports" && break
        log_error "SSH 端口格式无效: ${ssh_ports}（应为 1-65535 的数字，多个用空格分隔）"
    done

    read -rp "是否启用 IPv6 双栈规则？[Y/n]: " input_dual
    dual_stack="true"
    [[ "${input_dual,,}" == "n" ]] && dual_stack="false"

    while true; do
        read -rp "额外 TCP 端口（填数字，空格分隔，回车保持已保存值${_saved_tcp:+: $_saved_tcp}）: " extra_tcp
        extra_tcp="${extra_tcp:-$_saved_tcp}"
        _firewall_validate_ports "$extra_tcp" && break
        log_error "额外 TCP 端口格式无效: ${extra_tcp}（应为 1-65535 的数字）"
    done

    while true; do
        read -rp "额外 UDP 端口（填数字，空格分隔，回车保持已保存值${_saved_udp:+: $_saved_udp}）: " extra_udp
        extra_udp="${extra_udp:-$_saved_udp}"
        _firewall_validate_ports "$extra_udp" && break
        log_error "额外 UDP 端口格式无效: ${extra_udp}（应为 1-65535 的数字）"
    done

    # 当前 SSH 连接端口不在放行列表：先警告并要求确认。
    # 注意 established 连接会继续放行，当前会话不断不代表新规则没问题。
    local _cur_ssh_port=""
    [[ -n "${SSH_CONNECTION:-}" ]] && _cur_ssh_port=$(awk '{print $4}' <<<"$SSH_CONNECTION")
    [[ -z "$_cur_ssh_port" ]] && log_warn "无法检测当前 SSH 端口（SSH_CONNECTION 为空，sudo 时常见），请自行确认放行列表包含实际 SSH 端口"
    if [[ -n "$_cur_ssh_port" ]] && ! grep -qw "$_cur_ssh_port" <<<"$ssh_ports"; then
        log_warn "当前 SSH 连接端口 ${_cur_ssh_port} 不在放行列表（${ssh_ports}）里！"
        log_warn "应用后当前会话不会断（established 放行），但新连接将被拒绝。"
        local _confirm
        read -rp "确认继续？[y/N]: " _confirm
        [[ "${_confirm,,}" == "y" ]] || { log_info "已取消，未应用防火墙"; return 0; }
    fi

    # 备份脚本自己的表（inet filter）与配置文件，60 秒内未确认则回滚。
    # 只恢复自己的表，不 flush ruleset，避免清掉 hysteria/crowdsec 的表。
    local _bak_table="" _bak_config=""
    if nft list table inet filter >/dev/null 2>&1; then
        _bak_table=$(mktemp); nft -s list table inet filter > "$_bak_table"
    fi
    if [[ -f "$config" ]]; then
        _bak_config=$(mktemp); cp -a "$config" "$_bak_config"
    fi

    # 回滚：只恢复自己的表；断线（HUP）时也要执行
    _firewall_rollback() {
        trap - HUP
        log_warn "正在回滚防火墙规则..."
        nft delete table inet filter 2>/dev/null || true
        if [[ -n "$_bak_table" ]]; then
            if ! nft -f "$_bak_table"; then
                log_error "回滚恢复失败！当前可能无防火墙规则。备份文件保留在: ${_bak_table}"
                log_error "手动恢复: nft -f ${_bak_table}"
                return 1
            fi
        fi
        if [[ -n "$_bak_config" ]]; then cp -a "$_bak_config" "$config"; else rm -f "$config"; fi
        log_warn "已回滚到应用前的规则"
        rm -f "$_bak_table" "$_bak_config"
        return 0
    }
    trap '_firewall_rollback >/dev/null 2>&1; exit 129' HUP  # 断线时终端已断，日志丢弃，先恢复规则

    _firewall_apply_config "$config" "$ssh_ports" "$extra_tcp" "$extra_udp" "$dual_stack" || { trap - HUP; return 1; }

    echo ""
    log_warn "防火墙已应用。请新开一个 SSH 窗口验证能登录（当前会话不断不算数），"
    local _ok=""
    read -t 60 -rp "确认新连接正常请输入 y（60 秒无确认自动回滚）: " _ok || true
    if [[ "${_ok,,}" != "y" ]]; then
        log_warn "未确认"
        _firewall_rollback || return 1
        return 1   # 未确认即本次未应用成功，外层提示执行失败/中断
    fi
    trap - HUP
    rm -f "$_bak_table" "$_bak_config"

    log_info "nftables 防火墙配置完成"
}
