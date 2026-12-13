#!/usr/bin/env bash
# ============================================================
# modules/uninstall.sh
# Cleanup / uninstall helpers for xray-nginx-deploy
# ============================================================

remove_path_if_exists() {
    local target="$1"
    case "$target" in
        ""|/|*/|/var/www|/etc|/usr|/var|/usr/local|/home|/root)
            log_error "拒绝删除危险路径: '${target}'"
            return 1 ;;
    esac
    if [[ -e "$target" || -L "$target" ]]; then
        rm -rf "$target"
        log_info "已删除: $target"
    fi
}

remove_crontab_entry() {
    local pattern="$1"
    local current
    current=$(crontab -l 2>/dev/null || true)
    if [[ -n "$current" ]] && grep -Fq "$pattern" <<< "$current"; then
        printf '%s\n' "$current" | grep -Fv "$pattern" | crontab -
        log_info "已移除 crontab 项: $pattern"
    fi
}

remove_package_if_possible() {
    local pkg="$1"
    load_os_info

    # 按包管理器分派，不依赖 OS_ID 字面量：amzn/ol 等 ID_LIKE 衍生系统也命中
    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        apt-get purge -y "$pkg" >/dev/null 2>&1 || \
        apt-get remove -y "$pkg" >/dev/null 2>&1 || true
    else
        dnf remove -y "$pkg" >/dev/null 2>&1 || \
        yum remove -y "$pkg" >/dev/null 2>&1 || true
    fi
}

get_saved_root_domains() {
    local domain root
    local -A seen=()

    restore_domain_arrays

    local _registry_domains=""
    _registry_domains=$(get_state "DOMAIN_REGISTRY" "" 2>/dev/null | tr ',;' '  ')
    for domain in \
        "${XHTTP_DOMAIN:-}" \
        "${GRPC_DOMAIN:-}" \
        "${REALITY_DOMAIN:-}" \
        "${XHTTP_REALITY_DOMAIN:-}" \
        "${ANYTLS_DOMAIN:-}" \
        "${HYSTERIA2_DOMAIN:-}" \
        "${NAIVE_DOMAIN:-}" \
        $_registry_domains \
        "${ALL_DOMAINS[@]:-}"; do
        [[ -n "$domain" ]] || continue
        root=$(echo "$domain" | awk -F. 'NF >= 2 {print $(NF-1)"."$NF}')
        [[ -n "$root" ]] || continue
        if [[ -z "${seen[$root]:-}" ]]; then
            echo "$root"
            seen["$root"]=1
        fi
    done
}

reset_system_state() {
    save_state "OS_ID" ""
    save_state "OS_NAME" ""
    save_state "PKG_MANAGER" ""
    save_state "BBR_VERSION" ""
    save_state "HW_CPU_CORES" ""
    save_state "HW_MEM_GB" ""
    save_state "HW_BANDWIDTH" ""
    save_state "HW_DUAL_STACK" ""
    save_state "HW_DISK_TYPE" ""
    save_state "XRAY_PADDING" ""
    save_state "INST_SYSTEM" "0"
}

reset_unbound_state() {
    save_state "UNBOUND_SERVICE_NAME" ""
    save_state "INST_UNBOUND" "0"
}

reset_nginx_state() {
    save_state "INST_NGINX" "0"
    save_state "CONF_NGINX" "0"
}

reset_mosdns_state() {
    save_state "INST_MOSDNS" "0"
    # DoH 入口的域名/路径随 mosdns-x 一起清掉：入口的后端就是它，留着 state
    # 会让「配置 Nginx」继续生成一个指向已卸载后端的 doh.conf（必然 502）。
    save_state "DOH_DOMAIN" ""
    save_state "DOH_PATH" ""
}

reset_cert_state() {
    # 二次确认（2026-10-02 规则 1 配套）：本函数清空**域名分配族**，清完即空。
    # 确认已在 cleanup_cert_module 做过（只确认一次）
    save_state "XHTTP_DOMAIN" ""
    save_state "GRPC_DOMAIN" ""
    save_state "REALITY_DOMAIN" ""
    save_state "XHTTP_REALITY_DOMAIN" ""
    save_state "ANYTLS_DOMAIN" ""
    save_state "ALL_DOMAINS" ""
    save_state "CDN_DOMAINS" ""
    save_state "DIRECT_DOMAINS" ""
    save_state "DOMAIN_REGISTRY" ""
    save_state "NAIVE_DOMAIN" ""
    save_state "HYSTERIA2_DOMAIN" ""
    # 权威主槽位一并清空——历史残留会随 rebuild/load_domain_state 自愈复活陈旧域
    save_state "DOMAIN_PRIMARY_XRAY_XHTTP"    ""
    save_state "DOMAIN_PRIMARY_XRAY_GRPC"     ""
    save_state "DOMAIN_PRIMARY_XRAY_REALITY"  ""
    save_state "DOMAIN_PRIMARY_XHTTP_REALITY" ""
    save_state "DOMAIN_PRIMARY_SINGBOX"       ""
    save_state "DOMAIN_PRIMARY_HYSTERIA2"     ""
    save_state "DOMAIN_PRIMARY_NAIVEPROXY"    ""
    save_state "DOMAIN_PRIMARY_XRAY_CDN"      ""
    save_state "DOMAIN_PRIMARY_XRAY_DIRECT"   ""
    # 清理动态域名注册条目
    if [[ -n "${STATE_FILE:-}" && -f "${STATE_FILE}" ]]; then
        sed -i '/^DOMAIN_MODE_/d' "${STATE_FILE}"
        sed -i '/^DOMAIN_PROTO_/d' "${STATE_FILE}"
        sed -i '/^CERT_PATH_/d' "${STATE_FILE}"
    fi
    save_state "INST_CERT" "0"
}

reset_xray_state() {
    save_state "XRAY_UUID" ""
    save_state "XRAY_PUBLIC_KEY" ""
    save_state "XRAY_PRIVATE_KEY" ""
    save_state "XHTTP_REALITY_PUBLIC_KEY" ""
    save_state "XHTTP_REALITY_PRIVATE_KEY" ""
    save_state "REALITY_DEST" ""
    save_state "REALITY_SNI" ""
    save_state "REALITY_SHORT_IDS" ""
    save_state "VLESS_ENC_SEED" ""
    save_state "VLESS_ENC_CLIENT" ""
    save_state "REALITY_SPIDER_X" ""
    save_state "XHTTP_REALITY_SNI" ""
    save_state "INST_XRAY" "0"
    save_state "CONF_XRAY" "0"
}

reset_singbox_state() {
    save_state "SINGBOX_PASSWORD" ""
    save_state "INST_SINGBOX" "0"
    save_state "CONF_SINGBOX" "0"
}

reset_hysteria2_state() {
    save_state "INST_HYSTERIA2" "0"
}

reset_naive_state() {
    save_state "INST_NAIVE" "0"
    save_state "NAIVE_USER" ""
    save_state "NAIVE_PASS" ""
    save_state "NAIVE_PROBE_LINK" ""
    save_state "NAIVE_PREBUILT_TAG" ""
}

reset_warp_state() {
    save_state "INST_WARP" "0"
    save_state "CONF_WARP" "0"
    local _k
    for _k in WGCF_PRIVATE_KEY WGCF_PEER_PUBKEY WGCF_ADDRESS WGCF_ENDPOINT WGCF_ENDPOINT_HOST WGCF_ENDPOINT_PORT; do
        save_state "$_k" ""
    done
}

reset_firewall_state() {
    save_state "CONF_FIREWALL" "0"
    save_state "FIREWALL_BACKEND" ""
    save_state "FIREWALL_NFT_CONFIG" ""
    save_state "FIREWALL_SSH_PORTS" ""
    save_state "FIREWALL_EXTRA_TCP" ""
    save_state "FIREWALL_EXTRA_UDP" ""
    save_state "FIREWALL_DUAL_STACK" ""
}

reset_crowdsec_state() {
    save_state "INST_CROWDSEC" "0"
    save_state "CONF_CROWDSEC" "0"
    save_state "CROWDSEC_BOUNCER_CONF" ""
    save_state "CROWDSEC_BOUNCER_IPV6" ""
    save_state "CROWDSEC_NGINX_ACQUIS" ""
}

restore_default_resolv_conf() {
    chattr -i /etc/resolv.conf 2>/dev/null || true

    if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved'; then
        systemctl enable --now systemd-resolved >/dev/null 2>&1 || true
        if [[ -e /run/systemd/resolve/resolv.conf ]]; then
            ln -sfn /run/systemd/resolve/resolv.conf /etc/resolv.conf
            log_info "已恢复 systemd-resolved 的 resolv.conf"
            return
        fi
    fi

    cat > /etc/resolv.conf << 'RESOLV'
nameserver 1.1.1.1
nameserver 8.8.8.8
options ndots:1 timeout:2 attempts:2
RESOLV
    log_info "已恢复默认 resolv.conf"
}

cleanup_system_module() {
    log_step "清理 system 模块生成的优化配置..."

    remove_path_if_exists "/etc/systemd/system/xray.service.d"
    remove_path_if_exists "/etc/systemd/system/xray@.service.d"
    remove_path_if_exists "/etc/sysctl.d/98-xray-service-limits.conf"
    remove_path_if_exists "/etc/sysctl.d/99-xray-optimize.conf"
    remove_path_if_exists "/etc/security/limits.d/99-xray.conf"
    remove_path_if_exists "/etc/systemd/system.conf.d/99-xray.conf"
    remove_path_if_exists "/etc/modules-load.d/nf_conntrack.conf"
    remove_path_if_exists "/etc/modules-load.d/tcp_bbr.conf"

    sysctl --system >/dev/null 2>&1 || true
    systemctl daemon-reexec >/dev/null 2>&1 || true

    reset_system_state
    log_info "system 模块清理完成"
}

cleanup_unbound_module() {
    log_step "清理 Unbound..."

    local conf_dir service_name
    load_os_info

    systemctl disable --now unbound >/dev/null 2>&1 || true

    service_name=$(get_state "UNBOUND_SERVICE_NAME")
    if [[ -n "$service_name" ]]; then
        case "$OS_ID" in
            ubuntu|debian) conf_dir="/etc/unbound/unbound.conf.d" ;;
            *) conf_dir="/etc/unbound/conf.d" ;;
        esac
        remove_path_if_exists "${conf_dir}/${service_name}.conf"
    fi

    remove_path_if_exists "/etc/unbound/unbound.conf.d/local-recursive.conf"
    remove_path_if_exists "/etc/unbound/unbound.conf.d/root-auto-trust-anchor-file.conf"
    remove_path_if_exists "/etc/unbound/unbound.conf.d/remote-control.conf"
    remove_path_if_exists "/etc/unbound/conf.d/root-auto-trust-anchor-file.conf"
    remove_path_if_exists "/etc/unbound/conf.d/remote-control.conf"
    remove_path_if_exists "/usr/local/bin/update-root-hints.sh"
    remove_path_if_exists "/etc/cron.weekly/update-root-hints"
    remove_path_if_exists "/var/log/unbound-root-update.log"
    remove_path_if_exists "/var/lib/unbound/root.hints"
    remove_path_if_exists "/var/lib/unbound/root.key"
    remove_path_if_exists "/var/lib/unbound/root-hints-backup"
    remove_path_if_exists "/var/lib/unbound/root-update.timestamp"
    remove_crontab_entry "update-root-hints.sh"

    restore_default_resolv_conf
    remove_package_if_possible "unbound"

    reset_unbound_state
    log_info "Unbound 清理完成"
}

cleanup_nginx_module() {
    log_step "清理 Nginx..."

    local domain
    load_os_info
    restore_domain_arrays

    systemctl disable --now nginx >/dev/null 2>&1 || true

    remove_path_if_exists "/usr/local/bin/update_cf_ip.sh"
    remove_path_if_exists "/etc/cron.weekly/update_cf_ip"
    remove_path_if_exists "/var/backups/nginx"
    remove_crontab_entry "update_cf_ip.sh"

    remove_path_if_exists "/etc/nginx/cloudflare_real_ip.conf"
    remove_path_if_exists "/etc/nginx/ssl"
    remove_path_if_exists "/etc/nginx/conf.d/00-upstreams.conf"
    remove_path_if_exists "/etc/nginx/conf.d/fallback.conf"
    remove_path_if_exists "/etc/nginx/conf.d/servers.conf"
    remove_path_if_exists "/etc/nginx/nginx.conf"

    remove_path_if_exists "/var/log/nginx"
    remove_path_if_exists "/var/cache/nginx"
    remove_path_if_exists "/var/www/html"
    if [[ -f /etc/xray-deploy/managed-webroots.list ]]; then
        local _wr
        while IFS= read -r _wr; do
            [[ -n "$_wr" ]] || continue
            remove_path_if_exists "$_wr"
        done < /etc/xray-deploy/managed-webroots.list
        remove_path_if_exists "/etc/xray-deploy/managed-webroots.list"
    fi

    remove_package_if_possible "nginx"

    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        remove_path_if_exists "/etc/apt/sources.list.d/nginx.list"
        remove_path_if_exists "/etc/apt/preferences.d/99nginx"
        remove_path_if_exists "/usr/share/keyrings/nginx-archive-keyring.gpg"
    else
        remove_path_if_exists "/etc/yum.repos.d/nginx.repo"
    fi

    reset_nginx_state
    log_info "Nginx 清理完成"
}

cleanup_cert_module() {
    log_step "清理证书和 Cloudflare 配置..."

    # 二次确认（2026-10-02）：本项**真删**证书与 CF 凭证，不可恢复；
    # 且它会连带清空 state 里的域名分配族（reset_cert_state）。
    echo ""
    log_warn "本项将删除："
    log_warn "  · /etc/cloudflare（含 Cloudflare API 令牌）与 certbot 的 deploy hook"
    log_warn "  · Let's Encrypt 全部证书（certbot delete + live/archive/renewal）"
    log_warn "  · state 里的域名分配族（DOMAIN_REGISTRY / DOMAIN_MODE_* / DOMAIN_PROTO_* /"
    log_warn "    DOMAIN_PRIMARY_* / 7 个 *_DOMAIN / ALL|CDN|DIRECT_DOMAINS）"
    local _uc_ok
    read -rp "确认清理证书模块？输 yes 继续 [y/N]: " _uc_ok
    if [[ "$_uc_ok" != "yes" ]]; then
        log_info "已取消证书模块清理（未删除任何文件）"
        return 0
    fi

    local root_domain
    remove_path_if_exists "/etc/cloudflare"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/xray-deploy-reload.sh"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/xray-nginx-deploy-reload.sh"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/hysteria-cert.sh"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/naive-cert.sh"
    remove_path_if_exists "/etc/xray-deploy/certs"
    remove_crontab_entry "certbot renew --quiet"

    while IFS= read -r root_domain; do
        [[ -n "$root_domain" ]] || continue
        if command -v certbot >/dev/null 2>&1; then
            certbot delete --cert-name "$root_domain" --non-interactive \
                >/dev/null 2>&1 || true
        fi
        remove_path_if_exists "/etc/letsencrypt/live/${root_domain}"
        remove_path_if_exists "/etc/letsencrypt/archive/${root_domain}"
        remove_path_if_exists "/etc/letsencrypt/renewal/${root_domain}.conf"
    done < <(get_saved_root_domains)

    save_state "CONF_NGINX" "0"
    save_state "CONF_SINGBOX" "0"
    reset_cert_state
    log_info "证书模块清理完成"
    log_warn "域名分配已清空且**不会自动重建**（规则 1）：如需重新配置，请到「域名与证书 → 申请证书/配置表 → 配置域名表」跑一次配置表编辑器"
}

cleanup_xray_module() {
    log_step "清理 Xray..."

    systemctl disable --now xray >/dev/null 2>&1 || true
    systemctl disable --now xray@config >/dev/null 2>&1 || true

    remove_path_if_exists "/usr/local/etc/xray"
    remove_path_if_exists "/usr/local/share/xray"
    remove_path_if_exists "/var/log/xray"
    remove_path_if_exists "/usr/local/bin/xray"
    remove_path_if_exists "/usr/local/bin/xray-linux-64.zip"
    remove_path_if_exists "/etc/systemd/system/xray.service"
    remove_path_if_exists "/etc/systemd/system/xray@.service"
    remove_path_if_exists "/usr/bin/xray"

    systemctl daemon-reload >/dev/null 2>&1 || true

    reset_xray_state
    log_info "Xray 清理完成"
}

cleanup_singbox_module() {
    log_step "清理 Sing-Box..."

    load_os_info
    systemctl disable --now sing-box >/dev/null 2>&1 || true

    remove_path_if_exists "/etc/sing-box"
    remove_path_if_exists "/var/lib/sing-box"
    remove_package_if_possible "sing-box"

    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        remove_path_if_exists "/etc/apt/keyrings/sagernet.asc"
        remove_path_if_exists "/etc/apt/sources.list.d/sagernet.sources"
        remove_path_if_exists "/etc/apt/sources.list.d/sagernet.list"
    else
        remove_path_if_exists "/etc/yum.repos.d/sing-box.repo"
    fi

    reset_singbox_state
    log_info "Sing-Box 清理完成"
}

cleanup_hysteria2_module() {
    log_step "清理 Hysteria2..."

    systemctl disable --now hysteria-server.service >/dev/null 2>&1 || true

    local _s
    _s=$(curl -fsSL https://get.hy2.sh/) || { log_error "下载 Hysteria2 官方脚本失败"; return 1; }
    bash -c "$_s" @ --remove
    # 官方 --remove 只删二进制+systemd，不删配置目录（已核对官方脚本 perform_remove）
    remove_path_if_exists "/etc/hysteria"
    remove_path_if_exists "/etc/systemd/system/hysteria-server.service.d"
    remove_path_if_exists "/etc/sysctl.d/99-zz-hysteria.conf"
    remove_path_if_exists "/var/lib/hysteria"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/hysteria-cert.sh"
    systemctl daemon-reload >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true

    reset_hysteria2_state
    log_info "Hysteria2 清理完成"
}

cleanup_naive_module() {
    log_step "清理 NaiveProxy..."

    systemctl disable --now caddy-naive >/dev/null 2>&1 || true

    remove_path_if_exists "/usr/local/bin/caddy-naive"
    remove_path_if_exists "/etc/caddy-naive"
    remove_path_if_exists "/var/lib/caddy-naive"
    remove_path_if_exists "/etc/systemd/system/caddy-naive.service"
    remove_path_if_exists "/etc/letsencrypt/renewal-hooks/deploy/naive-cert.sh"
    # 删除专用用户（如存在）
    id -u caddy-naive &>/dev/null && userdel caddy-naive 2>/dev/null || true

    systemctl daemon-reload >/dev/null 2>&1 || true

    reset_naive_state
    log_info "NaiveProxy 清理完成"
}

cleanup_mosdns_module() {
    log_step "清理 mosdns-x..."

    systemctl disable --now mosdns >/dev/null 2>&1 || true

    remove_path_if_exists "/etc/systemd/system/mosdns.service"
    remove_path_if_exists "/usr/local/bin/mosdns"

    # /etc/mosdns 里可能躺着用户手工调过的 config.yaml 与它的 .bk.* 备份
    # （install 时我们刻意不覆盖）——整目录留着，只提示，不替他做决定。
    if [[ -d /etc/mosdns ]]; then
        log_warn "保留 /etc/mosdns（含可能手工调过的 config.yaml 与 .bk 备份）"
        log_warn "  确认不再需要后手工删除: rm -rf /etc/mosdns"
    fi

    systemctl daemon-reload >/dev/null 2>&1 || true

    # DoH 入口：两个文件都要删。
    #   · doh.conf          —— 独立落点的 8410 vhost + 限流 zone 定义；
    #                          generate_sni_map 要求它存在才写 443 路由。
    #   · doh_location.conf —— location 正文，独立落点由 8410 vhost include，
    #                          共用落点由 servers.conf 里那个协议的 vhost include。
    # state 一清，下次「配置 Nginx」就不会再往 servers.conf 注入 include。
    # 但 nginx.conf / servers.conf 里已经写下的那几行，要重跑「配置 Nginx」
    # 才会消失（servers.conf 里的 include 指向已删文件 → nginx -t 会直接报错，
    # 所以这里必须提示得明确些）。
    remove_path_if_exists "/etc/nginx/conf.d/doh.conf"
    # doh_location.conf 不删：写空注释文件保 include 有效
    if [[ -d /etc/nginx ]]; then
        echo "# mosdns-x 已卸载，DoH location 已清空" > /etc/nginx/doh_location.conf
    fi
    if command -v nginx >/dev/null 2>&1; then
        if nginx -t >/dev/null 2>&1; then
            systemctl reload nginx >/dev/null 2>&1 || true
        else
            log_error "nginx -t 失败，DoH 入口删除后配置有问题，请检查 nginx 配置"
            nginx -t || true
        fi
    fi
    if [[ -n "$(get_state 'DOH_DOMAIN' '')" ]]; then
        log_warn "DoH 入口已删除，但 nginx 现有配置里可能还留着它的路由/include"
        log_warn "  重跑一次「配置 Nginx」即可清掉（该域会回到协议自己/伪装站）"
        log_warn "  ⚠️ 在那之前 servers.conf 里若还 include 着刚删掉的 doh_location.conf，"
        log_warn "     nginx -t 会报 no such file —— 别慌，重跑「配置 Nginx」即好"
    fi

    reset_mosdns_state
    log_info "mosdns-x 清理完成"
}

cleanup_warp_module() {
    log_step "清理 WARP (wgcf)..."

    remove_path_if_exists "/usr/local/bin/wgcf"
    remove_path_if_exists "/etc/wgcf"
    reset_warp_state
    log_info "WARP 清理完成"
}

cleanup_crowdsec_module() {
    log_step "清理 CrowdSec..."

    systemctl disable --now crowdsec-firewall-bouncer >/dev/null 2>&1 || true
    systemctl disable --now crowdsec >/dev/null 2>&1 || true

    remove_package_if_possible "crowdsec-firewall-bouncer-nftables"
    remove_package_if_possible "crowdsec"

    # 移除 packagecloud 仓库与签名（与 modules/crowdsec.sh 写入路径对应）
    if [[ "${OS_ID:-}" =~ ^(ubuntu|debian)$ ]] || command -v apt-get >/dev/null 2>&1; then
        remove_path_if_exists "/etc/apt/sources.list.d/crowdsec_crowdsec.list"
        remove_path_if_exists "/etc/apt/trusted.gpg.d/crowdsec_crowdsec.gpg"
    else
        remove_path_if_exists "/etc/yum.repos.d/crowdsec_crowdsec.repo"
    fi

    remove_path_if_exists "/etc/crowdsec"
    remove_path_if_exists "/var/lib/crowdsec"
    remove_path_if_exists "/var/log/crowdsec"
    remove_path_if_exists "/var/log/crowdsec-firewall-bouncer"
    remove_path_if_exists "/run/crowdsec"

    reset_crowdsec_state
    log_info "CrowdSec 清理完成"
}

cleanup_firewall_module() {
    log_step "清理 nftables 防火墙..."

    local config
    config=$(get_state "FIREWALL_NFT_CONFIG" "")
    if [[ -z "$config" ]]; then
        # 未记 state 时按发行版惯例兜底（modules/firewall.sh 的路径）
        if command -v rpm >/dev/null 2>&1; then
            config="/etc/sysconfig/nftables.conf"
        else
            config="/etc/nftables.conf"
        fi
    fi

    systemctl disable --now nftables >/dev/null 2>&1 || true
    nft delete table inet filter >/dev/null 2>&1 || true
    nft delete table ip nat >/dev/null 2>&1 || true
    nft delete table ip6 nat >/dev/null 2>&1 || true

    remove_path_if_exists "$config"
    # 清理自动备份：config.bak.<ts>
    rm -f "${config}.bak."* 2>/dev/null || true

    remove_package_if_possible "nftables"

    reset_firewall_state
    log_info "nftables 防火墙清理完成"
    log_info "注：脚本安装时移除的 firewalld/ufw 不会自动恢复，需要请手动安装启用"
}

cleanup_all_modules() {
    cleanup_singbox_module
    cleanup_xray_module
    cleanup_nginx_module
    cleanup_cert_module
    cleanup_warp_module
    cleanup_crowdsec_module
    cleanup_firewall_module
    cleanup_unbound_module
    cleanup_system_module
    cleanup_hysteria2_module
    cleanup_naive_module
    cleanup_mosdns_module

    remove_path_if_exists "$STATE_FILE"
    rmdir "$STATE_DIR" 2>/dev/null || true
    log_info "全部模块清理完成"
    log_warn "state 已删除：域名分配**清完即空、不会自动重建**（规则 1）"
    log_warn "  如需重新配置，请到「域名与证书 → 申请证书/配置表 → 配置域名表」跑一次配置表编辑器（表文件在 ${STATE_DIR:-/etc/xray-deploy}/.config.tsv）"
}
