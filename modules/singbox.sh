#!/usr/bin/env bash
# ============================================================
# modules/singbox.sh
# Sing-Box 安装 + AnyTLS 配置生成
# warp 出站：内嵌 wireguard（由 warp.sh 提供凭证），不依赖本地 SOCKS5
# ============================================================

# ── 安装 Sing-Box（官方仓库）────────────────────────────────
install_singbox() {
    log_step "安装 Sing-Box（官方仓库）..."
    log_info "检测到系统: $OS_NAME"

    case "$OS_ID" in
        ubuntu|debian)
            log_step "使用 apt 仓库安装..."

            mkdir -p /etc/apt/keyrings
            curl -fsSL https://sing-box.app/gpg.key \
                -o /etc/apt/keyrings/sagernet.asc
            chmod a+r /etc/apt/keyrings/sagernet.asc

            local apt_ver apt_major
            apt_ver=$(apt-get --version 2>&1 | grep -oP '[\d.]+' | head -1)
            apt_major=$(echo "$apt_ver" | cut -d. -f1)

            if [[ "$apt_major" -ge 2 ]] || \
               [[ "$apt_major" -eq 1 && $(echo "$apt_ver" | cut -d. -f2) -ge 6 ]]; then
                cat > /etc/apt/sources.list.d/sagernet.sources << REPO
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
REPO
            else
                echo "deb [signed-by=/etc/apt/keyrings/sagernet.asc] \
https://deb.sagernet.org/ * *" \
                    > /etc/apt/sources.list.d/sagernet.list
            fi

            apt-get update -y >/dev/null 2>&1
            local _apt_out
            _apt_out=$(apt-get install -y sing-box 2>&1) || { echo "$_apt_out" | tail -20; }
            ;;

        centos|rhel|rocky|almalinux|fedora)
            log_step "使用 dnf 仓库安装..."

            dnf config-manager addrepo \
                --from-repofile=https://sing-box.app/sing-box.repo \
                2>/dev/null || {
                curl -fsSL https://sing-box.app/sing-box.repo \
                    -o /etc/yum.repos.d/sing-box.repo
            }

            local _dnf_out
            _dnf_out=$(dnf install -y sing-box 2>&1) || { echo "$_dnf_out" | tail -20; }
            ;;

        *)
            log_error "不支持的系统: $OS_NAME"
            exit 1
            ;;
    esac

    if ! command -v sing-box &>/dev/null; then
        log_error "Sing-Box 安装失败"
        exit 1
    fi

    local sb_ver
    sb_ver=$(sing-box version 2>&1 | grep -oP '[\d.]+' | head -1)
    log_info "Sing-Box 安装成功: v${sb_ver}"

    mkdir -p /etc/sing-box /var/lib/sing-box
    chmod 755 /var/lib/sing-box
}

# ── 生成 AnyTLS 密码 ─────────────────────────────────────────
generate_singbox_params() {
    log_step "生成 Sing-Box 参数..."

    local saved_password
    saved_password=$(get_state "SINGBOX_PASSWORD" "")

    if [[ -n "${saved_password}" ]]; then
        SINGBOX_PASSWORD="${saved_password}"
        log_info "复用已有 AnyTLS 密码"
    else
        SINGBOX_PASSWORD=$(openssl rand -base64 24 | tr -d '=+/' | cut -c1-20)
        SINGBOX_PASSWORD="${SINGBOX_PASSWORD}-$(openssl rand -hex 4)"
        log_info "生成新 AnyTLS 密码"
    fi
    save_state "SINGBOX_PASSWORD" "${SINGBOX_PASSWORD}"

}

# ── 收集 AnyTLS 参数 ─────────────────────────────────────────
collect_singbox_params() {
    echo ""
    log_step "配置 AnyTLS 参数"
    echo ""

    if [[ -z "${ANYTLS_DOMAIN:-}" ]]; then
        log_error "AnyTLS 域名未配置，请先执行「域名与证书 → 申请证书/配置表」添加域名并分配协议"
        exit 1
    fi
    log_info "AnyTLS 域名: ${ANYTLS_DOMAIN}"

    local root_domain
    root_domain=$(echo "$ANYTLS_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')

    local _cert_state
    _cert_state=$(get_state "CERT_PATH_${root_domain//./_}" "")
    if [[ -n "$_cert_state" && -f "${_cert_state}/fullchain.pem" ]]; then
        SINGBOX_CERT="${_cert_state}/fullchain.pem"
        SINGBOX_KEY="${_cert_state}/privkey.pem"
    elif [[ -f "/etc/letsencrypt/live/${ANYTLS_DOMAIN}/fullchain.pem" ]]; then
        SINGBOX_CERT="/etc/letsencrypt/live/${ANYTLS_DOMAIN}/fullchain.pem"
        SINGBOX_KEY="/etc/letsencrypt/live/${ANYTLS_DOMAIN}/privkey.pem"
    elif [[ -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
        SINGBOX_CERT="/etc/letsencrypt/live/${root_domain}/fullchain.pem"
        SINGBOX_KEY="/etc/letsencrypt/live/${root_domain}/privkey.pem"
    else
        log_warn "未找到证书，请手动指定"
        read -rp "证书路径 fullchain.pem: " SINGBOX_CERT
        read -rp "私钥路径 privkey.pem:   " SINGBOX_KEY
    fi

    if [[ -f "$SINGBOX_CERT" ]] && ! openssl x509 -in "$SINGBOX_CERT" -noout -checkhost "$ANYTLS_DOMAIN" >/dev/null 2>&1; then
        log_error "证书不覆盖 AnyTLS 域名: ${SINGBOX_CERT}"
        log_error "证书实际覆盖: $(openssl x509 -in "$SINGBOX_CERT" -noout -ext subjectAltName 2>/dev/null | tail -1 | sed 's/^ *//')"
        return 1
    fi
    log_info "证书路径: ${SINGBOX_CERT}"
}

# ── 构建 wireguard endpoint JSON（供 generate_singbox_config 调用）─
# sing-box 新版 wireguard 放在顶层 "endpoints" 数组，不在 "outbounds" 里
# 格式参考：endpoints[].type=wireguard, address[], peers[]{address,port,public_key,reserved,allowed_ips}
_build_warp_endpoint_json_sb() {
    if [[ -z "${WGCF_PRIVATE_KEY:-}" ]]; then
        log_error "WGCF_* 凭证未设置，请确认 run_warp() 已在 run_singbox() 前执行"
        exit 1
    fi

    # 将逗号分隔的 Address 转换为 JSON 数组
    local addr_json=""
    IFS=',' read -ra addr_arr <<< "${WGCF_ADDRESS}"
    for addr in "${addr_arr[@]}"; do
        addr=$(echo "${addr}" | tr -d ' ')
        addr_json+="\"${addr}\","
    done
    addr_json="${addr_json%,}"

    cat << WGJSON
    {
      "type":        "wireguard",
      "tag":         "warp",
      "address":     [${addr_json}],
      "private_key": "${WGCF_PRIVATE_KEY}",
      "peers": [
        {
          "address":     "${WGCF_ENDPOINT_HOST}",
          "port":        ${WGCF_ENDPOINT_PORT},
          "public_key":  "${WGCF_PEER_PUBKEY}",
          "reserved":    [0, 0, 0],
          "allowed_ips": ["::/0", "0.0.0.0/0"]
        }
      ],
      "mtu": 1280
    }
WGJSON
}

# ── 生成 config.json ─────────────────────────────────────────
generate_singbox_config() {
    log_step "生成 Sing-Box 配置文件..."

    local warp_endpoint dns_strategy
    warp_endpoint=$(_build_warp_endpoint_json_sb) || return 1

    # ── 屏蔽域名（PT 站等）──────────────────────────────────────
    # 三处同源：modules/xray.sh / 本文件 / modules/hysteria2.sh —— 改要一起改。
    # 服务端兜底：客户端路由指对了它永不触发；指错了这几个站直接被拒（不是改走直连）。
    # domain_suffix 匹配该域及其子域。排在 geosite-cn 之前，避免将来这几个域
    # 进 cn 分类后被 warp 规则先截走。
    local blocked_domains_rule='      {
        "domain_suffix": [
          "btschool.club",
          "pthome.org",
          "tjupt.org",
          "m-team.cc",
          "nanyangpt.com"
        ],
        "action": "reject"
      },'
    # geosite-cn 误杀例外：共享列表见 install.sh GEOSITE_CN_EXCEPTION_DOMAINS。
    # 例外走 direct（路由）/ local_recursive（DNS），排在 geosite-cn→warp 之前。
    local -a _geosite_cn_exceptions=()
    if declare -p GEOSITE_CN_EXCEPTION_DOMAINS >/dev/null 2>&1; then
        _geosite_cn_exceptions=("${GEOSITE_CN_EXCEPTION_DOMAINS[@]}")
    else
        _geosite_cn_exceptions=(gstatic.com googleapis.com gvt2.com)
    fi
    local _exc_json="" _exc_domain
    for _exc_domain in "${_geosite_cn_exceptions[@]}"; do
        [[ -n "$_exc_json" ]] && _exc_json+=","
        _exc_json+="\"${_exc_domain}\""
    done
    local geosite_cn_exception_rule='      {
        "domain_suffix": ['"${_exc_json}"'],
        "outbound": "direct"
      },'
    local geosite_cn_exception_dns_rule='      {
        "domain_suffix": ['"${_exc_json}"'],
        "server": "local_recursive"
      },'
    if is_ipv6_preferred 2>/dev/null; then
        dns_strategy="prefer_ipv6"
    else
        dns_strategy="prefer_ipv4"
    fi

    local _tmp_dir; _tmp_dir=$(mktemp -d)
    cat > "${_tmp_dir}/config.json" << CONF
{
  "log": {
    "level":     "warn",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag":         "warp-dns",
        "type":        "udp",
        "server":      "1.1.1.1",
        "server_port": 53,
        "detour":      "warp"
      },
      {
        "tag":  "local_recursive",
        "type": "local"
      }
    ],
    "rules": [
${geosite_cn_exception_dns_rule}
      {
        "rule_set": ["geosite-cn"],
        "server":   "warp-dns"
      }
    ],
    "final":           "local_recursive",
    "strategy":        "${dns_strategy}",

    "reverse_mapping": true
  },
  "inbounds": [
    {
      "type":        "anytls",
      "tag":         "anytls-in",
      "listen":      "127.0.0.1",
      "listen_port": 8330,
      "users": [
        {
          "password": "${SINGBOX_PASSWORD}"
        }
      ],
      "padding_scheme": [
        "stop=8",
        "0=100-300",
        "1=300-600",
        "2=600-1200",
        "3=200-500,c",
        "4=400-900",
        "5=100-400,600-1000,c",
        "6=200-600,800-1400",
        "7=300-800,1000-1600,c"
      ],
      "tls": {
        "enabled":          true,
        "server_name":      "${ANYTLS_DOMAIN}",
        "certificate_path": "${SINGBOX_CERT}",
        "key_path":         "${SINGBOX_KEY}",
        "alpn":             ["h2", "http/1.1"],
        "min_version":      "1.3",
        "max_version":      "1.3"
      }
    }
  ],
  "endpoints": [
    ${warp_endpoint}
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag":  "direct"
    },
    {
      "type": "block",
      "tag":  "block"
    }
  ],
  "route": {
    "auto_detect_interface":  true,
    "default_domain_resolver": "local_recursive",
    "rule_set": [
      {
        "tag":             "geosite-cn",
        "type":            "remote",
        "format":          "binary",
        "url":             "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/cn.srs",
        "update_interval": "1d"
      },
      {
        "tag":             "geoip-cn",
        "type":            "remote",
        "format":          "binary",
        "url":             "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/cn.srs",
        "update_interval": "1d"
      }
    ],
    "rules": [
      {
        "action":  "sniff",
        "sniffer": ["dns", "http", "tls", "quic"],
        "timeout": "300ms"
      },
      {
        "protocol": "dns",
        "action":   "hijack-dns"
      },
      {
        "ip_is_private": true,
        "action":        "reject"
      },
${blocked_domains_rule}
${geosite_cn_exception_rule}
      {
        "rule_set": ["geosite-cn"],
        "outbound": "warp"
      },
      {
        "rule_set": ["geoip-cn"],
        "outbound": "warp"
      }
    ],
    "final": "direct"
  },
  "experimental": {
    "cache_file": {
      "enabled":     true,
      "path":        "/var/lib/sing-box/cache.db",
      "store_fakeip": false
    }
  }
}
CONF

    if command -v sing-box >/dev/null 2>&1 && ! sing-box check -c "${_tmp_dir}/config.json" >/dev/null 2>&1; then
        log_error "Sing-Box 临时配置校验失败，拒绝生效（旧配置未动）"
        sing-box check -c "${_tmp_dir}/config.json" || true
        rm -rf "$_tmp_dir"
        return 1
    fi
    mkdir -p /etc/sing-box
    if [[ -f /etc/sing-box/config.json ]]; then
        cp -a /etc/sing-box/config.json /etc/sing-box/config.json.bak
        chmod --reference=/etc/sing-box/config.json "${_tmp_dir}/config.json" 2>/dev/null || true
        chown --reference=/etc/sing-box/config.json "${_tmp_dir}/config.json" 2>/dev/null || true
    fi
    mv "${_tmp_dir}/config.json" /etc/sing-box/config.json
    rm -rf "$_tmp_dir"

    log_info "Sing-Box 配置文件生成完成"
}

# ── 启动 Sing-Box ────────────────────────────────────────────
start_singbox() {
    log_step "启动 Sing-Box 服务..."

    if ! sing-box check -c /etc/sing-box/config.json; then
        log_error "Sing-Box 配置验证失败"
        exit 1
    fi

    systemctl enable sing-box
    systemctl restart sing-box

    sleep 2
    if systemctl is-active --quiet sing-box; then
        log_info "Sing-Box 服务启动成功"
    elif [[ -f /etc/sing-box/config.json.bak ]]; then
        log_warn "Sing-Box 启动失败，还原备份配置重试..."
        cp -a /etc/sing-box/config.json.bak /etc/sing-box/config.json
        systemctl restart sing-box
        sleep 2
        if systemctl is-active --quiet sing-box; then
            log_warn "已还原旧配置并启动成功（新配置未生效，请检查）"
            return 1
        fi
        log_error "还原旧配置后仍启动失败，查看日志："
        journalctl -u sing-box -n 20 --no-pager
        exit 1
    else
        log_error "Sing-Box 服务启动失败，查看日志："
        log_warn "如果是首次安装，可能是无法访问 GitHub 下载 rule_set"
        journalctl -u sing-box -n 20 --no-pager
        exit 1
    fi
}

# ── 模块入口 ─────────────────────────────────────────────────
run_singbox() {
    log_step "========== Sing-Box 安装配置 =========="
    install_singbox || return 1
    generate_singbox_params
    collect_singbox_params || return 1
    generate_singbox_config || return 1
    start_singbox || return 1
    log_info "========== Sing-Box 安装配置完成 =========="
    echo ""
    log_info "关键参数（请保存）："
    echo "  AnyTLS 域名:  ${ANYTLS_DOMAIN}"
    echo "  AnyTLS 密码:  ${SINGBOX_PASSWORD}"
    echo "  监听端口:     8330 (nginx → 127.0.0.1:8330)"

    local anytls_pass_encoded
    anytls_pass_encoded=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$SINGBOX_PASSWORD" 2>/dev/null || echo "${SINGBOX_PASSWORD}")
    log_info "链接：     anytls://${anytls_pass_encoded}@${ANYTLS_DOMAIN}:443?security=tls&sni=${ANYTLS_DOMAIN}&alpn=h2&insecure=0#AnyTLS-${ANYTLS_DOMAIN}"
}