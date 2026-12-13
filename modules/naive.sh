#!/usr/bin/env bash
# ============================================================
# modules/naive.sh
# NaiveProxy 服务端模块 — xcaddy 编译 Caddy + forwardproxy
# 参考: https://github.com/klzgrad/forwardproxy
# ============================================================

# ── 辅助：从 klzgrad/forwardproxy 仓库 go.mod 动态获取 module 路径 ──
# 不硬编码，避免未来 fork/迁移后路径失效
_get_forwardproxy_module() {
    # Read from the naive branch — same branch used in the build — to get the correct module path
    local go_mod_url="https://raw.githubusercontent.com/klzgrad/forwardproxy/naive/go.mod"
    local mod_path
    mod_path=$(curl -fsSL "$go_mod_url" 2>/dev/null \
        | grep '^module ' | head -1 | awk '{print $2}')
    if [[ -z "$mod_path" ]]; then
        log_warn "无法解析 forwardproxy go.mod，使用默认值"
        mod_path="github.com/klzgrad/forwardproxy"
    fi
    echo "$mod_path"
}

# ── 检查 naive 模块运行所需的基础依赖 ────────────────────
_check_naive_system_deps() {
    local missing=()

    # 优先尝试自动安装 tar/curl（AlmaLinux 等精简镜像常见缺失）
    for pkg in curl tar; do
        if ! command -v "$pkg" &>/dev/null; then
            log_warn "${pkg} 未找到，尝试自动安装..."
            if command -v apt-get &>/dev/null; then
                apt-get install -y -qq "$pkg" > /dev/null
            elif command -v dnf &>/dev/null; then
                dnf install -y "$pkg" > /dev/null
            elif command -v yum &>/dev/null; then
                yum install -y "$pkg" > /dev/null
            fi
            if ! command -v "$pkg" &>/dev/null; then
                missing+=("$pkg")
            fi
        fi
    done

    for cmd in mktemp openssl python3 awk systemctl; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "以下必要工具缺失，请先安装: ${missing[*]}"
        if command -v apt-get &>/dev/null; then
            log_info "Debian/Ubuntu 用户可尝试: apt-get install -y curl tar mktemp openssl python3 gawk"
        elif command -v dnf &>/dev/null; then
            log_info "RHEL/AlmaLinux 用户可尝试: dnf install -y curl tar mktemp openssl python3 gawk"
        elif command -v yum &>/dev/null; then
            log_info "RHEL/CentOS 用户可尝试: yum install -y curl tar mktemp openssl python3 gawk"
        fi
        exit 1
    fi
}

# ── NaiveProxy 预编译包（klzgrad/forwardproxy 官方 release）────────
# klzgrad/forwardproxy 每次发版都带一个预编译的 Caddy+naive 二进制
# （caddy-forwardproxy-naive.tar.xz，约 12MB，解压后约 52MB），
# 含 http.handlers.forward_proxy + proxy_protocol，和本地 xcaddy 编译
# 出来的模块一致。下载即用，不用本地编译 —— 1 核机器编译一次要
# 十几分钟还占满 CPU，能下预编译就别编译。
# 注意：预编译包的发版节奏比 Caddy 官方慢（当前最新只有 v2.11.7-naive2，
# 而 Caddy 已到 2.11.9），所以它只在“比已装版本新”时才用；滞后时
# 回落到本地编译。
naive_prebuilt_latest() {
    # 输出: "<tag>|<caddy版本>|<下载URL>"，失败输出空。
    local api tag ver url
    api=$(curl -fsSL --max-time 5 \
        "https://api.github.com/repos/klzgrad/forwardproxy/releases/latest" 2>/dev/null || true)
    [[ -z "$api" ]] && return 1
    tag=$(echo "$api" | grep -oP '"tag_name"\s*:\s*"\K[^"]+' | head -1)
    [[ -z "$tag" ]] && return 1
    # tag 形如 v2.11.7-naive2：去掉 v 前缀，取 -naive 之前的部分当 Caddy 版本
    ver="${tag#v}"
    ver="${ver%%-*}"
    [[ -z "$ver" ]] && return 1
    url=$(echo "$api" | grep -oP '"browser_download_url"\s*:\s*"\K[^"]+caddy-forwardproxy-naive\.tar\.xz' | head -1)
    [[ -z "$url" ]] && url="https://github.com/klzgrad/forwardproxy/releases/download/${tag}/caddy-forwardproxy-naive.tar.xz"
    echo "${tag}|${ver}|${url}"
    return 0
}

# 尝试用预编译包升级：只有预编译的 Caddy 版本比已装的新才装。
# 成功返回 0（二进制已装好，可跳过编译）；失败/滞后返回 1。
naive_try_prebuilt_upgrade() {
    # 预编译包只有 linux/amd64（klzgrad release 单一资产），arm64 别下错。
    if [[ "$(uname -m)" != "x86_64" ]]; then
        log_info "预编译包仅提供 amd64，当前架构 $(uname -m) 不适用，回落到本地编译"
        return 1
    fi
    local info tag pre_ver url cur_ver
    info=$(naive_prebuilt_latest 2>/dev/null || true)
    if [[ -z "$info" ]]; then
        log_info "查不到预编译包最新版本（网络或 API 失败），回落到本地编译"
        return 1
    fi
    tag="${info%%|*}"
    pre_ver="${info#*|}"; pre_ver="${pre_ver%%|*}"
    url="${info##*|}"
    log_info "预编译包最新: ${tag}（Caddy ${pre_ver}）"
    cur_ver=$(upgrade_command_version naive 2>/dev/null || true)
    cur_ver="${cur_ver%%-*}"
    cur_ver="${cur_ver#v}"
    if [[ -n "$cur_ver" ]]; then
        # 预编译必须比已装的新才算升级，否则是降级，不装。
        local newest
        newest=$(printf "%s\n%s\n" "$pre_ver" "$cur_ver" | sort -V | tail -1)
        if [[ "$newest" == "$cur_ver" ]]; then
            log_info "预编译包 Caddy ${pre_ver} 不比已装的 ${cur_ver} 新，跳过预编译"
            return 1
        fi
    fi
    log_info "下载预编译包 ${tag}..."
    local tmpdir
    tmpdir=$(mktemp -d)
    if ! curl -fsSL --max-time 120 "$url" -o "${tmpdir}/caddy-forwardproxy-naive.tar.xz"; then
        log_warn "预编译包下载失败，回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    if ! tar -xJf "${tmpdir}/caddy-forwardproxy-naive.tar.xz" -C "$tmpdir"; then
        log_warn "预编译包解压失败，回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    local bin="${tmpdir}/caddy-forwardproxy-naive/caddy"
    [[ -x "$bin" ]] || bin="${tmpdir}/caddy"
    if [[ ! -x "$bin" ]]; then
        log_warn "预编译包里没找到 caddy 二进制，回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    # 验证：能跑 + 含 forward_proxy 模块
    if ! "$bin" version >/dev/null 2>&1; then
        log_warn "预编译包无法运行，回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    if ! "$bin" list-modules 2>&1 | grep -qiE "forward.?proxy"; then
        log_warn "预编译包不含 forward_proxy 模块，回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    # 先用新二进制校验现有 Caddyfile，通不过就不换，避免把能跑的换坏。
    if [[ -f /etc/caddy-naive/Caddyfile ]]; then
        if ! "$bin" validate --config /etc/caddy-naive/Caddyfile >/dev/null 2>&1; then
            log_warn "预编译包校验 Caddyfile 未通过，回落到本地编译"
            rm -rf "$tmpdir"
            return 1
        fi
    fi
    # 保留旧二进制，重启失败还能手动回滚。
    if [[ -x /usr/local/bin/caddy-naive ]]; then
        cp -f /usr/local/bin/caddy-naive /usr/local/bin/caddy-naive.old
    fi
    # copy-then-rename，避免运行中的 caddy-naive 报 Text file busy
    if ! cp "$bin" /usr/local/bin/caddy-naive.new; then
        log_warn "预编译包安装失败（无法复制），回落到本地编译"
        rm -rf "$tmpdir"
        return 1
    fi
    chmod +x /usr/local/bin/caddy-naive.new
    mv -f /usr/local/bin/caddy-naive.new /usr/local/bin/caddy-naive
    rm -rf "$tmpdir"
    save_state "NAIVE_PREBUILT_TAG" "$tag"
    log_info "预编译包安装成功: $(caddy-naive version 2>&1 | head -1)（旧版在 /usr/local/bin/caddy-naive.old）"
    return 0
}

install_naive() {
    log_step "安装 NaiveProxy 服务端（xcaddy 编译 Caddy+forwardproxy）..."
    _check_naive_system_deps

    # ── 0. 检测架构 ────────────────────────────────────────
    local arch go_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)  go_arch="amd64" ;;
        aarch64) go_arch="arm64" ;;
        arm64)   go_arch="arm64" ;;
        *) log_error "不支持的架构: $arch"; exit 1 ;;
    esac

    # ── 1. 安装编译依赖：gcc git tar curl ──────────────────
    if command -v apt-get &>/dev/null; then
        apt-get update -qq
        apt-get install -y -qq gcc git tar curl > /dev/null
    elif command -v dnf &>/dev/null; then
        dnf install -y gcc git tar curl > /dev/null
    elif command -v yum &>/dev/null; then
        yum install -y gcc git tar curl > /dev/null
    else
        log_warn "无法自动安装 gcc/git/tar/curl，请手动确保已安装"
    fi
    log_info "编译依赖 (gcc/git/tar/curl) 就绪"

    # ── 2. 安装 Go (≥1.21) ─────────────────────────────────
    local go_bin
    go_bin=$(command -v go 2>/dev/null || true)

    if [[ -n "$go_bin" ]]; then
        local go_ver go_major go_minor
        go_ver=$(go version 2>/dev/null | grep -oP 'go[\d.]+' | head -1 | sed 's/go//')
        IFS='.' read -r go_major go_minor _ <<< "$go_ver"
        if (( go_major < 1 || (go_major == 1 && go_minor < 21) )); then
            log_warn "Go ${go_ver} 版本过低（需 ≥1.21），将重新安装"
            go_bin=""
        fi
    fi

    if [[ -z "$go_bin" ]]; then
        local latest_go
        latest_go=$(curl -fsSL "https://go.dev/dl/?mode=json" 2>/dev/null \
            | grep -oP '"go\d+\.\d+(\.\d+)?"' | head -1 \
            | tr -d '"' | sed 's/go//')
        if [[ -z "$latest_go" ]]; then
            log_warn "无法获取 Go 最新版本，使用 1.24.3"
            latest_go="1.24.3"
        fi
        log_info "将安装 Go ${latest_go}"

        local go_tar="go${latest_go}.linux-${go_arch}.tar.gz"
        local tmpdir
        tmpdir=$(mktemp -d)

        log_info "下载 Go ${latest_go}..."
        if ! curl -fsSL "https://go.dev/dl/${go_tar}" -o "${tmpdir}/${go_tar}"; then
            log_error "Go 下载失败"
            rm -rf "$tmpdir"
            exit 1
        fi

        rm -rf /usr/local/go
        if ! tar -C /usr/local -xzf "${tmpdir}/${go_tar}"; then
            log_error "Go 压缩包解压失败: ${tmpdir}/${go_tar}"
            rm -rf "$tmpdir"
            exit 1
        fi
        rm -rf "$tmpdir"

        export PATH="/usr/local/go/bin:$PATH"
        # shellcheck disable=SC2016  # 字面量 $PATH 写入 /etc/profile，由用户 shell 展开
        grep -q '/usr/local/go/bin' /etc/profile 2>/dev/null \
            || echo 'export PATH=/usr/local/go/bin:$PATH' >> /etc/profile
        log_info "Go $(go version 2>&1 | grep -oE 'go[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1) 安装完成"
    else
        log_info "Go 已就绪: $(go version)"
    fi

    # ── 3. 安装 xcaddy ─────────────────────────────────────
    if ! command -v xcaddy &>/dev/null; then
        log_info "安装 xcaddy..."
        if ! go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest; then
            log_error "xcaddy 安装失败"
            exit 1
        fi
        export PATH="${HOME}/go/bin:$PATH"
        # shellcheck disable=SC2016  # 字面量 ${HOME}/$PATH 写入 /etc/profile，由用户 shell 展开
        grep -q '/go/bin' /etc/profile 2>/dev/null \
            || echo 'export PATH=${HOME}/go/bin:$PATH' >> /etc/profile
    fi
    if ! command -v xcaddy &>/dev/null; then
        log_error "xcaddy 安装失败"
        exit 1
    fi
    log_info "xcaddy 就绪"

    # ── 4. 动态获取 forwardproxy module 路径并编译 ─────────
    local fp_module
    fp_module=$(_get_forwardproxy_module)
    log_info "forwardproxy module: ${fp_module}"

    log_info "开始编译 Caddy + forwardproxy（首次编译需下载依赖，约需 3-10 分钟）..."
    log_info "编译在后台脱离 SSH 会话运行：断线/Ctrl+C 不中断，重进本菜单自动续接"

    # 固定构建目录（非 mktemp）：SSH 断开后重进能找到正在跑/已完成的编译，
    # 不必从头重编。状态文件记录退出码，pid 文件判断是否还在跑。
    local build_tmpdir build_log build_status build_pid_file
    build_tmpdir="/var/lib/xray-deploy/naive-build"
    build_log="${build_tmpdir}/build.log"
    build_status="${build_tmpdir}/build.status"
    build_pid_file="${build_tmpdir}/build.pid"
    mkdir -p "$build_tmpdir"

    local build_running=0
    if [[ -f "$build_pid_file" ]] && kill -0 "$(cat "$build_pid_file" 2>/dev/null)" 2>/dev/null; then
        build_running=1
    fi

    if [[ $build_running -eq 1 ]]; then
        log_info "检测到后台编译正在运行 (pid $(cat "$build_pid_file"))，等待其完成（Ctrl+C 仅退出等待，编译继续）"
    elif [[ -f "$build_status" && "$(cat "$build_status" 2>/dev/null)" == "0" && -x "${build_tmpdir}/caddy" ]]; then
        log_info "检测到上次后台编译已完成，直接复用产物，跳过编译"
    else
        rm -f "$build_status" "${build_tmpdir}/caddy"
        log_info "编译命令: xcaddy build --with ${fp_module}=github.com/klzgrad/forwardproxy@naive --output ${build_tmpdir}/caddy"
        # setsid+nohup 脱离终端会话；nice -n 10 让服务在 1 核机器上还能跑。
        # 退出码写入状态文件，供断线重连后判断结果。
        setsid nohup nice -n 10 bash -c \
            "xcaddy build --with '${fp_module}=github.com/klzgrad/forwardproxy@naive' --output '${build_tmpdir}/caddy' > '${build_log}' 2>&1; echo \$? > '${build_status}'" \
            >/dev/null 2>&1 &
        echo $! > "$build_pid_file"
        log_info "后台编译已启动 (pid $!)，日志: ${build_log}"
    fi

    # 等待完成：轮询状态文件；Ctrl+C 只退出等待，不杀后台编译
    local build_rc=""
    trap 'log_warn "已退出等待，后台编译继续运行；重进 Naive 菜单自动续接"; trap - INT; return 130' INT
    while [[ ! -f "$build_status" ]]; do
        if [[ -f "$build_pid_file" ]] && ! kill -0 "$(cat "$build_pid_file" 2>/dev/null)" 2>/dev/null; then
            sleep 2
            [[ -f "$build_status" ]] && break
            log_error "后台编译进程已消失且无状态文件，查看日志: ${build_log}"
            tail -20 "${build_log}" >&2 || true
            trap - INT
            return 1
        fi
        sleep 5
    done
    trap - INT
    build_rc=$(cat "$build_status" 2>/dev/null || echo 1)

    if [[ "$build_rc" != "0" ]]; then
        log_error "xcaddy 编译失败（exit=${build_rc}）"
        log_error "编译日志末尾："
        tail -20 "${build_log}" >&2 || true
        local avail_mb
        avail_mb=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
        if (( avail_mb < 512 )); then
            log_warn "可用内存仅 ${avail_mb}MB，Go 编译建议至少 1GB 可用内存"
            log_warn "可先释放内存或增加 swap 后重试：fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile"
        fi
        return 1
    fi
    log_info "编译完成，日志: ${build_log}"

    # ── 5. 验证编译产物 ────────────────────────────────────
    local modules_out
    modules_out=$("${build_tmpdir}/caddy" list-modules 2>&1)
    log_info "caddy list-modules 完整输出（前50行）:"
    echo "$modules_out" | head -50
    local proxy_lines
    proxy_lines=$(echo "$modules_out" | grep -iE 'proxy|forward' || true)
    if [[ -n "$proxy_lines" ]]; then
        log_info "proxy/forward 相关模块: ${proxy_lines}"
    else
        log_warn "list-modules 中无任何 proxy/forward 相关模块"
    fi
    # 兼容 "forward_proxy" 或 "forwardproxy"（Caddy 不同版本命名不同）
    if ! echo "$modules_out" | grep -qiE 'forward.?proxy'; then
        log_error "编译验证失败: caddy list-modules 未包含 forward_proxy / forwardproxy"
        log_error "请检查 klzgrad/forwardproxy naive 分支是否兼容当前 Caddy 版本"
        rm -f "$build_status" "$build_pid_file"  # 保留构建日志供排查
        exit 1
    fi

    # Use copy-then-rename to avoid "Text file busy" when caddy-naive is running
    if ! cp "${build_tmpdir}/caddy" /usr/local/bin/caddy-naive.new; then
        log_error "安装 caddy-naive 失败: 无法复制到 /usr/local/bin/"
        rm -f "$build_status" "$build_pid_file"  # 保留构建日志供排查
        exit 1
    fi
    chmod +x /usr/local/bin/caddy-naive.new
    mv -f /usr/local/bin/caddy-naive.new /usr/local/bin/caddy-naive
    rm -f "$build_status" "$build_pid_file"

    # SELinux: 标记 Caddy 二进制为普通 bin_t（AlmaLinux/CentOS 12/SuSE 等加固环境）
    if command -v semanage &>/dev/null; then
        semanage fcontext -a -t bin_t /usr/local/bin/caddy-naive 2>/dev/null || true
        semodule -i /dev/null 2>/dev/null || true
        restorecon -v /usr/local/bin/caddy-naive 2>/dev/null || true
    fi

    local caddy_ver
    caddy_ver=$(caddy-naive version 2>&1 | head -1)
    log_info "NaiveProxy 安装成功: ${caddy_ver}"

    # ── 6. 创建系统用户 & systemd service ──────────────────
    if ! id -u caddy-naive &>/dev/null; then
        local nologin_shell
        nologin_shell=$(command -v nologin 2>/dev/null || echo "/usr/sbin/nologin")
        useradd -r -d /var/lib/caddy-naive -s "$nologin_shell" caddy-naive
        log_info "已创建系统用户 caddy-naive"
    fi
    mkdir -p /var/lib/caddy-naive /etc/caddy-naive
    if ! chown -R caddy-naive:caddy-naive /var/lib/caddy-naive /etc/caddy-naive; then
        log_error "chown 失败，请确认 caddy-naive 用户存在"
        exit 1
    fi

    cat > /etc/systemd/system/caddy-naive.service << 'SVC'
[Unit]
Description=NaiveProxy (Caddy + forwardproxy)
Documentation=https://github.com/klzgrad/naiveproxy
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=caddy-naive
Group=caddy-naive
ExecStart=/usr/local/bin/caddy-naive run --config /etc/caddy-naive/Caddyfile
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
SVC

    systemctl daemon-reload
    systemctl enable caddy-naive
    log_info "已生成 systemd service（已 enable）"
}


configure_naive() {
    log_step "配置 NaiveProxy..."

    # ── 1. 域名（从 state 自动读取，不再交互询问）────────
    local NAIVE_DOMAIN
    NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")

    if [[ -z "${NAIVE_DOMAIN}" ]]; then
        log_error "NaiveProxy 域名未配置，请先执行「域名与证书 → 申请证书/配置表」添加域名并分配协议"
        log_error "无法确定 NaiveProxy 域名，请先完成证书申请（「域名与证书 → 申请证书/配置表」）"
        return 1
    fi

    # 规则 1（2026-10-02）：此处原有 save_state "NAIVE_DOMAIN" —— 从 state 读到的值
    # 原样写回（上游空值已 log_error + return），属冗余写，删除。
    log_info "NaiveProxy 域名: ${NAIVE_DOMAIN}"

    # ── 2. 证书路径（三段式：域名 cert → 根域 cert → 手动输入）────
    local root_domain NAIVE_CERT NAIVE_KEY
    root_domain=$(echo "$NAIVE_DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')

    if [[ -f "/etc/letsencrypt/live/${NAIVE_DOMAIN}/fullchain.pem" ]]; then
        NAIVE_CERT="/etc/letsencrypt/live/${NAIVE_DOMAIN}/fullchain.pem"
        NAIVE_KEY="/etc/letsencrypt/live/${NAIVE_DOMAIN}/privkey.pem"
    elif [[ -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
        NAIVE_CERT="/etc/letsencrypt/live/${root_domain}/fullchain.pem"
        NAIVE_KEY="/etc/letsencrypt/live/${root_domain}/privkey.pem"
    else
        read -rp "证书路径 fullchain.pem: " NAIVE_CERT
        read -rp "私钥路径 privkey.pem: " NAIVE_KEY
    fi

    log_info "证书: ${NAIVE_CERT}"
    log_info "私钥: ${NAIVE_KEY}"

    # ── 3. 监听端口 ──────────────────────────────────────────
    local NAIVE_PORT="8340"
    log_info "后端监听端口: 127.0.0.1:${NAIVE_PORT}"

    # ── 3b. 端口占用检查（配置时）────────────────────────────
    # 8340 被别的进程占了，Caddy 必然 bind 失败；提前拦截，别等到重启才报错。
    # 正在跑的 caddy-naive 自己占着 8340 是正常的（重配时重启会替换它），要排除。
    local _naive_listener
    _naive_listener=$(ss -tlnp 2>/dev/null | grep -E ":${NAIVE_PORT}([[:space:]]|$)" | grep -v "caddy-naive" || true)
    if [[ -n "$_naive_listener" ]]; then
        log_error "端口 127.0.0.1:${NAIVE_PORT} 已被其他进程占用，NaiveProxy 无法启动："
        log_error "  ${_naive_listener}"
        log_error "请先停掉占用该端口的服务，或改掉它的端口，再重配 NaiveProxy"
        return 1
    fi

    # ── 4. 认证信息 ──────────────────────────────────────────
    local NAIVE_USER
    NAIVE_USER=$(get_state "NAIVE_USER")
    if [[ -z "${NAIVE_USER}" ]]; then
        NAIVE_USER=$(tr -dc 'a-z0-9' </dev/urandom | head -c 12)
        save_state "NAIVE_USER" "${NAIVE_USER}"
        log_info "已生成随机用户名: ${NAIVE_USER}"
    else
        log_info "复用已有用户名: ${NAIVE_USER}"
    fi

    local NAIVE_PASS
    NAIVE_PASS=$(get_state "NAIVE_PASS")
    if [[ -z "${NAIVE_PASS}" ]]; then
        NAIVE_PASS=$(tr -dc 'A-Za-z0-9#$@&' </dev/urandom | head -c 20)
        save_state "NAIVE_PASS" "${NAIVE_PASS}"
        log_info "已生成新密码"
    else
        log_info "复用已有密码"
    fi

    # ── 5. probe_resistance 链接 ──────────────────────────────
    # 与用户名/密码同一套幂等逻辑：state 已有就复用，绝不重生成——否则每次
    # 重配都会换掉 probe_resistance 路径，打挂所有现有 naive 客户端（F2）。
    local probe_link
    probe_link=$(get_state "NAIVE_PROBE_LINK")
    if [[ -z "${probe_link}" ]]; then
        probe_link=$(openssl rand -hex 8)
        save_state "NAIVE_PROBE_LINK" "${probe_link}"
        log_info "已生成 probe_resistance 随机路径"
    else
        log_info "复用已有 probe_resistance 随机路径"
    fi
    log_info "probe_resistance: ${probe_link}.${NAIVE_DOMAIN}"

    # ── 6. 本地伪装站（取代原「反代外部站」伪装）──────────────────
    # 浏览器/探针兜底改为本地静态站：caddy file_server 直读 webroot，
    # 不再反代外部真实站（无出站依赖、可离线）。
    # 与 reality / xhttp-reality 自建域名同理，都走 generate_fake_site，
    # 使各协议的本地伪装站在脚本配置时自动生成并引用。
    if ! declare -F generate_fake_site &>/dev/null; then
        load_module nginx
    fi
    mkdir -p "/var/www/${NAIVE_DOMAIN}"
    mkdir -p /etc/xray-deploy; grep -qxF "/var/www/${NAIVE_DOMAIN}" /etc/xray-deploy/managed-webroots.list 2>/dev/null || echo "/var/www/${NAIVE_DOMAIN}" >> /etc/xray-deploy/managed-webroots.list
    generate_fake_site "/var/www/${NAIVE_DOMAIN}" "${NAIVE_DOMAIN}" "naive"
    log_info "本地伪装站: /var/www/${NAIVE_DOMAIN}"

    # ── 7. certaccess 组：让 caddy-naive 直读 letsencrypt 证书 ──
    # 创建共享组（幂等），live/ 和 archive/ 设为组可穿越（750），
    # privkey 设为组可读（640）。续签 hook 会对新文件重复此操作。
    if ! getent group certaccess > /dev/null 2>&1; then
        groupadd -r certaccess
        log_info "已创建 certaccess 组"
    fi
    usermod -aG certaccess caddy-naive
    chgrp certaccess /etc/letsencrypt/live /etc/letsencrypt/archive
    chmod 750 /etc/letsencrypt/live /etc/letsencrypt/archive
    find "/etc/letsencrypt/archive/${root_domain}" -name "privkey*.pem" \
        -exec chgrp certaccess {} \; -exec chmod 640 {} \; 2>/dev/null || true
    log_info "certaccess 权限已配置"

    # ── 8. 写入 Caddyfile ────────────────────────────────────
    # servers { protocols h1 h2 }：禁用 HTTP/3，避免 Caddy 广播
    # Alt-Svc: h3=":PORT" — NaiveProxy 客户端（Chromium 网络栈）收到后
    # 会尝试 QUIC 升级到内部端口，外部 UDP 不可达，导致连接混乱。
    mkdir -p /etc/caddy-naive
    # access.log 目录：必须 caddy-naive 用户可写，否则 Caddy 写日志失败。
    # 不要预先创建 access.log 文件本身（root 建的 600 文件会让 Caddy 写不进去）。
    mkdir -p /var/log/caddy-naive
    chown caddy-naive:caddy-naive /var/log/caddy-naive
    chmod 750 /var/log/caddy-naive

    cat > /etc/caddy-naive/Caddyfile << EOF
{
    admin off
    auto_https off
    servers {
        protocols h1 h2
        timeouts {
            read_body_idle -1s
            write_idle     -1s
        }
        listener_wrappers {
            proxy_protocol {
                allow 127.0.0.1/32
            }
            tls
        }
    }
}

:${NAIVE_PORT} {
    bind 127.0.0.1
    log {
        output file /var/log/caddy-naive/access.log
    }
    tls ${NAIVE_CERT} ${NAIVE_KEY} {
        protocols tls1.2 tls1.3
        ciphers TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384 TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256
    }

    route {
        forward_proxy {
            basic_auth ${NAIVE_USER} "${NAIVE_PASS}"
            hide_ip
            hide_via
            probe_resistance ${probe_link}.${NAIVE_DOMAIN}
        }
        root * /var/www/${NAIVE_DOMAIN}
        file_server
    }
}
EOF

    chown caddy-naive:caddy-naive /etc/caddy-naive/Caddyfile
    log_info "已写入 /etc/caddy-naive/Caddyfile（直引用 letsencrypt 证书）"

    # ── 9. 写入 certbot deploy hook ──────────────────────────
    # 续签后 certbot 生成新 privkeyN.pem（默认 600 root:root），
    # hook 修复为 640 certaccess，然后 restart caddy-naive 使新证书生效
    #（service 无 ExecReload，reload 不可用）。
    cat > /etc/letsencrypt/renewal-hooks/deploy/naive-cert.sh << 'HOOK'
#!/bin/bash
# Auto-generated by xray-nginx-deploy — NaiveProxy cert deploy hook
STATE_FILE="/etc/xray-deploy/config.env"

get_naive_domain() {
    local v
    v=$(grep "^NAIVE_DOMAIN=" "$STATE_FILE" 2>/dev/null \
        | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//")
    [[ -z "$v" ]] && v=$(grep "^ANYTLS_DOMAIN=" "$STATE_FILE" 2>/dev/null \
        | head -1 | cut -d= -f2- | sed "s/^['\"]//;s/['\"]$//")
    echo "$v"
}

[[ -z "$RENEWED_DOMAINS" ]] && exit 0

DOMAIN=$(get_naive_domain)
[[ -z "$DOMAIN" ]] && { echo "[Naive Hook] 无法读取域名"; exit 1; }

# 只处理覆盖本域名的证书
MATCHED=0
for d in $RENEWED_DOMAINS; do
    if [[ "$d" == "$DOMAIN" || "$d" == "*.${DOMAIN#*.}" ]]; then
        MATCHED=1
        break
    fi
done
[[ "$MATCHED" -eq 0 ]] && exit 0

ROOT_DOMAIN=$(echo "$DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
ARCHIVE_DIR="${RENEWED_LINEAGE:-/etc/letsencrypt/archive/${ROOT_DOMAIN}}"
[[ "$ARCHIVE_DIR" == */live/* ]] && ARCHIVE_DIR="${ARCHIVE_DIR/live/archive}"

# 修复续签后新 privkeyN.pem 的权限（默认 600，caddy-naive 需要 640 certaccess）
if [[ -d "$ARCHIVE_DIR" ]]; then
    find "$ARCHIVE_DIR" -name "privkey*.pem" \
        -exec chgrp certaccess {} \; -exec chmod 640 {} \;
    echo "[Naive Hook] 已修复 ${ARCHIVE_DIR} 私钥权限"
fi

systemctl restart caddy-naive.service
echo "[Naive Hook] caddy-naive 已重启: ${DOMAIN}"
HOOK
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/naive-cert.sh
    log_info "已写入证书部署 hook"

    # ── 10. 启动前验证配置 ───────────────────────────────────
    if ! /usr/local/bin/caddy-naive validate --config /etc/caddy-naive/Caddyfile; then
        log_error "Caddyfile 配置验证失败，请检查配置"
        return 1
    fi

    # validate 是以 root 运行的，会以 root:root 600 创建 access.log；
    # 服务以 caddy-naive 用户运行，写不进去会启动失败。启动前把属主改回来。
    if [[ -f /var/log/caddy-naive/access.log ]]; then
        chown caddy-naive:caddy-naive /var/log/caddy-naive/access.log
    fi

    # ── 11. 启动服务 ─────────────────────────────────────────
    # 旧版 service 残留 ExecReload（新版模板已去掉）；重配时顺手清理。
    if grep -q "^ExecReload=" /etc/systemd/system/caddy-naive.service 2>/dev/null; then
        sed -i "/^ExecReload=/d" /etc/systemd/system/caddy-naive.service
        log_info "已清理 service 残留 ExecReload"
    fi
    systemctl daemon-reload
    systemctl enable caddy-naive.service
    systemctl restart caddy-naive.service
    sleep 2
    if ! systemctl is-active --quiet caddy-naive.service; then
        log_warn "NaiveProxy 服务未能正常启动，请检查："
        log_warn " journalctl -u caddy-naive.service --no-pager -n 20"
    else
        log_info "NaiveProxy 服务已启动"
    fi

    # ── 11. 客户端信息 ──────────────────────────────────────
    echo ""
    log_info "━━━ NaiveProxy 客户端配置 ━━━"
    log_info "服务器： ${NAIVE_DOMAIN}:443"
    log_info "用户名： ${NAIVE_USER}"
    log_info "密码：   ${NAIVE_PASS}"
    log_info "协议：   HTTPS"
    log_info "probe_resistance: ${probe_link}.${NAIVE_DOMAIN}"

    local naive_pass_encoded
    naive_pass_encoded=$(python3 -c "import urllib.parse; print(urllib.parse.quote('${NAIVE_PASS}', safe=''))" 2>/dev/null || echo "${NAIVE_PASS}")
    local naive_url_extra="padding=true"
    [[ -n "${probe_link}" ]] && naive_url_extra+="&probe-resistance=${probe_link}.${NAIVE_DOMAIN}"
    log_info "链接：     naive+https://${NAIVE_USER}:${naive_pass_encoded}@${NAIVE_DOMAIN}:443?${naive_url_extra}#NaiveProxy"
    echo ""
}

# ── 模块入口 ─────────────────────────────────────────────────
run_naive() {
    log_step "========== NaiveProxy 安装 =========="
    install_naive || return 1
    configure_naive
    log_info "========== NaiveProxy 安装 & 配置完成 =========="
}
