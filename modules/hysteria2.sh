#!/usr/bin/env bash
# ============================================================
# modules/hysteria2.sh
# Hysteria2 安装 & 配置模块
# 参考: server-audit/hy2.sh — 拥塞控制 / 混淆 / 伪装 / 端口跳跃 / 出站
# ============================================================

install_hysteria2() {
    log_step "安装 Hysteria2（官方脚本 https://get.hy2.sh/）..."

    # 安装前是否已有配置：用来区分「全新安装」与「重跑/升级」（见下方 stop 的判断）
    local _had_config=0
    if [[ -s /etc/hysteria/config.yaml ]]; then
        _had_config=1
    fi

    bash <(curl -fsSL https://get.hy2.sh/)

    if ! command -v hysteria &>/dev/null; then
        log_error "Hysteria2 安装失败"
        exit 1
    fi

    # 官方文档把 `systemctl enable --now` 列为手动步骤：官方脚本只生成示例配置。
    # 仅在全新安装（安装前没有 config.yaml）时确保服务不以示例配置运行；
    # 重跑/升级场景保持服务原状，由 configure_hysteria2 末尾统一 stop→start，
    # 这样 _read_hysteria2 因 EOF 中止时，才真的做到「未重启服务」。
    if (( _had_config == 0 )); then
        systemctl stop hysteria-server.service 2>/dev/null || true
    fi

    local hy_ver
    hy_ver=$(hysteria version 2>&1 | grep -oP '[\d.]+' | head -1)
    log_info "Hysteria2 安装成功: v${hy_ver}"

    # 下载 GeoIP/GeoSite 数据库（供 ACL 使用）
    mkdir -p /var/lib/hysteria
    local GEO_BASE="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download"
    if curl -fsSL "${GEO_BASE}/geoip.dat" -o /var/lib/hysteria/geoip.dat; then
        log_info "geoip.dat 下载完成"
    else
        log_warn "geoip.dat 下载失败，请手动下载后放置到 /var/lib/hysteria/"
        log_warn "  curl -fsSL ${GEO_BASE}/geoip.dat -o /var/lib/hysteria/geoip.dat"
    fi
    if curl -fsSL "${GEO_BASE}/geosite.dat" -o /var/lib/hysteria/geosite.dat; then
        log_info "geosite.dat 下载完成"
    else
        log_warn "geosite.dat 下载失败，请手动下载后放置到 /var/lib/hysteria/"
        log_warn "  curl -fsSL ${GEO_BASE}/geosite.dat -o /var/lib/hysteria/geosite.dat"
    fi
    chown -R hysteria:hysteria /var/lib/hysteria
    chmod 644 /var/lib/hysteria/*.dat 2>/dev/null || true
}

# 统一 read 封装：configure_hysteria2 里所有交互式读取都经这里。读不到输入
# （EOF / 非交互模式，如 `echo "" | ./install.sh`）时不是静默落默认值继续往下
# 跑——那会一路把所有选项落默认、重写 config.yaml 并重启服务，打挂所有现有
# 客户端（F5）——而是大声中止：未改任何配置、未重启服务。
# ⚠️ 必须 exit 而非 return：configure_hysteria2 被 run_hysteria2 直接调用且
#    不检查返回码，return 会漏到「安装 & 配置完成」的假成功日志。
_read_hysteria2() {
    local _prompt="$1" _var="$2"
    if ! read -rp "$_prompt" "$_var"; then
        log_error "读取输入失败（EOF / 非交互模式）：已中止，未改动任何配置、未重启服务" >&2
        if [[ -n "${_hy2_state_snap:-}" && -f "${_hy2_state_snap}" ]]; then
            cp -p "${_hy2_state_snap}" "$STATE_FILE" 2>/dev/null || true
            rm -f "${_hy2_state_snap}"
        fi
        exit 1
    fi
}

# 跳跃间隔归一化：接受 "30" 或 "30s"，要求 >= 5 秒（官方 Port Hopping 文档下限），
# 输出规范形式 "30s"；格式无效或小于 5s 返回非 0。
# 注意用 10# 强制十进制，避免 "08" 被当成八进制报错。
_hy2_norm_interval() {
    local v="${1%s}"
    [[ "$v" =~ ^[0-9]+$ ]] || return 1
    (( 10#$v >= 5 )) || return 1
    echo "$(( 10#$v ))s"
}

# YAML 双引号转义：转义反斜杠和双引号，外包双引号；输入为单行文本。
_hy2_yaml_quote() {
    local _s="$1"
    _s="${_s//\\/\\\\}"
    _s="${_s//\"/\\\"}"
    printf '"%s"' "$_s"
}

# 读一个正整数：空输入用默认值；非法输入警告后重问，最多 3 次后用默认值。
# 结果放在 _hy2_int_val 中（调用方自行赋值给目标变量）。
_hy2_read_int() {
    local _prompt="$1" _default="$2"
    local _i _v
    for _i in 1 2 3; do
        _read_hysteria2 "$_prompt" _v
        _v="${_v:-$_default}"
        if [[ "$_v" =~ ^[0-9]+$ ]] && (( 10#$_v > 0 )); then
            _hy2_int_val="$_v"
            return 0
        fi
        log_warn "输入无效（需正整数），请重新输入 [默认: ${_default}]"
    done
    log_warn "多次输入无效，使用默认值 ${_default}"
    _hy2_int_val="$_default"
}

# 选择伪装代理目标：按 HW_REGION 列出 4 个候选 + 自定义；结果放在 _hy2_proxy_url。
# 候选站均已核实：VPS 上返回 200 且为真实 HTML，大陆不在 GFW 硬墙名单。

_hy2_pick_proxy() {
    local _region _i _choice _url
    local -a _cands _labels
    _region="$(get_state "HW_REGION" "eu")"
    case "${_region}" in
        na)
            _cands=("https://news.ycombinator.com/" "https://www.loc.gov/" "https://www.weather.gov/" "https://www.nasa.gov/")
            _labels=("Hacker News（美国科技论坛）" "美国国会图书馆" "美国国家气象局" "NASA")
            ;;
        as)
            _cands=("https://www.japan.go.jp/" "https://www.visitsingapore.com/" "https://www.jnto.go.jp/" "https://www.openstreetmap.org/")
            _labels=("日本政府门户" "新加坡旅游局" "日本观光局" "OpenStreetMap（全球地图）")
            ;;
        *)
            _cands=("https://www.lrt.lt/" "https://www.delfi.lt/" "https://www.lsm.lv/" "https://www.err.ee/")
            _labels=("立陶宛国家电视台" "立陶宛新闻门户" "拉脱维亚公共媒体" "爱沙尼亚公共广播")
            ;;
    esac
    echo "请选择伪装代理目标网站（地区: ${_region}）："
    for _i in 0 1 2 3; do
        if (( _i == 0 )); then
            echo "  $(( _i + 1 )). ${_cands[_i]} (${_labels[_i]}，默认)"
        else
            echo "  $(( _i + 1 )). ${_cands[_i]} (${_labels[_i]})"
        fi
    done
    echo "  5. 自定义输入"
    _read_hysteria2 "输入序号 [1-5，默认 1]: " _choice
    _choice="${_choice:-1}"
    if [[ "${_choice}" == "5" ]]; then
        _read_hysteria2 "自定义伪装代理地址: " _url
        _hy2_proxy_url="${_url:-${_cands[0]}}"
    elif [[ "${_choice}" =~ ^[1-4]$ ]]; then
        _hy2_proxy_url="${_cands[$(( _choice - 1 ))]}"
    else
        _hy2_proxy_url="${_cands[0]}"
    fi
}

# 按 state 写 hysteria-server 的资源限制 drop-in（CPUQuota + MemoryMax），
# 0 = 不限制该项；两项都为 0 时删掉 drop-in。state 用 get_state 读，
# 这样手动改过的限制不会被以后的“配置 Hysteria2”盖回默认值。
_hysteria2_apply_resource_limits() {
    local limit mem_limit
    limit="$(get_state "HYSTERIA2_CPU_LIMIT" "50")"
    mem_limit="$(get_state "HYSTERIA2_MEM_LIMIT" "512M")"
    local dropin_dir="/etc/systemd/system/hysteria-server.service.d"
    local dropin="${dropin_dir}/cpu-limit.conf"
    if [[ "$limit" == "0" && "$mem_limit" == "0" ]]; then
        rm -f "$dropin"
        log_info "已取消 hysteria-server 的 CPU/内存限制"
        return 0
    fi
    mkdir -p "$dropin_dir"
    {
        echo "# Auto-generated by xray-nginx-deploy hysteria2 module"
        echo "[Service]"
        [[ "$limit" != "0" ]] && echo "CPUQuota=${limit}%"
        [[ "$mem_limit" != "0" ]] && echo "MemoryMax=${mem_limit}"
    } > "$dropin"
    local _desc=()
    [[ "$limit" != "0" ]] && _desc+=("CPU ≤ ${limit}%")
    [[ "$mem_limit" != "0" ]] && _desc+=("内存 ≤ ${mem_limit}")
    log_info "已限制 hysteria-server：${_desc[*]}"
    save_state "HYSTERIA2_CPU_LIMIT" "$limit"
    save_state "HYSTERIA2_MEM_LIMIT" "$mem_limit"
}

# 交互设置 hysteria-server 的 CPU/内存限制（「协议服务 → Hysteria2 → 资源限制」入口）
set_hysteria2_limits() {
    if ! systemctl list-unit-files hysteria-server.service &>/dev/null; then
        log_warn "未找到 hysteria-server 服务，请先完成「协议服务 → Hysteria2 → 安装」"
        return 1
    fi
    local cur_cpu cur_mem
    cur_cpu="$(get_state "HYSTERIA2_CPU_LIMIT" "50")"
    cur_mem="$(get_state "HYSTERIA2_MEM_LIMIT" "512M")"
    log_info "当前限制：CPU ≤ ${cur_cpu}%（0=不限），内存 ≤ ${cur_mem}（0=不限）"
    local _cpu="" _mem="" _in=""
    while true; do
        read -rp "CPU 限制百分比 [当前 ${cur_cpu}，0=不限，回车保持，如 30、40、50、60]: " _in
        [[ -z "$_in" ]] && { _cpu="$cur_cpu"; break; }
        if [[ "$_in" =~ ^[0-9]+$ ]] && (( _in <= 1000 )); then
            _cpu="$_in"; break
        fi
        log_warn "请输入 0-1000 的数字（0=不限）"
    done
    while true; do
        read -rp "内存限制 [当前 ${cur_mem}，0=不限，回车保持，如 256M、512M、1G]: " _in
        [[ -z "$_in" ]] && { _mem="$cur_mem"; break; }
        if [[ "$_in" == "0" ]]; then
            _mem="0"; break
        fi
        if [[ "$_in" =~ ^[0-9]+$ ]]; then
            _mem="${_in}M"; break
        fi
        if [[ "$_in" =~ ^[0-9]+[mMgG]$ ]]; then
            _mem="${_in^^}"; break
        fi
        log_warn "请输入数字 + 单位，如 256M、512M、1G，或 0=不限"
    done
    save_state "HYSTERIA2_CPU_LIMIT" "$_cpu"
    save_state "HYSTERIA2_MEM_LIMIT" "$_mem"
    _hysteria2_apply_resource_limits
    systemctl daemon-reload
    systemctl restart hysteria-server.service
    sleep 2
    if systemctl is-active --quiet hysteria-server.service; then
        log_info "Hysteria2 已重启，限制已生效"
        systemctl show hysteria-server.service -p CPUQuotaPerSecUSec -p MemoryMax
    else
        log_error "Hysteria2 启动失败，请检查：journalctl -u hysteria-server.service --no-pager -n 20"
        return 1
    fi
}

configure_hysteria2() {
    log_step "配置 Hysteria2..."

    # state 快照：配置失败时还原，保证 state 与线上配置一致（订阅不脱节）
    local _hy2_state_snap
    _hy2_state_snap=$(mktemp)
    cp -p "$STATE_FILE" "$_hy2_state_snap" 2>/dev/null || true

    # 记下改之前的跳跃段，结尾时若变了就刷新防火墙清理旧段
    local _old_ph_start _old_ph_end
    _old_ph_start=$(get_state "HYSTERIA2_PH_START" "")
    _old_ph_end=$(get_state "HYSTERIA2_PH_END" "")

    # ── 0. 生成 UUID ────────────────────────────────────────
    local _uuid
    _uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || {
        dd if=/dev/urandom bs=16 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n'
        echo
    })

    # ── 1. 域名（从 state 自动读取，不再交互询问）────────
    local HY2_DOMAIN
    HY2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")

    if [[ -z "${HY2_DOMAIN}" ]]; then
        log_error "Hysteria2 域名未配置，请先执行「域名与证书 → 申请证书/配置表」添加域名并分配协议"
        exit 1
    fi

    # 规则 1（2026-10-02）：此处原有 save_state "HYSTERIA2_DOMAIN" —— 原样写回，冗余，删除。
    log_info "Hysteria2 域名: ${HY2_DOMAIN}"

    # ── 2. 证书路径（三段式：域名 cert → 根域 cert → 手动输入）────
    local root_domain HY2_CERT HY2_KEY
    root_domain=$(echo "$HY2_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')

    if [[ -f "/etc/letsencrypt/live/${HY2_DOMAIN}/fullchain.pem" ]]; then
        HY2_CERT="/etc/letsencrypt/live/${HY2_DOMAIN}/fullchain.pem"
        HY2_KEY="/etc/letsencrypt/live/${HY2_DOMAIN}/privkey.pem"
    elif [[ -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
        HY2_CERT="/etc/letsencrypt/live/${root_domain}/fullchain.pem"
        HY2_KEY="/etc/letsencrypt/live/${root_domain}/privkey.pem"
    else
        _read_hysteria2 "证书路径 fullchain.pem: " HY2_CERT
        _read_hysteria2 "私钥路径 privkey.pem:   " HY2_KEY
    fi

    log_info "证书: ${HY2_CERT}"
    log_info "私钥: ${HY2_KEY}"

    # ── 3. 端口 ──────────────────────────────────────────────
    local HY2_PORT
    HY2_PORT=$(get_state "HYSTERIA2_PORT")
    if [[ -z "${HY2_PORT}" ]]; then
        _read_hysteria2 "Hysteria2 端口 [默认: 443]: " HY2_PORT
        HY2_PORT="${HY2_PORT:-443}"
        save_state "HYSTERIA2_PORT" "${HY2_PORT}"
        log_info "端口: ${HY2_PORT}"
    else
        log_info "复用已配置端口: ${HY2_PORT}"
    fi

    # ── 4. 密码 ──────────────────────────────────────────────
    local HY2_PASS
    HY2_PASS=$(get_state "HYSTERIA2_PASSWORD")
    if [[ -z "${HY2_PASS}" ]]; then
        HY2_PASS=$(openssl rand -base64 18)
        save_state "HYSTERIA2_PASSWORD" "${HY2_PASS}"
        log_info "已生成新密码"
    else
        log_info "复用已有密码"
    fi

    # ── 5. 拥塞控制（参考 hy2.sh: 1397-1457）─────────────────
    # 默认 Brutal（激进），可选 BBR / Reno
    local congestion_mode congestion_type bbr_profile
    local ignore_client_bandwidth delay download upload
    local disable_loss_comp="false"

    echo ""
    echo "请选择拥塞控制模式:"
    echo "  1. Brutal (默认，Hysteria2 专属，固定速率，恶劣网络首选)"
    echo "  2. BBR (均衡，兼容性好)"
    echo "  3. Reno (保守，最稳)"
    _read_hysteria2 "输入序号 [1-3，默认 1]: " congestion_num
    case "${congestion_num}" in
        2)
            congestion_mode="bbr"
            congestion_type="bbr"
            ignore_client_bandwidth="true"
            echo "BBR 预设等级:"
            echo "  1. conservative (保守)"
            echo "  2. standard (默认/均衡)"
            echo "  3. aggressive (激进)"
            _read_hysteria2 "输入序号 [1-3，默认 2]: " bbr_num
            case "${bbr_num}" in
                1) bbr_profile="conservative" ;;
                3) bbr_profile="aggressive" ;;
                *) bbr_profile="standard" ;;
            esac
            log_info "拥塞控制: BBR / ${bbr_profile}"
            save_state "HYSTERIA2_CONGESTION" "bbr"
            save_state "HYSTERIA2_UPLOAD" ""
            save_state "HYSTERIA2_DOWNLOAD" ""
            ;;
        3)
            congestion_mode="reno"
            congestion_type="reno"
            ignore_client_bandwidth="true"
            log_info "拥塞控制: Reno"
            save_state "HYSTERIA2_CONGESTION" "reno"
            save_state "HYSTERIA2_UPLOAD" ""
            save_state "HYSTERIA2_DOWNLOAD" ""
            ;;
        *)
            congestion_mode="brutal"
            congestion_type=""
            ignore_client_bandwidth="false"
            _hy2_read_int "到服务器的平均延迟 (ms) [默认: 200]: " 200
            delay="${_hy2_int_val}"
            _hy2_read_int "期望下行速度 (mbps) [默认: 50]: " 50
            download="${_hy2_int_val}"
            _hy2_read_int "期望上行速度 (mbps) [默认: 10]: " 10
            upload="${_hy2_int_val}"
            log_info "拥塞控制: Brutal / delay=${delay}ms dl=${download}mbps ul=${upload}mbps"
            save_state "HYSTERIA2_CONGESTION" "brutal"
            save_state "HYSTERIA2_UPLOAD" "${upload}"
            save_state "HYSTERIA2_DOWNLOAD" "${download}"
            # Brutal 丢包补偿开关：默认开（补偿）；关掉后严格按设定速率发。
            # 只影响服务端发送 = 客户端下载；上传方向是客户端的事，与此无关。
            echo "Brutal 丢包补偿（丢包时超发一点补速度，默认开启）:"
            echo "  1. 开启补偿 (默认)"
            echo "  2. 关闭补偿 (disableLossCompensation: true)"
            _read_hysteria2 "输入序号 [1-2，默认 1]: " _losscomp_num
            if [[ "${_losscomp_num}" == "2" ]]; then
                disable_loss_comp="true"
                log_info "丢包补偿: 关闭（仅影响服务端发送=客户端下载）"
            else
                disable_loss_comp="false"
                log_info "丢包补偿: 开启"
            fi
            save_state "HYSTERIA2_DISABLE_LOSS_COMP" "${disable_loss_comp}"
            ;;
    esac

    # ── 6. QUIC 窗口参数（参考 hy2.sh: 1608-1618）────────────
    # Brutal 模式：根据 BDP 计算；BBR/Reno：不设置，由 Hysteria 自行管理
    local init_stream max_stream init_conn max_conn
    local max_CRW=0

    if [[ "${congestion_mode}" == "brutal" ]]; then
        # 带宽冗余 ×1.10 (参考 hy2.sh: line 1562-1563)
        local brutal_dl=$(( download + download / 10 ))
        local brutal_ul=$(( upload + upload / 10 ))
        # CRW = 延迟(s) × 带宽(bps) / 8 × 2 (bits→bytes，2×真实BDP；参考 hy2.sh: line 1566)
        local CRW=$(( delay * brutal_dl * 1000000 / 1000 / 8 * 2 ))
        local SRW=$(( CRW / 5 * 2 ))
        init_stream=$(( SRW ))
        max_stream=$(( SRW * 3 / 2 ))
        init_conn=$(( CRW ))
        max_conn=$(( CRW * 3 / 2 ))
        max_CRW=$(( CRW * 3 / 2 ))
        log_info "QUIC 窗口: stream=${init_stream}/${max_stream} conn=${init_conn}/${max_conn}"
    else
        # BBR/Reno 不设置 QUIC 窗口（参考 hy2.sh: line 1614 del quic.*），
        # 否则固定值会限制 BBR 的吞吐能力
        log_info "QUIC 窗口: 由 Hysteria2 自行管理"
    fi


# obfs 密码与认证口令是两个独立字段 (官方文档: obfs.<type>.password
# "a strong password of your choice", 与 auth 无绑定)。给用户独立设置入口:
# 回车保持现值 (无现值则用认证口令), 输入 r 随机生成独立密码, 或直接输入。
_collect_obfs_password() {
    local _cur="$1" _input
    _read_hysteria2 "混淆密码 [回车保持现值，r=随机生成独立密码，或直接输入]: " _input
    case "${_input}" in
        "") echo "${_cur}" ;;
        r|R) openssl rand -hex 16 ;;
        *) echo "${_input}" ;;
    esac
}

    # ── 7. 伪装模式（不使用 / ECH / 混淆，四选一，互斥）───────
    # ECH 与 obfs 是互斥的替代方案而非可叠加的开关：obfs 已把整包
    # 混淆成无特征随机字节，SNI 本就不出现在明文里，再叠 ECH 零收益
    # （官方文档：ECH matters in bare mode ... ECH adds nothing）。
    local obfs_status obfs_type obfs_pass ech_public ech_enabled
    obfs_status="false"; obfs_type=""; obfs_pass=""
    local gecko_min="" gecko_max=""
    ech_public=""; ech_enabled="false"
    echo ""
    echo "伪装模式?"
    echo "  1. 不使用 (默认，性能最好)"
    echo "  2. ECH - 裸连接 + 加密 ClientHello，对中间盒隐藏真实 SNI"
    echo "  3. salamander - 将数据包混淆为无特征随机字节"
    echo "  4. gecko (实验性) - 在 salamander 基础上额外拆分 QUIC 握手包为随机分片，抗 DPI 检测更强"
    _read_hysteria2 "输入序号 [1-4，默认 1]: " obfs_num
    if [[ "${obfs_num}" == "2" ]]; then
        mkdir -p /etc/hysteria
        ech_public="$(get_state "HYSTERIA2_ECH_PUBLIC")"

        if [[ -s /etc/hysteria/ech.pem ]]; then
            # 密钥一旦变化，所有已配 ECH 的客户端立即断连（客户端 ECH
            # 失败即硬失败，不降级），故已存在就原样复用，绝不自动轮换。
            save_state "HYSTERIA2_OBFS" ""
            log_info "复用已有 ECH 密钥 /etc/hysteria/ech.pem (不轮换，外层 SNI: ${ech_public:-未记录})"
        else
            save_state "HYSTERIA2_OBFS" ""
            # 外层明文 SNI —— ECH 对中间盒可见的假名。以下候选均已实测
            # 响应头带 alt-svc: h3（本机无 --http3，只能取这个间接信号），
            # 且已排除在常见审查环境下自身被封锁的域名（用被墙域名做
            # 外层 SNI 等于自曝）。
            local -a _ech_names=(
                www.cloudflare.com
                cdn.jsdelivr.net
                www.amazon.com
                www.samsung.com
                www.akamai.com
            )
            echo ""
            echo "外层明文 SNI —— 中间盒只能看到这个名字，需确实跑 HTTP/3:"
            local _n
            for _n in "${_ech_names[@]}"; do
                echo "    - ${_n}"
            done
            # 每台机器随机取默认值，避免部署出去的机器外层 SNI 全都一样
            local _ech_default="${_ech_names[$(( RANDOM % ${#_ech_names[@]} ))]}"
            local _ech_input
            _read_hysteria2 "外层 SNI [回车采用随机候选: ${_ech_default}]: " _ech_input
            ech_public="${_ech_input:-${_ech_default}}"

            # 软校验：只告警不拦截。脚本也测不了该域名在目标网络是否可达
            # （本机出口在国外），可达性须由运维自行确认。
            if [[ ! "${ech_public}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]]; then
                log_warn "「${ech_public}」格式不像合法域名，仍按输入使用"
            fi
            if curl -sSI --max-time 8 "https://${ech_public}" 2>/dev/null | grep -i '^alt-svc' | grep -qi 'h3'; then
                log_info "已确认 ${ech_public} 广告 HTTP/3"
            else
                log_warn "${ech_public} 未探测到 HTTP/3 广告（可能不支持 H3，也可能是本机网络/curl 限制）——不阻断，请确认其在目标网络可用"
            fi

            # 生成密钥：优先 hysteria 自带子命令（2.12.3+），它不可用**或
            # 没产出文件**都回退 sing-box（输出格式同构：ECH CONFIGS +
            # ECH KEYS 两个 PEM 块）。两处都失败才回退为「不使用伪装」。
            if command -v hysteria >/dev/null 2>&1 && hysteria ech --help >/dev/null 2>&1; then
                hysteria ech --public-name "${ech_public}" --output /etc/hysteria/ech.pem --overwrite >/dev/null 2>&1 || true
            fi
            if [[ ! -s /etc/hysteria/ech.pem ]] && command -v sing-box >/dev/null 2>&1; then
                sing-box generate ech-keypair "${ech_public}" > /etc/hysteria/ech.pem 2>/dev/null || true
            fi
            [[ -s /etc/hysteria/ech.pem ]] && log_info "已生成 ECH 密钥 (外层 SNI: ${ech_public})"
        fi

        if [[ -s /etc/hysteria/ech.pem ]]; then
            # 内含私钥，权限必须 600
            chmod 600 /etc/hysteria/ech.pem
            chown hysteria:hysteria /etc/hysteria/ech.pem 2>/dev/null || true
            save_state "HYSTERIA2_ECH" "1"
            save_state "HYSTERIA2_ECH_PUBLIC" "${ech_public}"
            ech_enabled="true"
            log_info "伪装模式: ECH (裸连接)"
        else
            log_warn "hysteria 与 sing-box 均无法生成 ECH 密钥，回退为「不使用伪装」"
            ech_public=""
            save_state "HYSTERIA2_ECH" ""
            save_state "HYSTERIA2_ECH_PUBLIC" ""
        fi
    elif [[ "${obfs_num}" == "3" ]]; then
        obfs_status="true"
        obfs_type="salamander"
        obfs_pass="$(get_state "HYSTERIA2_OBFS_PASSWORD" "${HY2_PASS}")"
        obfs_pass="$(_collect_obfs_password "${obfs_pass}")" || exit 1
        if [[ "${obfs_pass}" == "${HY2_PASS}" ]]; then
            log_info "混淆: salamander (密码=认证口令，未设独立混淆密码)"
        else
            log_info "混淆: salamander (密码=独立混淆密码)"
        fi
        save_state "HYSTERIA2_OBFS" "salamander"
        save_state "HYSTERIA2_OBFS_PASSWORD" "${obfs_pass}"
        save_state "HYSTERIA2_ECH" ""
        save_state "HYSTERIA2_ECH_PUBLIC" ""
    elif [[ "${obfs_num}" == "4" ]]; then
        obfs_status="true"
        obfs_type="gecko"
        obfs_pass="$(get_state "HYSTERIA2_OBFS_PASSWORD" "${HY2_PASS}")"
        obfs_pass="$(_collect_obfs_password "${obfs_pass}")" || exit 1
        if [[ "${obfs_pass}" == "${HY2_PASS}" ]]; then
            log_info "混淆: gecko (实验性，密码=认证口令，未设独立混淆密码)"
        else
            log_info "混淆: gecko (实验性，密码=独立混淆密码)"
        fi
        save_state "HYSTERIA2_OBFS" "gecko"
        save_state "HYSTERIA2_OBFS_PASSWORD" "${obfs_pass}"
        save_state "HYSTERIA2_ECH" ""
        save_state "HYSTERIA2_ECH_PUBLIC" ""
        # Gecko 分片大小：默认留空（官方 512/1200）；填了就校验 0 < min ≤ max ≤ 2048，
        # max 超过 1452 时提醒（超过路径 MTU 会被分片/丢包），但不强制拦截。
        local _gmin_raw _gmax_raw
        _read_hysteria2 "Gecko 最小分片字节 [默认留空=官方 512]: " _gmin_raw
        _read_hysteria2 "Gecko 最大分片字节 [默认留空=官方 1200]: " _gmax_raw
        gecko_min=""; gecko_max=""
        if [[ -n "${_gmin_raw}" || -n "${_gmax_raw}" ]]; then
            local _gmin="${_gmin_raw:-512}" _gmax="${_gmax_raw:-1200}"
            local _tries=0 _ok="false"
            while (( _tries < 3 )); do
                if [[ ${_gmin} =~ ^[0-9]+$ ]] && [[ ${_gmax} =~ ^[0-9]+$ ]] && (( 10#${_gmin} > 0 && 10#${_gmin} <= 10#${_gmax} && 10#${_gmax} <= 2048 )); then
                    _ok="true"; break
                fi
                log_warn "输入无效（需 0 < 最小 ≤ 最大 ≤ 2048），请重输"
                _read_hysteria2 "Gecko 最小分片字节 [默认 512]: " _gmin_raw
                _read_hysteria2 "Gecko 最大分片字节 [默认 1200]: " _gmax_raw
                _gmin="${_gmin_raw:-512}"; _gmax="${_gmax_raw:-1200}"
                (( _tries++ )) || true
            done
            if [[ "${_ok}" == "true" ]]; then
                gecko_min="${_gmin}"; gecko_max="${_gmax}"
                if (( 10#${gecko_max} > 1452 )); then
                    log_warn "最大分片 ${gecko_max} 超过路径 MTU 安全值 1452，可能被分片/丢包，建议 ≤1452"
                fi
                log_info "Gecko 分片: ${gecko_min}/${gecko_max}"
            else
                log_warn "多次输入无效，改用官方默认（不写 min/max）"
            fi
        fi
        save_state "HYSTERIA2_GECKO_MIN" "${gecko_min}"
        save_state "HYSTERIA2_GECKO_MAX" "${gecko_max}"
    else
        obfs_status="false"
        obfs_type=""
        log_info "混淆: 不使用"
        save_state "HYSTERIA2_OBFS" ""
        save_state "HYSTERIA2_ECH" ""
        save_state "HYSTERIA2_ECH_PUBLIC" ""
    fi

    # ── 8. 伪装类型 ──────────────────────────────────────────
    # 一份设置，两边同步：这里选的类型同时决定 nginx（TCP）和 Hy2（UDP）
    # 的内容。file 用静态模板（与 nginx 站点同一份）；proxy 反代一个网站
    # （nginx 的本站也反代同一个目标）；string 返回固定字符串。
    local masquerade_type masquerade_proxy masquerade_xforwarded
    local masquerade_string masquerade_stuff masquerade_file masquerade_tcp
    local MASQUERADE_URL  # 保留旧变量兼容

    echo ""
    echo "请选择伪装类型:"
    echo "  1. file (默认，静态文件服务器，与 nginx 站点内容一致)"
    echo "  2. proxy (反代一个网站，nginx 本站也反代同一目标)"
    echo "  3. string (返回固定字符串)"
    _read_hysteria2 "输入序号 [1-3，默认 1]: " masq_num
    case "${masq_num}" in
        2)
            masquerade_type="proxy"
            _hy2_pick_proxy
            masquerade_proxy="${_hy2_proxy_url}"
            echo "是否附加 X-Forwarded-For / Host / Proto 请求头?（会把探测者 IP 透传给目标站，官方默认关闭）"
            echo "  1. 启用"
            echo "  2. 关闭 (默认)"
            _read_hysteria2 "输入序号 [1-2，默认 2]: " xfwd
            if [[ "${xfwd}" == "1" ]]; then
                masquerade_xforwarded="true"
            else
                masquerade_xforwarded="false"
            fi
            MASQUERADE_URL="${masquerade_proxy}"
            log_info "伪装: proxy / ${masquerade_proxy} (xForwarded=${masquerade_xforwarded})"
            ;;
        3)
            masquerade_type="string"
            _read_hysteria2 "伪装字符串 [默认: HelloWorld]: " masquerade_string
            masquerade_string="${masquerade_string:-HelloWorld}"
            _read_hysteria2 "HTTP 伪装标头 content-stuff [默认: HelloWorld]: " masquerade_stuff
            masquerade_stuff="${masquerade_stuff:-HelloWorld}"
            log_info "伪装: string / ${masquerade_string}"
            ;;
        *)
            masquerade_type="file"
            masquerade_file="/var/www/${HY2_DOMAIN}"
            mkdir -p "${masquerade_file}"
            # 模板自动分配：(域名, 协议) 在 state 登记，永不与其它域共用
            # 配置 Hy2 时就把模板写进 webroot（nginx 的站点也随之更新）。
            _hy2_tpl_file="$(assign_template "${HY2_DOMAIN}" "hysteria2")"
            if fetch_template "${_hy2_tpl_file}" "${masquerade_file}/index.html"; then
                log_info "伪装: file / ${masquerade_file} (模板: ${_hy2_tpl_file}，与 nginx 站点共用同一份)"
            else
                log_warn "伪装: file / ${masquerade_file} (模板拉取失败，目录为空，伪装将返回 404)"
            fi
            ;;
    esac
    # 一份设置存 state，nginx 生成 Hy2 域站点时读它，两边同步。
    save_state "HYSTERIA2_MASQUERADE" "${masquerade_type}"
    save_state "HYSTERIA2_MASQ_PROXY" "${masquerade_proxy:-}"
    save_state "HYSTERIA2_MASQ_STRING" "${masquerade_string:-}"
    save_state "HYSTERIA2_MASQ_STUFF" "${masquerade_stuff:-}"
    save_state "HYSTERIA2_MASQ_XFORWARDED" "${masquerade_xforwarded:-false}"

    # TCP 共监听（参考 hy2.sh: 1531-1543）
    # Hysteria2 是 UDP 协议；若 nginx 已占用 TCP 端口则无法共绑，自动跳过
    if ss -tlnp 2>/dev/null | grep -q ":${HY2_PORT} " || \
       ss -tlnp 2>/dev/null | grep -q ":${HY2_PORT}$"; then
        masquerade_tcp="false"
        log_info "TCP 伪装监听: 跳过（TCP ${HY2_PORT} 已被 nginx 占用，Hysteria2 仅用 UDP）"
    else
        echo ""
        echo "是否同时监听 tcp/${HY2_PORT} 增强伪装?"
        echo "  1. 启用 (默认，浏览器无 H3 时也能看到伪装内容)"
        echo "  2. 跳过"
        _read_hysteria2 "输入序号 [1-2，默认 1]: " masq_tcp
        if [[ -z "${masq_tcp}" ]] || [[ "${masq_tcp}" == "1" ]]; then
            masquerade_tcp="true"
            log_info "TCP 伪装监听: 启用 (端口 ${HY2_PORT})"
        else
            masquerade_tcp="false"
            log_info "TCP 伪装监听: 跳过"
        fi
    fi

    # ── 9. HTTP/3 屏蔽（参考 hy2.sh: 1545-1557）─────────────
    local block_http3
    echo ""
    echo "是否在服务器屏蔽 HTTP/3 (udp/443)?"
    echo "  使 YouTube 等 QUIC 网站不走 Hysteria2 代理，提升体验"
    echo "  1. 启用 (推荐)"
    echo "  2. 跳过 (默认)"
    _read_hysteria2 "输入序号 [1-2，默认 2]: " bh3
    if [[ "${bh3}" == "1" ]]; then
        block_http3="true"
        log_info "HTTP/3 屏蔽: 启用"
    else
        block_http3="false"
        log_info "HTTP/3 屏蔽: 跳过"
    fi

    # ── 10. 端口跳跃（参考 hy2.sh: 1291-1395）────────────────
    local portHoppingStatus="false"
    local portHoppingStart portHoppingEnd
    local portHoppingIntervalMode portHoppingHopInterval
    local portHoppingMinHopInterval portHoppingMaxHopInterval

    echo ""
    echo "是否使用端口跳跃 (Port Hopping)?"
    echo "  长时间单端口 UDP 容易被 QoS/封锁，端口跳跃可有效缓解"
    echo "  1. 启用 (默认)"
    echo "  2. 跳过"
    _read_hysteria2 "输入序号 [1-2，默认 1]: " ph_status
    if [[ -z "${ph_status}" ]] || [[ "${ph_status}" == "1" ]]; then
        portHoppingStatus="true"
        while true; do
            _read_hysteria2 "起始端口 [默认: 47000]: " portHoppingStart
            portHoppingStart="${portHoppingStart:-47000}"
            _read_hysteria2 "结束端口 [默认: 48000]: " portHoppingEnd
            portHoppingEnd="${portHoppingEnd:-48000}"
            if (( portHoppingStart >= portHoppingEnd )); then
                log_warn "起始端口必须小于结束端口"
                continue
            fi
            if (( portHoppingStart < 1 || portHoppingEnd > 65535 )); then
                log_warn "端口范围无效 (1-65535)"
                continue
            fi
            break
        done
        # 跳跃间隔是【客户端】配置项（transport.udp.hopInterval / minHopInterval /
        # maxHopInterval），服务端 config.yaml 没有对应字段；这里收集后存 state，
        # 并在步骤 16 输出客户端 transport 片段，否则这些输入就是白问。
        echo "跳跃时间模式（仅客户端生效，稍后输出客户端配置片段）:"
        echo "  1. 固定间隔 (默认)"
        echo "  2. 随机间隔"
        _read_hysteria2 "输入序号 [1-2，默认 1]: " ph_mode
        if [[ -z "${ph_mode}" ]] || [[ "${ph_mode}" == "1" ]]; then
            portHoppingIntervalMode="fixed"
            while true; do
                _read_hysteria2 "固定跳跃间隔 [默认: 30s，最低 5s]: " portHoppingHopInterval
                portHoppingHopInterval="${portHoppingHopInterval:-30s}"
                if portHoppingHopInterval=$(_hy2_norm_interval "${portHoppingHopInterval}"); then
                    break
                fi
                log_warn "间隔无效：需为 >= 5 的整数秒，例如 30s"
            done
            save_state "HYSTERIA2_PH_MODE" "fixed"
            save_state "HYSTERIA2_PH_INTERVAL" "${portHoppingHopInterval}"
            save_state "HYSTERIA2_PH_MIN" ""
            save_state "HYSTERIA2_PH_MAX" ""
        else
            portHoppingIntervalMode="random"
            while true; do
                _read_hysteria2 "最小跳跃间隔 [默认: 10s，最低 5s]: " portHoppingMinHopInterval
                portHoppingMinHopInterval="${portHoppingMinHopInterval:-10s}"
                if portHoppingMinHopInterval=$(_hy2_norm_interval "${portHoppingMinHopInterval}"); then
                    break
                fi
                log_warn "间隔无效：需为 >= 5 的整数秒，例如 10s"
            done
            while true; do
                _read_hysteria2 "最大跳跃间隔 [默认: 30s，须 >= 最小间隔]: " portHoppingMaxHopInterval
                portHoppingMaxHopInterval="${portHoppingMaxHopInterval:-30s}"
                if portHoppingMaxHopInterval=$(_hy2_norm_interval "${portHoppingMaxHopInterval}") \
                   && (( ${portHoppingMaxHopInterval%s} >= ${portHoppingMinHopInterval%s} )); then
                    break
                fi
                log_warn "间隔无效：需为 >= 5 的整数秒，且不小于最小间隔 ${portHoppingMinHopInterval}"
            done
            save_state "HYSTERIA2_PH_MODE" "random"
            save_state "HYSTERIA2_PH_INTERVAL" ""
            save_state "HYSTERIA2_PH_MIN" "${portHoppingMinHopInterval}"
            save_state "HYSTERIA2_PH_MAX" "${portHoppingMaxHopInterval}"
        fi
        log_info "端口跳跃: ${portHoppingStart}-${portHoppingEnd} (${portHoppingIntervalMode})"
        save_state "HYSTERIA2_PH_START" "${portHoppingStart}"
        save_state "HYSTERIA2_PH_END" "${portHoppingEnd}"
    else
        log_info "端口跳跃: 不使用"
        save_state "HYSTERIA2_PH_START" ""
        save_state "HYSTERIA2_PH_END" ""
        save_state "HYSTERIA2_PH_MODE" ""
        save_state "HYSTERIA2_PH_INTERVAL" ""
        save_state "HYSTERIA2_PH_MIN" ""
        save_state "HYSTERIA2_PH_MAX" ""
    fi

    # trafficStats（参考 hy2.sh: 1770-1775）
    # 端口首次随机生成后存 state，以后复用；每次重配都变会断监控/防火墙规则。
    local ts_port
    ts_port="$(get_state "HYSTERIA2_STATS_PORT" "")"
    # 统计端口固定在 9000-9999：避开临时端口范围 10000-65535，
    # 否则出站连接可能占用该端口，导致 hysteria 重启绑定失败。
    # state 里的旧值（>=10000）会被下面的判断视为无效并重新生成。
    if [[ -z "${ts_port}" ]] || ! [[ "${ts_port}" =~ ^[0-9]+$ ]] || (( ts_port < 9000 || ts_port > 9999 )); then
        local _old_ts_port="${ts_port}" _try _found=0
        # 排除常用服务端口与 state 里已分配的端口（SSH / 端口跳跃范围），
        # ss 只能查到正在监听的，还没启动的靠这里挡。
        local _ph_start _ph_end _ssh_ports
        _ph_start="$(get_state "HYSTERIA2_PH_START" "")"
        _ph_end="$(get_state "HYSTERIA2_PH_END" "")"
        _ssh_ports="$(get_state "SSH_PORTS" "")"
        for _try in $(seq 1 10); do
            ts_port=$(( RANDOM % 1000 + 9000 ))
            case "$ts_port" in 9000|9090|9100|9443) continue ;; esac
            [[ " ${_ssh_ports//,/ } " == *" ${ts_port} "* ]] && continue
            if [[ "${_ph_start}" =~ ^[0-9]+$ && "${_ph_end}" =~ ^[0-9]+$ ]] \
               && (( ts_port >= _ph_start && ts_port <= _ph_end )); then
                continue
            fi
            [[ -n "$(ss -Hlntu "sport = :${ts_port}" 2>/dev/null)" ]] && continue
            _found=1; break
        done
        if [[ "$_found" != "1" ]]; then
            log_error "Hysteria2 统计端口生成失败：9000-9999 内重试 10 次均被占用/排除"
            cp -p "$_hy2_state_snap" "$STATE_FILE" 2>/dev/null || true
            log_warn "已还原 Hysteria2 相关 state"
            rm -f "$_hy2_state_snap"
            return 1
        fi
        save_state "HYSTERIA2_STATS_PORT" "${ts_port}"
        [[ -n "${_old_ts_port}" ]] && log_info "Hysteria2 统计端口已从 ${_old_ts_port} 改为 ${ts_port}（避开临时端口范围）"
    fi

    # ── 11. 写入配置文件 ──────────────────────────────────────
    mkdir -p /etc/hysteria

    # 先写临时文件，YAML 校验通过才备份旧配置并替换（见 trafficStats 段之后）
    local yaml
    yaml=$(mktemp /etc/hysteria/.config.yaml.tmp.XXXXXX)

    # listen（参考 hy2.sh: 1574-1580）
    if [[ "${portHoppingStatus}" == "true" ]]; then
        echo "listen: :${HY2_PORT},${portHoppingStart}-${portHoppingEnd}" >> "$yaml"
    else
        echo "listen: :${HY2_PORT}" >> "$yaml"
    fi

    # tls + sniGuard（参考 hy2.sh: 1685-1698）
    cat >> "$yaml" << EOF
tls:
  cert: /etc/hysteria/fullchain.pem
  key: /etc/hysteria/privkey.pem
  sniGuard: strict
EOF

    # ech（裸连接 + 加密 ClientHello；与 obfs 互斥，故不同时出现）
    # 该文件同时含 ECH KEYS(私钥，服务端用) 与 ECH CONFIGS(公开，客户端用)
    if [[ "${ech_enabled}" == "true" ]]; then
        cat >> "$yaml" << EOF
ech:
  keyPath: /etc/hysteria/ech.pem
EOF
    fi

    # auth
    cat >> "$yaml" << EOF
auth:
  type: password
  password: ${HY2_PASS}
EOF

    # resolver（使用系统 DNS，参考 hy2.sh 默认行为）
    cat >> "$yaml" << EOF
resolver:
  type: udp
  udp:
    addr: 127.0.0.1:53
    timeout: 4s
EOF

    # ignoreClientBandwidth（参考 hy2.sh: 1593）
    echo "ignoreClientBandwidth: ${ignore_client_bandwidth}" >> "$yaml"

    # congestion（参考 hy2.sh: 1594-1601）
    if [[ "${congestion_mode}" != "brutal" ]]; then
        cat >> "$yaml" << EOF
congestion:
  type: ${congestion_type}
EOF
        if [[ "${congestion_type}" == "bbr" ]]; then
            echo "  bbrProfile: ${bbr_profile}" >> "$yaml"
        fi
    fi

    # obfs（参考 hy2.sh: 1608-1612）
    if [[ "${obfs_status}" == "true" ]]; then
        cat >> "$yaml" << EOF
obfs:
  type: ${obfs_type}
  ${obfs_type}:
    password: ${obfs_pass}
EOF
        if [[ "${obfs_type}" == "gecko" ]]; then
            [[ -n "${gecko_min:-}" ]] && echo "    minPacketSize: ${gecko_min}" >> "$yaml"
            [[ -n "${gecko_max:-}" ]] && echo "    maxPacketSize: ${gecko_max}" >> "$yaml"
        fi
    fi

    # quic（参考 hy2.sh: 1608-1618）
    # Brutal 模式写入 BDP 计算值；BBR/Reno 不设置，由内核自动管理
    if [[ "${congestion_mode}" == "brutal" ]]; then
        cat >> "$yaml" << EOF
quic:
  initStreamReceiveWindow: ${init_stream}
  maxStreamReceiveWindow: ${max_stream}
  initConnReceiveWindow: ${init_conn}
  maxConnReceiveWindow: ${max_conn}
  maxIdleTimeout: 30s
  maxIncomingStreams: 1024
  disablePathMTUDiscovery: false
EOF
    else
        cat >> "$yaml" << EOF
quic:
  maxIdleTimeout: 30s
  maxIncomingStreams: 1024
  disablePathMTUDiscovery: false
EOF
    fi

    # bandwidth（参考 hy2.sh: 1619-1624 — Brutal 写入，BBR/Reno 跳过）
    # 方向注意：服务端 up = 服务端发送 = 客户端下行，down = 服务端接收 = 客户端上行
    # （官方文档：server upload = client download, vice versa）
    # 所以 up 取 download（brutal_dl），down 取 upload（brutal_ul），不能反过来
    if [[ "${congestion_mode}" == "brutal" ]]; then
        cat >> "$yaml" << EOF
bandwidth:
  up: ${brutal_dl:-${download}} mbps
  down: ${brutal_ul:-${upload}} mbps
EOF
        if [[ "${disable_loss_comp:-false}" == "true" ]]; then
            echo "  disableLossCompensation: true" >> "$yaml"
        fi
    fi

    # speedTest（参考 hy2.sh: 1655）
    echo "speedTest: true" >> "$yaml"

    # masquerade（参考 hy2.sh: 1626-1654）
    case "${masquerade_type}" in
        "string")
            cat >> "$yaml" << EOF
masquerade:
  type: string
  string:
    content: $(_hy2_yaml_quote "${masquerade_string}")
    headers:
      content-type: text/plain
      custom-stuff: $(_hy2_yaml_quote "${masquerade_stuff}")
    statusCode: 200
EOF
            ;;
        "file")
            cat >> "$yaml" << EOF
masquerade:
  type: file
  file:
    dir: ${masquerade_file}
EOF
            ;;
        *)
            # proxy
            cat >> "$yaml" << EOF
masquerade:
  type: proxy
  proxy:
    url: ${masquerade_proxy:-${MASQUERADE_URL:-https://news.ycombinator.com/}}
    rewriteHost: true
EOF
            if [[ "${masquerade_xforwarded}" != "false" ]]; then
                echo "    xForwarded: true" >> "$yaml"
            fi
            ;;
    esac

    # TCP 共监听（参考 hy2.sh: 1652-1654）
    if [[ "${masquerade_tcp}" == "true" ]]; then
        echo "  listenHTTPS: :${HY2_PORT}" >> "$yaml"
    fi

    # ACL — only inline（acl.file 和 acl.inline 不能共存，二选一）
    local acl_entries=()
    [[ "${block_http3}" == "true" ]] && acl_entries+=("reject(all, udp/443)")
    acl_entries+=("reject(10.0.0.0/8)" "reject(172.16.0.0/12)" "reject(192.168.0.0/16)")
    acl_entries+=("reject(127.0.0.0/8)" "reject(fc00::/7)" "reject(::1/128)")
    # geosite:cn 误杀例外：共享列表见 install.sh GEOSITE_CN_EXCEPTION_DOMAINS。
    # suffix: 匹配裸域及全部子域（Hy2 ACL 原生语法）；例外出站与最后一条
    # final 保持一致（将来加链式开关时只改 _acl_final_outbound 一处）。
    local _acl_final_outbound="direct"
    local -a _geosite_cn_exceptions=()
    if declare -p GEOSITE_CN_EXCEPTION_DOMAINS >/dev/null 2>&1; then
        _geosite_cn_exceptions=("${GEOSITE_CN_EXCEPTION_DOMAINS[@]}")
    else
        _geosite_cn_exceptions=(gstatic.com googleapis.com gvt2.com)
    fi
    local _exc_domain
    for _exc_domain in "${_geosite_cn_exceptions[@]}"; do
        acl_entries+=("${_acl_final_outbound}(suffix:${_exc_domain})")
    done
    acl_entries+=("reject(geosite:cn)" "reject(geosite:tld-cn)" "reject(geoip:cn)")
    # 屏蔽域名（PT 站等）— 三处同源：modules/xray.sh / modules/singbox.sh / 本文件，改要一起改。
    # 服务端兜底：客户端路由指对了它永不触发；指错了这几个站直接被拒（不是改走直连）。
    # ⚠️ hysteria 的域匹配只有 suffix:（匹配该域及其子域），没有 domain: 前缀——
    #    裸写 btschool.club 只匹配该主机、不含子域，用它就漏掉 pt./tracker. 这些。
    acl_entries+=("reject(suffix:btschool.club)" "reject(suffix:pthome.org)")
    acl_entries+=("reject(suffix:tjupt.org)" "reject(suffix:m-team.cc)")
    acl_entries+=("reject(suffix:nanyangpt.com)")
    acl_entries+=("${_acl_final_outbound}(all)")
    {
        echo "acl:"
        echo "  geoip: /var/lib/hysteria/geoip.dat"
        echo "  geosite: /var/lib/hysteria/geosite.dat"
        echo "  geoUpdateInterval: 168h"
        echo "  inline:"
        for entry in "${acl_entries[@]}"; do
            echo "    - ${entry}"
        done
    } >> "$yaml"

    # sniff（参考 hy2.sh: 1753-1757）
    cat >> "$yaml" << EOF
sniff:
  enable: true
  timeout: 2s
  rewriteDomain: false
  tcpPorts: 80,443
  udpPorts: 80,443
EOF

    # outbounds（参考 hy2.sh: 1758-1769）
    cat >> "$yaml" << EOF
outbounds:
  - name: direct
    type: direct
    direct:
      mode: 64
      fastOpen: false
  - name: v4_only
    type: direct
    direct:
      mode: 4
      fastOpen: false
  - name: v6_only
    type: direct
    direct:
      mode: 6
      fastOpen: false
EOF

    cat >> "$yaml" << EOF
trafficStats:
  listen: 127.0.0.1:${ts_port}
  secret: ${HY2_PASS}
EOF

    # YAML 语法检查（hysteria 无纯校验模式，不做 timeout 试跑）
    if python3 -c 'import yaml' 2>/dev/null; then
        if ! python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$yaml"; then
            log_error "Hysteria2 配置 YAML 语法检查失败，保留旧配置"
            rm -f "$yaml"
            cp -p "$_hy2_state_snap" "$STATE_FILE" 2>/dev/null || true
            log_warn "已还原 Hysteria2 相关 state"
            rm -f "$_hy2_state_snap"
            return 1
        fi
    else
        log_warn "未安装 PyYAML，跳过语法检查"
    fi
    if [[ -f /etc/hysteria/config.yaml ]]; then
        cp -p /etc/hysteria/config.yaml /etc/hysteria/config.yaml.bak
        chmod 600 /etc/hysteria/config.yaml.bak
    fi
    mv -f "$yaml" /etc/hysteria/config.yaml
    chown hysteria:hysteria /etc/hysteria/config.yaml 2>/dev/null || true
    chmod 600 /etc/hysteria/config.yaml
    log_info "已写入 /etc/hysteria/config.yaml"

    # ── 12. 证书复制到 /etc/hysteria/ ─────────────────────────
    mkdir -p /etc/hysteria
    cp "${HY2_CERT}" /etc/hysteria/fullchain.pem
    cp "${HY2_KEY}"  /etc/hysteria/privkey.pem
    chown hysteria:hysteria /etc/hysteria/fullchain.pem /etc/hysteria/privkey.pem
    log_info "证书已复制到 /etc/hysteria/"

    # ── 13. 系统调优：先读系统现有值和 UDP 总上限，只在需要时才调大 ──
    # rmem_max 是每 socket 上限，udp_mem max 是全系统 UDP 总量上限，rmem 不能超过它；
    # 端口跳跃的 REDIRECT 不需要 ip_forward（只影响三层转发），已删除。
    if [[ ${max_CRW} -gt 0 ]]; then
        local _sys_rmem _sys_wmem _udp_max_pages _udp_max_bytes _need _target
        _sys_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
        _sys_wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
        _udp_max_pages=$(sysctl -n net.ipv4.udp_mem 2>/dev/null | awk '{print $3}')
        _udp_max_bytes=$(( ${_udp_max_pages:-0} * 4096 ))
        _need=${max_CRW}
        if (( _udp_max_bytes > 0 && _need > _udp_max_bytes )); then
            log_warn "所需缓冲 ${_need} 超过 UDP 总上限 ${_udp_max_bytes}，按 UDP 上限取值"
            _need=${_udp_max_bytes}
        fi
        if (( _need > _sys_rmem || _need > _sys_wmem )); then
            _target=${_need}
            (( _sys_rmem > _target )) && _target=${_sys_rmem}
            (( _sys_wmem > _target )) && _target=${_sys_wmem}
            sysctl -w net.core.rmem_max=${_target} 2>/dev/null || true
            sysctl -w net.core.wmem_max=${_target} 2>/dev/null || true
            # 持久化到字典序排最后的文件，确保开机后仍生效（99-xray-optimize.conf 会盖掉 99-hysteria.conf）
            printf 'net.core.rmem_max = %s\nnet.core.wmem_max = %s\n' "${_target}" "${_target}" > /etc/sysctl.d/99-zz-hysteria.conf
            log_info "系统缓冲区已调大到 ${_target}（原 rmem=${_sys_rmem} wmem=${_sys_wmem}），已持久化"
        else
            log_info "系统缓冲区已足够 (rmem=${_sys_rmem} wmem=${_sys_wmem}，需 ${_need})，无需调整"
            # 系统值已足够，删除可能存在的旧覆盖文件，避免它在开机时把值拉低
            [[ -f /etc/sysctl.d/99-zz-hysteria.conf ]] && rm -f /etc/sysctl.d/99-zz-hysteria.conf
        fi
    fi

    # ── 14. 写入 certbot deploy hook ────────────────────────────
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/hysteria-cert.sh << 'HOOK'
#!/bin/bash
# Auto-generated by xray-nginx-deploy — Hysteria2 cert deploy hook
STATE_FILE="/etc/xray-deploy/config.env"

get_hy2_domain() {
    local v
    v=$(grep "^HYSTERIA2_DOMAIN=" "$STATE_FILE" 2>/dev/null \
        | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//")
    [[ -z "$v" ]] && v=$(grep "^ANYTLS_DOMAIN=" "$STATE_FILE" 2>/dev/null \
        | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//")
    echo "$v"
}

[[ -z "$RENEWED_DOMAINS" ]] && exit 0

DOMAIN=$(get_hy2_domain)
[[ -z "$DOMAIN" ]] && { echo "[Hysteria Hook] 无法读取域名"; exit 1; }

# 只处理覆盖本域名的证书：RENEWED_DOMAINS 为空格分隔，
# 精确匹配，或匹配通配符 *.<上一级>（如 hy.example.com ↔ *.example.com）。
MATCHED=0
for d in $RENEWED_DOMAINS; do
    if [[ "$d" == "$DOMAIN" || "$d" == "*.${DOMAIN#*.}" ]]; then
        MATCHED=1
        break
    fi
done
[[ "$MATCHED" -eq 0 ]] && exit 0

# 证书目录查找顺序与 configure_hysteria2 的「三段式」一致：
#   本次续期的 lineage（certbot 提供，最权威）→ live/<域名> → live/<根域，取最后两段>
# 旧版 hook 只用 sed 去掉第一段推导根域，与配置阶段的 awk 取最后两段不一致，
# 且不找 live/<域名>：证书按具体域名签发时会一直「证书文件不存在，跳过」→ 到期不更新。
ROOT_DOMAIN=$(echo "$DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
SRC_DIR=""
for cand in "${RENEWED_LINEAGE:-}" \
            "/etc/letsencrypt/live/${DOMAIN}" \
            "/etc/letsencrypt/live/${ROOT_DOMAIN}"; do
    if [[ -n "$cand" && -f "$cand/fullchain.pem" && -f "$cand/privkey.pem" ]]; then
        SRC_DIR="$cand"
        break
    fi
done

if [[ -n "$SRC_DIR" ]]; then
    cp "$SRC_DIR/fullchain.pem" /etc/hysteria/fullchain.pem
    cp "$SRC_DIR/privkey.pem"   /etc/hysteria/privkey.pem
    chown hysteria:hysteria /etc/hysteria/fullchain.pem /etc/hysteria/privkey.pem
    systemctl restart hysteria-server.service
    echo "[Hysteria Hook] 证书已更新: ${DOMAIN} (来源: ${SRC_DIR})"
else
    echo "[Hysteria Hook] 证书文件不存在: ${DOMAIN}（已查 RENEWED_LINEAGE / live/${DOMAIN} / live/${ROOT_DOMAIN}）"
    exit 1
fi
HOOK
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/hysteria-cert.sh
    log_info "已写入证书部署 hook"

    # ── 15. 启动服务 ──────────────────────────────────────────
    _hysteria2_apply_resource_limits
    systemctl daemon-reload
    systemctl enable hysteria-server.service

    # 先彻底停掉旧进程，避免 restart 静默失败
    systemctl stop hysteria-server.service 2>/dev/null || true
    sleep 1
    # 等待端口释放（超时 10s）
    local _wait=0
    while ss -uln | grep -q ":${HY2_PORT}\b" && (( _wait < 10 )); do
        sleep 1
        (( _wait++ ))
    done

    local _hy2_started=0
    if systemctl start hysteria-server.service; then
        sleep 2
        systemctl is-active --quiet hysteria-server.service && _hy2_started=1
    fi
    if [[ "$_hy2_started" != "1" ]]; then
        if [[ -f /etc/hysteria/config.yaml.bak ]]; then
            cp -p /etc/hysteria/config.yaml.bak /etc/hysteria/config.yaml
            chown hysteria:hysteria /etc/hysteria/config.yaml 2>/dev/null || true
            chmod 600 /etc/hysteria/config.yaml
            systemctl start hysteria-server.service 2>/dev/null || true
            sleep 2
            if systemctl is-active --quiet hysteria-server.service; then
                log_error "新配置启动失败，已回滚到旧配置"
            else
                log_error "Hysteria2 启动失败（旧配置也无法启动）"
            fi
        else
            log_error "Hysteria2 启动失败（无旧配置可回滚）"
        fi
        journalctl -u hysteria-server.service --no-pager -n 20
        cp -p "$_hy2_state_snap" "$STATE_FILE" 2>/dev/null || true
        log_warn "已还原 Hysteria2 相关 state"
        rm -f "$_hy2_state_snap"
        return 1
    fi
    rm -f "$_hy2_state_snap"
    log_info "Hysteria2 服务已启动"

    # ── 16. 客户端信息 ────────────────────────────────────────
    local client_port_display="${HY2_PORT}"
    [[ "${portHoppingStatus}" == "true" ]] && client_port_display="${portHoppingStart}-${portHoppingEnd}"

    echo ""
    log_info "━━━ Hysteria2 客户端配置 ━━━"
    log_info "服务器：   ${HY2_DOMAIN}:${client_port_display}"
    log_info "密码：     ${HY2_PASS}"
    log_info "TLS SNI：  ${HY2_DOMAIN}"
    log_info "跳过证书验证：否"
    [[ "${congestion_mode}" == "brutal" ]] && log_info "模式：     Brutal (上行 ${upload}mbps / 下行 ${download}mbps)"
    [[ "${obfs_status}" == "true" ]] && log_info "混淆：     ${obfs_type}"
    [[ "${portHoppingStatus}" == "true" ]] && log_info "端口跳跃： ${portHoppingStart}-${portHoppingEnd}"

    # ECH config list（客户端 tls.ech / URI 的 ech 参数）
    # 官方：服务端启用 ECH 后仍接受不带 ECH 的客户端，所以客户端若没配这个值，
    # 会静默退回明文 SNI 连上——看起来正常、实际没有 ECH 保护。
    # ech.pem 里 ECH CONFIGS 块的 base64 正文（去掉 PEM 头尾并拼成一行）即 config list。
    local ech_cfg="" ech_cfg_encoded=""
    if [[ "${ech_enabled}" == "true" && -s /etc/hysteria/ech.pem ]]; then
        ech_cfg=$(sed -n '/-----BEGIN ECH CONFIGS-----/,/-----END ECH CONFIGS-----/p' /etc/hysteria/ech.pem \
            | grep -v -- '-----' | tr -d '\r\n ')
        if [[ -n "${ech_cfg}" ]]; then
            ech_cfg_encoded=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${ech_cfg}" 2>/dev/null || echo "${ech_cfg}")
            log_info "ECH：      外层 SNI ${ech_public:-未记录}；客户端 tls.sni 填 ${HY2_DOMAIN}，tls.ech 填："
            log_info "           ${ech_cfg}"
        else
            log_warn "ECH 已启用但未能从 /etc/hysteria/ech.pem 提取 config list；"
            log_warn "  可在服务端日志里取：journalctl -u hysteria-server.service | grep 'ECH enabled'"
        fi
    fi

    # 端口跳跃间隔是客户端配置，服务端不使用 —— 输出可直接粘贴的 transport 片段
    if [[ "${portHoppingStatus}" == "true" ]]; then
        log_info "客户端 transport 片段（跳跃间隔仅客户端生效）:"
        echo "    transport:"
        echo "      type: udp"
        echo "      udp:"
        if [[ "${portHoppingIntervalMode}" == "random" ]]; then
            echo "        minHopInterval: ${portHoppingMinHopInterval}"
            echo "        maxHopInterval: ${portHoppingMaxHopInterval}"
        else
            echo "        hopInterval: ${portHoppingHopInterval}"
        fi
    fi

    # 生成链接
    local hy2_pass_encoded obfs_pass_encoded
    hy2_pass_encoded=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$HY2_PASS" 2>/dev/null || echo "${HY2_PASS}")
    obfs_pass_encoded=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$obfs_pass" 2>/dev/null || echo "${obfs_pass}")

    local hy2_url_extra="sni=${HY2_DOMAIN}&insecure=0"
    [[ "${portHoppingStatus}" == "true" ]] && hy2_url_extra+="&mport=${portHoppingStart}-${portHoppingEnd}"
    [[ "${obfs_status}" == "true" ]] && hy2_url_extra+="&obfs=${obfs_type}&obfs-password=${obfs_pass_encoded}"
    if [[ "${obfs_type}" == "gecko" ]]; then
        [[ -n "${gecko_min:-}" ]] && hy2_url_extra+="&minPacketSize=${gecko_min}"
        [[ -n "${gecko_max:-}" ]] && hy2_url_extra+="&maxPacketSize=${gecko_max}"
    fi
    [[ -n "${ech_cfg_encoded}" ]] && hy2_url_extra+="&ech=${ech_cfg_encoded}"
    [[ "${congestion_mode}" == "brutal" && -n "${upload:-}" ]] && hy2_url_extra+="&up=${upload}"
    [[ "${congestion_mode}" == "brutal" && -n "${download:-}" ]] && hy2_url_extra+="&down=${download}"

    # 端口用实际监听端口 HY2_PORT（旧版写死 443，非 443 端口时链接直接失效）
    log_info "链接：     hysteria2://${hy2_pass_encoded}@${HY2_DOMAIN}:${HY2_PORT}?${hy2_url_extra}#Hysteria2"
    echo ""

    # ── 17. 跳跃段变化时刷新防火墙（清理旧段的放行规则） ──
    # firewall.sh 的 filter 规则按 state 里的段生成，Hy2 改段不会自动同步；
    # 这里段变了就无交互重生成一次防火墙配置。刷新会 flush ruleset，
    # hysteria / crowdsec bouncer 由 firewall_refresh_from_state 负责重启重建
    # （会多重启一次 Hy2，用户已确认没问题）。
    local _new_ph_start _new_ph_end
    _new_ph_start=$(get_state "HYSTERIA2_PH_START" "")
    _new_ph_end=$(get_state "HYSTERIA2_PH_END" "")
    if [[ "${_old_ph_start}-${_old_ph_end}" != "${_new_ph_start}-${_new_ph_end}" ]]; then
        if [[ "$(get_state "CONF_FIREWALL" "")" == "1" ]]; then
            log_step "端口跳跃段已变化（${_old_ph_start:-无}-${_old_ph_end:-无} → ${_new_ph_start:-无}-${_new_ph_end:-无}），刷新防火墙配置..."
            declare -F firewall_refresh_from_state >/dev/null 2>&1 \
                || { declare -F load_module >/dev/null 2>&1 && load_module firewall >/dev/null 2>&1 || true; }
            if declare -F firewall_refresh_from_state >/dev/null 2>&1; then
                firewall_refresh_from_state || log_warn "防火墙刷新失败，请手动重跑「安全加固 → nftables 防火墙」更新跳跃段"
            else
                log_warn "未找到防火墙刷新函数，请手动重跑「安全加固 → nftables 防火墙」更新跳跃段"
            fi
        else
            log_info "端口跳跃段已变化，但防火墙未配置过，跳过刷新"
        fi
    fi
}

# ── 模块入口 ─────────────────────────────────────────────────

# 只更换伪装代理目标（其它配置不变）：选新 URL，改 masquerade 段，重启服务。
# proxy URL 不在客户端链接里，所以不用重生成订阅。
# 改完后 nginx 也要重建（Hy2 域站点反代同一目标），调用方负责刷新 nginx。
change_hysteria2_proxy() {
    local _cfg="/etc/hysteria/config.yaml"
    if [[ ! -s "${_cfg}" ]] || ! command -v hysteria &>/dev/null; then
        log_warn "Hysteria2 未安装或配置不存在，请先完成「协议服务 → Hysteria2 → 安装/配置」"
        return 1
    fi
    local _cur_url
    _cur_url="$(python3 -c "import yaml; c=yaml.safe_load(open('$_cfg')) or {}; m=c.get('masquerade') or {}; print((m.get('proxy') or {}).get('url','') if m.get('type')=='proxy' else '')" 2>/dev/null)"
    if [[ -n "${_cur_url}" ]]; then
        log_info "当前伪装代理: ${_cur_url}"
    else
        log_info "当前伪装类型不是 proxy，将改为 proxy 并设置目标"
    fi
    _hy2_pick_proxy
    local _new_url="${_hy2_proxy_url}"
    python3 - "${_cfg}" "${_new_url}" << 'PYEOF'
import sys, yaml
path, new_url = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    cfg = yaml.safe_load(f) or {}
msq = cfg.get("masquerade") or {}
xfwd = None
if isinstance(msq.get("proxy"), dict):
    xfwd = msq["proxy"].get("xForwarded")
proxy = {"url": new_url, "rewriteHost": True}
if xfwd is True:
    proxy["xForwarded"] = True
cfg["masquerade"] = {"type": "proxy", "proxy": proxy}
with open(path, "w", encoding="utf-8") as f:
    yaml.safe_dump(cfg, f, sort_keys=False, allow_unicode=True, default_flow_style=False)
PYEOF
    if [[ "$?" -ne 0 ]]; then
        log_error "更新配置失败"
        return 1
    fi
    save_state "HYSTERIA2_MASQ_PROXY" "${_new_url}"
    log_info "伪装代理已改为: ${_new_url}"
    systemctl restart hysteria-server.service
    sleep 2
    if systemctl is-active --quiet hysteria-server.service; then
        log_info "Hysteria2 服务已重启，伪装代理生效"
    else
        log_error "Hysteria2 服务启动失败，请检查配置"
        return 1
    fi
}

run_hysteria2() {
    log_step "========== Hysteria2 安装 =========="
    install_hysteria2
    configure_hysteria2 || return 1
    log_info "========== Hysteria2 安装 & 配置完成 =========="
}