#!/usr/bin/env bash
# ============================================================
# modules/unbound.sh
# Unbound 本地递归 DNS 安装配置
# 策略：完全替换 unbound.conf，conf.d 写自定义配置
# 兼容：Debian/Ubuntu/AlmaLinux/RHEL/Fedora
# ============================================================

check_unbound_installed() {
    if command -v unbound &>/dev/null && systemctl is-active --quiet unbound 2>/dev/null; then
        return 0
    fi
    return 1
}

get_stack_mode() {
    case "${HW_DUAL_STACK:-ipv4}" in
        yes|dual|dual-stack|dualstack|ipv4v6) echo "dual" ;;
        ipv6|v6|ipv6-only)                    echo "ipv6" ;;
        *)                                     echo "ipv4" ;;
    esac
}

detect_unbound_stack_mode() {
    local has_v4=0 has_v6=0
    ip -o -4 addr show scope global 2>/dev/null | grep -q . && has_v4=1 || true
    ip -o -6 addr show scope global 2>/dev/null | grep -v ' fe80:' | grep -q . && has_v6=1 || true
    if [[ $has_v4 -eq 1 && $has_v6 -eq 1 ]]; then echo "dual"
    elif [[ $has_v6 -eq 1 ]];                then echo "ipv6"
    else                                          echo "ipv4"; fi
}

collect_unbound_stack_mode() {
    # 系统配置已设置网络类型（state HW_DUAL_STACK）时直接用，不再重复询问
    local _saved_stack
    _saved_stack=$(get_state "HW_DUAL_STACK" "")
    if [[ -n "${_saved_stack}" && "${_saved_stack}" != "unknown" ]]; then
        HW_DUAL_STACK="$_saved_stack"
        log_info "Unbound 网络栈模式（读取系统配置）: $(get_stack_mode)"
        return 0
    fi
    if [[ -n "${HW_DUAL_STACK:-}" && "${HW_DUAL_STACK}" != "unknown" ]]; then
        log_info "Unbound 网络栈模式（读取系统配置）: $(get_stack_mode)"
        return 0
    fi
    local detected_stack default_stack stack_choice default_choice
    detected_stack=$(detect_unbound_stack_mode)
    default_stack=$(get_stack_mode)
    [[ -z "${HW_DUAL_STACK:-}" ]] && default_stack="$detected_stack"

    echo "网络栈类型："
    echo " 1. 双栈 IPv4 + IPv6"
    echo " 2. 单栈 IPv4"
    echo " 3. 单栈 IPv6"
    case "$detected_stack" in
        dual) log_info "自动检测建议: 双栈 IPv4 + IPv6" ;;
        ipv6) log_info "自动检测建议: 单栈 IPv6" ;;
        *)    log_info "自动检测建议: 单栈 IPv4" ;;
    esac

    case "$default_stack" in
        dual) default_choice="1" ;;
        ipv6) default_choice="3" ;;
        *)    default_choice="2" ;;
    esac

    read -rp "请选择 [1-3，默认${default_choice}]: " stack_choice
    case "${stack_choice:-$default_choice}" in
        1) HW_DUAL_STACK="dual" ;;
        3) HW_DUAL_STACK="ipv6" ;;
        *) HW_DUAL_STACK="ipv4" ;;
    esac
    log_info "Unbound 网络栈模式: ${HW_DUAL_STACK}"
}

# ── 包管理器辅助 ─────────────────────────────────────────────
_pkg_install() {
    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        apt-get install -y "$@"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$@"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "$@"
    else
        log_error "未找到可用的包管理器"
        exit 1
    fi
}

_pkg_remove() {
    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        apt-get remove -y --purge "$@" 2>/dev/null || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf remove -y "$@" 2>/dev/null || true
    elif command -v yum >/dev/null 2>&1; then
        yum remove -y "$@" 2>/dev/null || true
    fi
}

purge_unbound() {
    log_step "彻底清理 Unbound 残留..."
    systemctl stop    unbound                      2>/dev/null || true
    systemctl disable unbound                      2>/dev/null || true
    systemctl disable --now unbound-anchor.service 2>/dev/null || true
    systemctl mask    unbound-anchor.service        2>/dev/null || true

    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        _pkg_remove unbound unbound-anchor
    else
        _pkg_remove unbound unbound-libs
    fi

    rm -rf /etc/unbound /var/lib/unbound /run/unbound
    rm -f  /usr/local/bin/update-root-hints.sh
    rm -f  /etc/cron.weekly/update-root-hints
    rm -f  /etc/systemd/system/unbound-root-update.service
    rm -f  /etc/systemd/system/unbound-root-update.timer
    systemctl daemon-reload 2>/dev/null || true
	# 临时恢复公网 DNS，防止卸载后 resolv.conf 仍指向 127.0.0.1 导致 DNS 中断
	chattr -i /etc/resolv.conf 2>/dev/null || true
	echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf
    log_info "Unbound 清理完成"
}

install_unbound() {
    log_step "安装 Unbound..."
    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1
    fi
    _pkg_install unbound
    if ! command -v unbound &>/dev/null; then
        log_error "Unbound 安装失败"
        exit 1
    fi
    log_info "Unbound 安装成功"
}

disable_systemd_resolved() {
    log_step "禁用 systemd-resolved..."
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        systemctl stop    systemd-resolved
        systemctl disable systemd-resolved
        log_info "已禁用 systemd-resolved"
    fi
    if [[ -L /etc/resolv.conf ]]; then
        rm -f /etc/resolv.conf
    fi
}

download_root_hints() {
    log_step "下载 root.hints..."
    mkdir -p /etc/unbound /var/lib/unbound
    curl -fsSL https://www.internic.net/domain/named.root \
        -o /etc/unbound/root.hints 2>/dev/null || true

    if [[ ! -s /etc/unbound/root.hints ]]; then
        log_warn "下载失败，使用内置列表..."
        cat > /etc/unbound/root.hints << 'HINTS_EOF'
. 3600000 NS A.ROOT-SERVERS.NET.
A.ROOT-SERVERS.NET. 3600000 A 198.41.0.4
A.ROOT-SERVERS.NET. 3600000 AAAA 2001:503:ba3e::2:30
. 3600000 NS B.ROOT-SERVERS.NET.
B.ROOT-SERVERS.NET. 3600000 A 170.247.170.2
. 3600000 NS C.ROOT-SERVERS.NET.
C.ROOT-SERVERS.NET. 3600000 A 192.33.4.12
. 3600000 NS D.ROOT-SERVERS.NET.
D.ROOT-SERVERS.NET. 3600000 A 199.7.91.13
. 3600000 NS E.ROOT-SERVERS.NET.
E.ROOT-SERVERS.NET. 3600000 A 192.203.230.10
. 3600000 NS F.ROOT-SERVERS.NET.
F.ROOT-SERVERS.NET. 3600000 A 192.5.5.241
. 3600000 NS G.ROOT-SERVERS.NET.
G.ROOT-SERVERS.NET. 3600000 A 192.112.36.4
. 3600000 NS H.ROOT-SERVERS.NET.
H.ROOT-SERVERS.NET. 3600000 A 198.97.190.53
. 3600000 NS I.ROOT-SERVERS.NET.
I.ROOT-SERVERS.NET. 3600000 A 192.36.148.17
. 3600000 NS J.ROOT-SERVERS.NET.
J.ROOT-SERVERS.NET. 3600000 A 192.58.128.30
. 3600000 NS K.ROOT-SERVERS.NET.
K.ROOT-SERVERS.NET. 3600000 A 193.0.14.129
. 3600000 NS L.ROOT-SERVERS.NET.
L.ROOT-SERVERS.NET. 3600000 A 199.7.83.42
. 3600000 NS M.ROOT-SERVERS.NET.
M.ROOT-SERVERS.NET. 3600000 A 202.12.27.33
HINTS_EOF
    fi
    chown unbound:unbound /etc/unbound/root.hints 2>/dev/null || true
    log_info "root.hints 准备完成"
}

init_trust_anchor() {
    log_step "初始化 DNSSEC trust anchor..."
    mkdir -p /var/lib/unbound
    chown unbound:unbound /var/lib/unbound 2>/dev/null || true

    if [[ ! -s /var/lib/unbound/root.key ]]; then
        unbound-anchor -a /var/lib/unbound/root.key 2>/dev/null || true
        log_info "root.key 已生成"
    else
        # 已存在也刷新一次：信任锚会过期/轮换，旧锚会让验证全失败。
        unbound-anchor -a /var/lib/unbound/root.key 2>/dev/null || true
        log_info "root.key 已存在，已刷新"
    fi
    # auto-trust-anchor-file 运行时会更新该文件，unbound 用户必须可写
    chown unbound:unbound /var/lib/unbound/root.key 2>/dev/null || true
}

sanitize_unbound_service_name() {
    local value="${1:-}"
    value=$(echo "${value,,}" | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//')
    [[ -n "$value" ]] || value="$(hostname -s 2>/dev/null || echo unbound)"
    echo "$value"
}

infer_unbound_service_name() {
    local candidate="${UNBOUND_SERVICE_NAME:-}"
    if [[ -z "$candidate" ]]; then
        candidate="$(hostname -s 2>/dev/null || echo unbound)"
    fi
    sanitize_unbound_service_name "$candidate"
}

collect_unbound_service_name() {
    local default_name input
    default_name=$(infer_unbound_service_name)
    read -rp "Unbound 服务名称（用于配置文件名，默认 ${default_name}）: " input
    UNBOUND_SERVICE_NAME=$(sanitize_unbound_service_name "${input:-$default_name}")
    log_info "Unbound 服务配置文件名: ${UNBOUND_SERVICE_NAME}.conf"
}

get_thread_count() {
    local cores
    cores=$(nproc)
    if   [[ $cores -ge 4 ]]; then echo 4
    elif [[ $cores -ge 2 ]]; then echo 2
    else echo 1; fi
}

get_effective_mem_gb() {
    local mem_mb
    mem_mb=$(awk '/MemTotal/{print int($2/1024 + 0.5)}' /proc/meminfo)
    if   (( mem_mb >= 1792 && mem_mb < 2048 )); then echo 2
    elif (( mem_mb >= 3584 && mem_mb < 4096 )); then echo 4
    elif (( mem_mb >= 7168 && mem_mb < 8192 )); then echo 8
    else awk -v m="$mem_mb" 'BEGIN { print int(m/1024) }'; fi
}

# ── 获取服务器 IP ───────────────────────────────────────────
_get_server_ipv4() {
    ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1
}

_get_server_ipv6() {
    ip -o -6 addr show scope global 2>/dev/null | grep -v ' fe80:' | awk '{print $4}' | cut -d/ -f1 | head -1
}

# ── 构建自有域名内部解析 ──────────────────────────────────────
# 域名清单取自 rebuild_protocol_domains 由注册表 + 各域 mode 派生出的
# DIRECT_DOMAINS / CDN_DOMAINS，不再逐个数 *_DOMAIN 槽位键——槽位键只有协议主域，
# 漏掉同协议多域时的次域，而且每加一个协议都得回来补一笔。
_build_own_domain_zones() {
    local direct_str cdn_str
    direct_str=$(get_state "DIRECT_DOMAINS" "")
    cdn_str=$(get_state "CDN_DOMAINS" "")

    local server_ipv4 server_ipv6
    server_ipv4=$(_get_server_ipv4)
    server_ipv6=$(_get_server_ipv6)

    # 收集直连域名（去重，保留注册表顺序）
    local -a _direct_domains=()
    local -A _seen=()
    local _d
    for _d in $direct_str; do
        [[ -n "$_d" ]] || continue
        [[ -n "${_seen[$_d]:-}" ]] && continue
        _seen["$_d"]=1
        _direct_domains+=("$_d")
    done

    if [[ ${#_direct_domains[@]} -eq 0 && -z "$cdn_str" ]]; then
        # ⚠️ 本函数的 stdout 被调用方捕获成配置正文（unbound.sh:462
        #    `own_domain_zones=$(_build_own_domain_zones)`），告警必须走 stderr，
        #    用 log_warn（裸 echo）会把告警文字写进 unbound 配置。
        echo "[WARN] DIRECT_DOMAINS / CDN_DOMAINS 均为空：本地解析将不含自有域名的 local-zone" >&2
        echo "[WARN]   若本机确实配了域名，请到「域名与证书 → 申请证书/配置表 → 配置域名表」（或「刷新/修复域名协议分配」）重建派生；本流程不写 state" >&2
        echo "    # 暂无自有域名配置"
        return
    fi

    local _dom
    for _dom in "${_direct_domains[@]}"; do
        echo "    local-zone: \"${_dom}.\" typetransparent"
        [[ -n "$server_ipv4" ]] && echo "    local-data: \"${_dom}. 300 IN A ${server_ipv4}\""
        [[ -n "$server_ipv6" ]] && echo "    local-data: \"${_dom}. 300 IN AAAA ${server_ipv6}\""
    done

    # CDN 域名：只标注注释，不做本地解析
    if [[ -n "$cdn_str" ]]; then
        echo ""
        echo "    # === CDN 域名（不做本地解析，走上游 CDN）==="
        for _dom in $cdn_str; do
            echo "    # CDN 域名: ${_dom}"
        done
    fi
}

# ── 版本敏感选项探测 ──────────────────────────────────────────
# 老发行版（如 EL8 的 unbound 1.7.x）不识别较新的配置关键字，
# unbound-checkconf 遇未知关键字会直接报错。以真实二进制为准探测，
# 支持才输出该选项，避免"装的是老包却写新配置"导致校验/启动失败。
# 用法：_unbound_supports <option> [sample-value]，默认值 yes。
_unbound_supports() {
    local opt="${1:-}" val="${2:-yes}" probe rc
    command -v unbound-checkconf >/dev/null 2>&1 || return 1
    probe=$(mktemp) || return 1
    printf 'server:\n    %s: %s\n' "$opt" "$val" > "$probe"
    unbound-checkconf "$probe" >/dev/null 2>&1
    rc=$?
    rm -f "$probe"
    return "$rc"
}

# ── 生成主配置 /etc/unbound/unbound.conf ────────────────────

_unbound_install_config() {
    # $1=临时文件 $2=目标；校验通过才备份旧文件并替换
    local tmp="$1" target="$2"
    if ! unbound-checkconf "$tmp" >/dev/null 2>&1; then
        log_error "unbound 配置校验失败: ${target}，保留旧配置"
        unbound-checkconf "$tmp" || true
        rm -f "$tmp"
        return 1
    fi
    [[ -f "$target" ]] && cp -f "$target" "${target}.bak"
    mv -f "$tmp" "$target"
    chown root:unbound "$target" 2>/dev/null || true
    chmod 640 "$target"
}

_unbound_fallback_public_dns() {
    chattr -i /etc/resolv.conf 2>/dev/null || true
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
}

_unbound_restart_or_restore() {
    if systemctl restart unbound 2>/dev/null; then
        sleep 2
        systemctl is-active --quiet unbound && return 0
    fi
    log_warn "unbound 重启失败，还原 .bak 配置重试..."
    local f
    for f in /etc/unbound/unbound.conf /etc/unbound/conf.d/*.conf; do
        [[ -f "${f}.bak" ]] && cp -f "${f}.bak" "$f"
    done
    if systemctl restart unbound 2>/dev/null; then
        sleep 2
        if systemctl is-active --quiet unbound; then
            log_error "新配置启动失败，已回滚到旧配置"
            return 1
        fi
    fi
    _unbound_fallback_public_dns
    log_error "unbound 仍无法启动，已临时把 resolv.conf 改为公共 DNS，请检查配置"
    return 1
}

generate_main_config() {
    log_step "生成主配置 /etc/unbound/unbound.conf..."

    local threads mem_gb msg_cache rrset_cache
    threads=$(get_thread_count)
    mem_gb=$(get_effective_mem_gb)
    # 2G 内存机器：256m/512m 上限 + 额外开销可吃 1G 以上，同机还跑 nginx/Xray/
    # sing-box/Hysteria/Caddy/mosdns，OOM 风险；32m/64m 已够用（个人代理 VPS
    # 的实际工作集约 50MB）。>=8GB 那档不动。
    msg_cache="32m"
    rrset_cache="64m"
    [[ $mem_gb -ge 8 ]] && msg_cache="512m" && rrset_cache="1024m"

    local do_ip6="yes"
    local iface_ipv6="    interface: ::1"
    local unbound_prefer_ip6
    [[ "$(get_stack_mode)" == "ipv4" ]] && do_ip6="no" && iface_ipv6="    # interface: ::1  # IPv4-only"
    # 注：只绑回环 ::1，不绑公网 v6（:: 通配）。访问控制本只放行回环，
    # 绑 :: 只会把 :53 暴露到公网 v6 纯当攻击面；resolv.conf 用 127.0.0.1，
    # v6 模式 resolv 走 ::1，二者都在回环覆盖内。
    if [[ "$do_ip6" == "yes" ]] && is_ipv6_preferred 2>/dev/null; then
        unbound_prefer_ip6="yes"
    else
        unbound_prefer_ip6="no"
    fi

    # 仅新版 unbound 支持的关键字：按真实二进制探测后条件输出，
    # 老包自动省略（serve-expired / serve-expired-ttl 为老选项，恒输出）
    local sec_tls="" sec_exp_client="" sec_exp_reply=""
    _unbound_supports tls-system-cert && \
        sec_tls=$'    # tls-system-cert：用系统 CA 包认证上游证书，防 ISP 窥探 DNS\n    tls-system-cert: yes'
    _unbound_supports serve-expired-client-timeout 1800 && \
        sec_exp_client="    serve-expired-client-timeout: 1800"
    _unbound_supports serve-expired-reply-ttl 30 && \
        sec_exp_reply="    serve-expired-reply-ttl: 30"

    local _tmp_main; _tmp_main=$(mktemp /etc/unbound/.unbound.conf.tmp.XXXXXX)
    cat > "$_tmp_main" << MAIN_EOF
# ============================================================
# /etc/unbound/unbound.conf
# 由 xray-nginx-deploy 自动生成 - $(date '+%Y-%m-%d %H:%M:%S')
# ============================================================

server:
    # === 基础设置 ===
    verbosity: 1
    port: 53
    do-ip4: yes
    do-ip6: ${do_ip6}
    do-udp: yes
    do-tcp: yes
    interface: 127.0.0.1
${iface_ipv6}

    # === 访问控制（仅本地）===
    access-control: 127.0.0.0/8 allow
    access-control: ::1 allow
    access-control: 0.0.0.0/0 refuse
    access-control: ::/0 refuse

    # === 性能优化 ===
    num-threads: ${threads}
    so-reuseport: yes
    msg-cache-size: ${msg_cache}
    rrset-cache-size: ${rrset_cache}
    msg-cache-slabs: ${threads}
    rrset-cache-slabs: ${threads}
    key-cache-slabs: ${threads}
    infra-cache-slabs: ${threads}
    cache-max-ttl: 86400
    cache-min-ttl: 0
    prefetch: yes
    prefetch-key: yes
    outgoing-range: 8192
    num-queries-per-thread: 4096
    jostle-timeout: 200
    so-rcvbuf: 8m
    so-sndbuf: 8m

    # === 安全加固 ===
    prefer-ip6: ${unbound_prefer_ip6}
    deny-any: yes
    harden-glue: yes
    harden-referral-path: yes
    harden-below-nxdomain: yes
    hide-identity: yes
    hide-version: yes
    hide-trustanchor: yes

    # === DNSSEC ===
    # 本地验证需两件同时成立，缺一不可：信任锚（auto-trust-anchor-file，
    # 由 init_trust_anchor() 用 unbound-anchor 生成/刷新）+ validator 模块
    # （module-config 里的 validator）。只加信任锚不加载 validator 是假开启；
    # 只改 module-config 不重启也加载不了——reload 不能新增模块，必须 restart。
    # chroot: "" 确保路径从系统根目录解析，不受 directory 影响
    auto-trust-anchor-file: "/var/lib/unbound/root.key"
    root-hints: "/etc/unbound/root.hints"

    # === 过期缓存容错（RFC 8767 stale-while-revalidate）===
    # serve-expired-client-timeout / serve-expired-reply-ttl 需新版 unbound，
    # 老包自动省略（探测见 _unbound_supports）
    serve-expired: yes
    serve-expired-ttl: 86400
${sec_exp_client}
${sec_exp_reply}

    # === 系统参数 ===
    username: "unbound"
    directory: "/etc/unbound"
    chroot: ""
    pidfile: "/run/unbound.pid"
    use-systemd: yes
    # 顺序：validator 在前，iterator 在后；改动后必须 restart，不能 reload
    module-config: "validator iterator"

    # === 上游 DNS（DNS-over-TLS）===
    # tls-system-cert 需新版 unbound，老包自动省略（探测见 _unbound_supports）
    # 必须写在 include 之前：被包含文件可能以其它 section 结尾，
    # 之后再写 server 选项会落入错误 section 报 syntax error
${sec_tls}

    # === 加载扩展配置 ===
    include: "/etc/unbound/conf.d/*.conf"

# === 远程控制 ===
remote-control:
    control-enable: yes
    control-interface: /run/unbound.ctl
    control-use-cert: no

forward-zone:
    name: "."
    forward-tls-upstream: yes
    forward-addr: 1.1.1.1@853#cloudflare-dns.com
    forward-addr: 1.0.0.1@853#cloudflare-dns.com
    forward-addr: 8.8.8.8@853#dns.google
    forward-addr: 8.8.4.4@853#dns.google
MAIN_EOF

    _unbound_install_config "$_tmp_main" /etc/unbound/unbound.conf || return 1
    log_info "主配置生成完成"
}

# ── 生成 conf.d 自定义配置 ───────────────────────────────────
generate_custom_config() {
    log_step "生成自定义配置 /etc/unbound/conf.d/..."

    UNBOUND_SERVICE_NAME=$(infer_unbound_service_name)
    mkdir -p /etc/unbound/conf.d

	# 清理 unbound 包自带或残留的配置文件，避免与脚本主配置冲突
	rm -f /etc/unbound/conf.d/remote-control.conf
	rm -f /etc/unbound/conf.d/example.com.conf
	rm -f /etc/unbound/conf.d/unbound-local-root.conf
	rm -f /etc/unbound/unbound-local-root.conf

    local own_domain_zones
    own_domain_zones=$(_build_own_domain_zones)

    local _tmp_custom; _tmp_custom=$(mktemp /etc/unbound/conf.d/.custom.tmp.XXXXXX)
    cat > "$_tmp_custom" << CUSTOM_EOF
# ============================================================
# /etc/unbound/conf.d/${UNBOUND_SERVICE_NAME}.conf
# 由 xray-nginx-deploy 自动生成 - $(date '+%Y-%m-%d %H:%M:%S')
# ============================================================

server:
    # === 本地域名解析 ===
    local-zone: "localhost." static
    local-data: "localhost. 10800 IN A 127.0.0.1"
    local-data: "localhost. 10800 IN AAAA ::1"
    local-zone: "127.in-addr.arpa." static
    local-zone: "0.0.0.0/8." static
    local-zone: "ip6.arpa." transparent

${own_domain_zones}

    # === 局域与安全域 ===
    do-not-query-localhost: yes
    private-address: 192.168.0.0/16
    private-address: 172.16.0.0/12
    private-address: 10.0.0.0/8
    private-address: 169.254.0.0/16
    private-address: fd00::/8
    private-address: fe80::/10

    # === 特殊系统域名拒绝 ===
    local-zone: "version.bind." refuse
    local-zone: "authors.bind." refuse
    local-zone: "hostname.bind." refuse
    local-zone: "id.server." refuse

    # === 性能统计 ===
    statistics-interval: 0
    statistics-cumulative: no
    extended-statistics: yes
CUSTOM_EOF

    _unbound_install_config "$_tmp_custom" "/etc/unbound/conf.d/${UNBOUND_SERVICE_NAME}.conf" || return 1
    log_info "自定义配置生成完成: /etc/unbound/conf.d/${UNBOUND_SERVICE_NAME}.conf"
}

generate_unbound_config() {
    generate_main_config || return 1
    if ! generate_custom_config; then
        [[ -f /etc/unbound/unbound.conf.bak ]] && cp -f /etc/unbound/unbound.conf.bak /etc/unbound/unbound.conf
        return 1
    fi
}

init_unbound_control() {
    log_info "remote-control 已写入主配置"
}

# ── 历史 root.hints 自动更新任务清理 ─────────────────────────
# 部署为纯转发模式（forward-zone "."），root.hints 从不参与解析，
# 无需每月更新；本函数改为清理旧版脚本曾安装的定时任务残留，
# 避免每月无谓地下载+校验+重启一次 unbound。
remove_root_update_job() {
    log_step "清理历史 root.hints 自动更新任务..."

    systemctl disable --now unbound-root-update.timer   2>/dev/null || true
    systemctl disable --now unbound-root-update.service 2>/dev/null || true
    rm -f /usr/local/bin/update-root-hints.sh
    rm -f /etc/cron.weekly/update-root-hints
    rm -f /etc/systemd/system/unbound-root-update.service
    rm -f /etc/systemd/system/unbound-root-update.timer
    rm -f /var/log/unbound-root-update.log
    rm -rf /var/lib/unbound/root-hints-backup
    rm -f  /var/lib/unbound/root-update.timestamp
    systemctl daemon-reload 2>/dev/null || true

    log_info "历史 root.hints 定时任务已清理（转发模式用不到）"
}

start_unbound() {
    log_step "启动 Unbound 服务..."

    # unbound-anchor.service/timer 负责刷新 root.key，不再 mask；
    # auto-trust-anchor-file 本身也会在运行中更新信任锚，两者互为备份。
    systemctl unmask unbound-anchor.service 2>/dev/null || true
    systemctl enable unbound-anchor.timer 2>/dev/null || true

    if ! unbound-checkconf >/dev/null 2>&1; then
        log_error "配置验证失败"
        unbound-checkconf
        exit 1
    fi

    systemctl enable unbound >/dev/null 2>&1 || true
    if _unbound_restart_or_restore; then
        log_info "Unbound 启动成功"
        setup_resolv_conf
        verify_unbound
    else
        log_error "Unbound 启动失败"
        journalctl -u unbound -n 30 --no-pager
        exit 1
    fi
}

setup_resolv_conf() {
    local resolver_addr="127.0.0.1"
    [[ "$(get_stack_mode)" == "ipv6" ]] && resolver_addr="::1"
    chattr -i /etc/resolv.conf 2>/dev/null || true
    cat > /etc/resolv.conf << RESOLV_EOF
nameserver ${resolver_addr}
options ndots:1 timeout:2 attempts:2
RESOLV_EOF
    chattr +i /etc/resolv.conf 2>/dev/null || true
    log_info "/etc/resolv.conf 配置完成 (nameserver: ${resolver_addr})"
}

verify_unbound() {
    log_step "验证本地递归解析..."
    for domain in google.com github.com cloudflare.com; do
        if dig @127.0.0.1 "$domain" +short +time=5 >/dev/null 2>&1; then
            log_info "解析成功: $domain"
        else
            log_warn "解析失败: $domain"
        fi
    done

    # DNSSEC 验证信号：只有本地 validator 才能产生 AD 标志；上游也能返回
    # SERVFAIL，所以 dnssec-failed.org 的 SERVFAIL 不能单独当证据，必须和
    # AD 标志一起看。两者缺一，都说明本地验证没真正生效。
    if dig @127.0.0.1 cloudflare.com A +dnssec +time=5 2>/dev/null | grep -qE "flags:.*\bad\b"; then
        log_info "DNSSEC 本地验证生效（回答含 AD 标志）"
    else
        log_warn "DNSSEC 未生效：回答无 AD 标志（validator 可能未加载）"
    fi
    if dig @127.0.0.1 dnssec-failed.org A +time=5 2>/dev/null | grep -q "status: SERVFAIL"; then
        log_info "坏签名域名已拦截（dnssec-failed.org SERVFAIL）"
    else
        log_warn "dnssec-failed.org 未返回 SERVFAIL，DNSSEC 验证可能未生效"
    fi
}

# ── 供 install.sh 调用的刷新函数 ─────────────────────────────
# 注意：改动 module-config 等启动期配置后必须用 restart，不能用
# unbound-control reload——reload 只能重读部分配置，新增模块会报错并停机。
refresh_unbound_generated_config() {
    generate_unbound_config || return 1
    _unbound_restart_or_restore || return 1
    log_info "Unbound 配置已刷新"
    return 0
}

# ── 模块入口 ─────────────────────────────────────────────────
run_unbound() {
    log_step "========== Unbound 安装配置 =========="

    if check_unbound_installed; then
        log_info "Unbound 已安装且运行中"
        echo ""
        echo " 1. 跳过"
        echo " 2. 重新配置"
        echo " 3. 完整重装"
        echo " 4. 仅刷新域名配置（不重建基础环境）"
        read -rp "请选择 [1-4，默认1]: " unbound_choice
        case "${unbound_choice:-1}" in
            4)
                refresh_unbound_generated_config && log_info "域名配置已刷新" || log_error "刷新失败"
                ;;
            3)
                collect_unbound_stack_mode
                collect_unbound_service_name
                	trap 'echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf' EXIT
	purge_unbound
                install_unbound
                disable_systemd_resolved
                download_root_hints
                init_trust_anchor
                if ! generate_unbound_config; then
                    _unbound_fallback_public_dns
                    log_error "Unbound 配置生成失败，已临时把 resolv.conf 改为公共 DNS"
                    return 1
                fi
                init_unbound_control
                start_unbound
	trap - EXIT
                remove_root_update_job
                ;;
            2)
                collect_unbound_stack_mode
                collect_unbound_service_name
                disable_systemd_resolved
                mkdir -p /etc/unbound /var/lib/unbound
                chown unbound:unbound /var/lib/unbound 2>/dev/null || true
                download_root_hints
                init_trust_anchor
                if ! generate_unbound_config; then
                    log_error "Unbound 配置生成失败"
                    return 1
                fi
                if _unbound_restart_or_restore; then
                    setup_resolv_conf
                    verify_unbound
                    remove_root_update_job
                else
                    log_error "Unbound 重启失败"
                    journalctl -u unbound -n 20 --no-pager
                    return 1
                fi
                ;;
            *)
                log_info "已跳过 Unbound"
                ;;
        esac
    else
        # 安装顺序: 域名尚未配置时只做安装+基础配置 (自动检测网络栈, 不提问),
        # 自有域名 local-zone 待域名表完成 (「域名与证书 → 申请证书/配置表」) 后由级联自动刷新写入;
        # 不在域名为空时走完整配置流程并报一串"无域名"警告。
        if [[ -z "$(get_state "DIRECT_DOMAINS" "")" && -z "$(get_state "CDN_DOMAINS" "")" && -z "$(get_state "ALL_DOMAINS" "")" ]]; then
            log_info "域名尚未配置：本次只安装 Unbound 并生成基础配置"
            log_info "自有域名本地解析将在域名表配置完成（「域名与证书 → 申请证书/配置表」）后自动刷新写入"
            HW_DUAL_STACK=$(detect_unbound_stack_mode)
            log_info "Unbound 网络栈模式（自动检测）: ${HW_DUAL_STACK}"
        else
            collect_unbound_stack_mode
        fi
        collect_unbound_service_name
        install_unbound
        disable_systemd_resolved
        download_root_hints
        init_trust_anchor
        if ! generate_unbound_config; then
            _unbound_fallback_public_dns
            log_error "Unbound 配置生成失败，已临时把 resolv.conf 改为公共 DNS"
            return 1
        fi
        init_unbound_control
        start_unbound
        remove_root_update_job
    fi

    log_info "========== Unbound 安装配置完成 =========="
    log_info "本地 DNS        : 127.0.0.1:53（转发上游，不递归）"
    log_info "root.hints      : 静态（转发模式无需定时更新）"
}