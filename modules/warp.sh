#!/usr/bin/env bash
# ============================================================
# modules/warp.sh
# 用 wgcf 获取 WARP WireGuard 凭证
# Xray / Sing-Box 内嵌 wireguard 出站，不再启动独立代理进程
# ============================================================

WGCF_DIR="/etc/wgcf"
WGCF_PROFILE="${WGCF_DIR}/wgcf-profile.conf"

# ── 清理旧版 cloudflare-warp ─────────────────────────────────
cleanup_old_warp() {
    if ! command -v warp-cli &>/dev/null && \
       ! systemctl list-unit-files warp-svc.service &>/dev/null 2>&1; then
        log_info "未检测到旧版 Cloudflare WARP，跳过清理"
        return
    fi

    log_step "清理旧版 Cloudflare WARP 客户端..."

    warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
    systemctl stop    warp-svc >/dev/null 2>&1 || true
    systemctl disable warp-svc >/dev/null 2>&1 || true

    # 按包管理器分派，不依赖 OS_ID 字面量：fedora/amzn/ol 等 RHEL 系
    # ID_LIKE 衍生系统也能命中 rpm 清理，避免漏分支。
    if command -v apt-get >/dev/null 2>&1; then
        apt-get remove -y --purge cloudflare-warp >/dev/null 2>&1 || true
        apt-get autoremove -y >/dev/null 2>&1 || true
        rm -f /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
        rm -f /etc/apt/sources.list.d/cloudflare-client.list
    else
        if command -v dnf &>/dev/null; then
            dnf remove -y cloudflare-warp >/dev/null 2>&1 || true
        else
            yum remove -y cloudflare-warp >/dev/null 2>&1 || true
        fi
        rm -f /etc/yum.repos.d/cloudflare-warp.repo
    fi

    rm -rf /var/lib/cloudflare-warp
    rm -f  /usr/bin/warp-cli /usr/bin/warp-taskbar

    log_info "旧版 Cloudflare WARP 清理完成"
}

# ── 安装 wgcf ────────────────────────────────────────────────
install_wgcf() {
    if command -v wgcf &>/dev/null; then
        log_info "wgcf 已安装，跳过下载"
        return
    fi

    log_step "下载 wgcf 最新版本..."

    # wgcf 官方 release 按架构分发型裸二进制（linux_amd64/arm64/armv5-7/386/s390x）。
    # 此前硬编码 linux_amd64：ARM 等架构会装到 x86 版或匹配为空而失败。
    local arch wgcf_arch download_url
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)            wgcf_arch="linux_amd64" ;;
        aarch64|arm64)           wgcf_arch="linux_arm64" ;;
        armv7l|armv7)            wgcf_arch="linux_armv7" ;;
        armv6l|armv6)            wgcf_arch="linux_armv6" ;;
        armv5tel|armv5te|armv5l) wgcf_arch="linux_armv5" ;;
        i686|i386|x86)           wgcf_arch="linux_386" ;;
        s390x)                   wgcf_arch="linux_s390x" ;;
        *)
            log_error "不支持的架构: ${arch}（wgcf 无对应 Linux 二进制）"
            exit 1
            ;;
    esac

    download_url=$(curl -fsSL \
        https://api.github.com/repos/ViRb3/wgcf/releases/latest \
        | grep browser_download_url \
        | cut -d '"' -f 4 \
        | grep "${wgcf_arch}$")

    if [[ -z "${download_url}" ]]; then
        log_error "无法获取 wgcf(${wgcf_arch}) 下载地址，请检查网络或 GitHub API 限速"
        exit 1
    fi

    # 下载到临时文件并用同 release 的 checksums.txt 校验 sha256 后再安装
    local _tmp_wgcf _checksums_url _expected _actual
    _tmp_wgcf=$(mktemp)
    _checksums_url="${download_url%/*}/checksums.txt"
    curl -fsSL "${download_url}" -o "${_tmp_wgcf}"
    _expected=$(curl -fsSL "${_checksums_url}" | awk -v f="${download_url##*/}" '$2 == f {print $1}')
    _actual=$(sha256sum "${_tmp_wgcf}" | awk '{print $1}')
    if [[ -z "${_expected}" || "${_expected}" != "${_actual}" ]]; then
        log_error "wgcf sha256 校验失败（期望 ${_expected:-无}，实际 ${_actual}），已中止安装"
        rm -f "${_tmp_wgcf}"
        exit 1
    fi
    log_info "wgcf sha256 校验通过"
    install -m 755 "${_tmp_wgcf}" /usr/local/bin/wgcf
    rm -f "${_tmp_wgcf}"

    if ! command -v wgcf &>/dev/null; then
        log_error "wgcf 安装失败"
        exit 1
    fi

    log_info "wgcf 安装成功: $(wgcf --version 2>&1 | head -1)"
}

# ── 注册并生成 WireGuard 配置 ────────────────────────────────
generate_wgcf_profile() {
    # profile 文件已存在就直接复用，无需重新注册
    if [[ -f "${WGCF_PROFILE}" ]]; then
        log_info "检测到已有 wgcf-profile.conf，跳过注册"
        return
    fi

    log_step "注册 WARP 账号并生成 WireGuard 配置..."

    mkdir -p "${WGCF_DIR}"
    chmod 700 "${WGCF_DIR}"
    pushd "${WGCF_DIR}" >/dev/null || { log_error "无法进入 ${WGCF_DIR}"; return 1; }

    wgcf register --accept-tos
    wgcf generate

    popd >/dev/null || return 1

    chmod 600 "${WGCF_DIR}/wgcf-account.toml" 2>/dev/null || true
    chmod 600 "${WGCF_PROFILE}"               2>/dev/null || true

    if [[ ! -f "${WGCF_PROFILE}" ]]; then
        log_error "wgcf-profile.conf 未生成，注册可能失败"
        exit 1
    fi

    log_info "wgcf-profile.conf 生成完成"
}

# ── 解析凭证到全局变量 ───────────────────────────────────────
parse_wgcf_credentials() {
    log_step "解析 wgcf WireGuard 凭证..."

    if [[ ! -f "${WGCF_PROFILE}" ]]; then
        log_error "找不到 ${WGCF_PROFILE}，请先运行 generate_wgcf_profile"
        exit 1
    fi

    WGCF_PRIVATE_KEY=$(awk -F' = ' '/^PrivateKey/{print $2}' "${WGCF_PROFILE}" | tr -d '[:space:]')
    WGCF_ADDRESS=$(awk -F' = ' '/^Address/{print $2}'    "${WGCF_PROFILE}" | tr -d '[:space:]')
    WGCF_PEER_PUBKEY=$(awk -F' = ' '/^PublicKey/{print $2}' "${WGCF_PROFILE}" | tr -d '[:space:]')
    WGCF_ENDPOINT=$(awk -F' = ' '/^Endpoint/{print $2}'  "${WGCF_PROFILE}" | tr -d '[:space:]')

    WGCF_ENDPOINT_HOST="${WGCF_ENDPOINT%:*}"
    WGCF_ENDPOINT_PORT="${WGCF_ENDPOINT##*:}"

    if [[ -z "${WGCF_PRIVATE_KEY}" || -z "${WGCF_PEER_PUBKEY}" ]]; then
        log_error "凭证解析失败，请检查 ${WGCF_PROFILE}"
        exit 1
    fi

    log_info "PrivateKey : ${WGCF_PRIVATE_KEY:0:6}***（已打码）"
    log_info "PeerPubKey : ${WGCF_PEER_PUBKEY}"
    log_info "Address    : ${WGCF_ADDRESS}"
    log_info "Endpoint   : ${WGCF_ENDPOINT}"
}

# ── 模块入口 ─────────────────────────────────────────────────
run_warp() {
    log_step "========== WARP WireGuard 凭证配置 =========="

    cleanup_old_warp
    install_wgcf
    generate_wgcf_profile
    parse_wgcf_credentials
    # 凭证持久化统一由 install.sh 的 save_state 负责（do_warp / run_full_install_flow）
    # warp.sh 不再自行写 state_file，避免格式冲突

    log_info "========== WARP 凭证配置完成 =========="
    echo ""
    log_info "凭证将由 Xray / Sing-Box 内嵌 wireguard 出站直接使用"
    log_info "无需额外代理进程，内存占用大幅降低"
    echo ""
    log_info "  PrivateKey : ${WGCF_PRIVATE_KEY:0:6}***（已打码）"
    log_info "  PeerPubKey : ${WGCF_PEER_PUBKEY}"
    log_info "  Address    : ${WGCF_ADDRESS}"
    log_info "  Endpoint   : ${WGCF_ENDPOINT}"
}