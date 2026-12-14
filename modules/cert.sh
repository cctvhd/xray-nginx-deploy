#!/usr/bin/env bash
# ============================================================
# modules/cert.sh
# Cloudflare DNS 证书申请模块
# ============================================================

# 用 :- 默认赋值而非无条件覆写：harness 可在 source 前 export CF_CONFIG_DIR
# 指向临时目录（真隔离）；正常运行未导出时落到默认路径。
: "${CF_CONFIG_DIR:=/etc/cloudflare}"
: "${CF_DOMAIN_MAP_FILE:=${CF_CONFIG_DIR}/domain_map.conf}"
: "${CF_CERT_STATUS_FILE:=${CF_CONFIG_DIR}/cert_request_status.conf}"
# 选项6「刷新域名分配」内的 CF 线上盘点开关：测试 harness / 离线设 1 跳过（默认开）
: "${CF_SCAN_OFF:=0}"

# ── 表格渲染（东亚宽度感知）：install.sh 未定义时在本模块兜底 ──────────
# ⚠️ 这段与 install.sh 里的 render_table() 是**同一实现，改一处必须改另一处**。
# 为什么要两份：install.sh 与各模块是**两条独立的更新通道** —— install.sh 由用户
# 启动的那份决定（本地 checkout / curl 一次拉取），模块却可能被单独刷新（curl 模式
# 每次拉、或菜单 s「同步/更新模块到本地缓存」）。于是会出现「模块是新的、install.sh
# 是旧的」这种组合：本文件 2140 行调 render_table 时函数压根不存在，报
# `render_table: command not found`，**整张表变成一行报错**（2026-09-30 实机踩到）。
# 结论（通用）：**模块不能依赖 install.sh 里「后加」的函数** —— 模块要用什么，
# 就得自己能提供，或者只依赖 log_*/get_state/save_state 这类早已稳定的核心函数。
if ! declare -F render_table >/dev/null 2>&1; then
# stdin 每行 = \x01 分隔的单元格（$1 = 逗号分隔的各列显示宽度）；
# 单行内容恰为 __RT_SEP__ 时输出一条横线（表头下 / 分组之间）。
# 输出**带 ASCII 边框**（+ - |，与 edit_nodes.py 的配置表同一视觉语言）：
# 只有空格对齐、没有竖线的输出，读起来是「一列列文本」而不是表格 —— 用户
# 2026-09-30 的原话「我要的是表格」；边框是「这是个表格」的视觉标志。
# printf "%-20s" 按**字符数**补空格，而中文/全角在终端占 2 列 → 表头与数据行错开，
# 故按真实显示宽度补（edit_nodes.py 的 cw()/wlen() 同理），并忽略 ANSI 颜色序列。
# 依赖 python3（既有依赖）。
render_table() {
    local _spec="$1"
    python3 -c '
import sys, re, unicodedata
spec = [int(x) for x in sys.argv[1].split(",")]
_ansi = re.compile(r"\x1b\[[0-9;]*m")
def w(s):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in _ansi.sub("", s))
def units(s):
    # 把串切成「零宽的 ANSI 序列」与「单字符」两类单元，切词时不致把 \x1b[..m 拦腰截断
    out, i = [], 0
    while i < len(s):
        m = _ansi.match(s, i)
        if m:
            out.append((m.group(0), 0)); i = m.end()
        else:
            ch = s[i]
            out.append((ch, 2 if unicodedata.east_asian_width(ch) in "WF" else 1)); i += 1
    return out
def wrapcell(s, n):
    # 超宽单元格**折行**而不是把边框撑破 —— 域名的长度没法预先定死（真实数据里
    # 「借公共 solanolibrary.com」就撑破过 23 宽的列），一撑破整张表就散了。
    # 优先在空格处折；单个词比整列还宽（长域名）时硬切。
    if n <= 0 or w(s) <= n:
        return [s]
    lines, cur, curw = [], "", 0
    for tok in re.split(r"( )", s):
        tw = w(tok)
        if tw > n:
            if cur.strip():
                lines.append(cur.rstrip()); cur, curw = "", 0
            while w(tok) > n:
                piece, pw = "", 0
                for u, uw in units(tok):
                    if pw + uw > n:
                        break
                    piece += u; pw += uw
                lines.append(piece); tok = tok[len(piece):]
            cur, curw = tok, w(tok)
        elif curw + tw > n:
            lines.append(cur.rstrip())
            cur, curw = ("" if tok == " " else tok), (0 if tok == " " else tw)
        else:
            cur += tok; curw += tw
    if cur.strip():
        lines.append(cur.rstrip())
    return lines or [""]
def rule():
    return "  +" + "+".join("-" * (n + 2) for n in spec) + "+"
out = sys.stdout
out.write(rule() + "\n")
for line in sys.stdin:
    line = line.rstrip("\n")
    if line == "__RT_SEP__":
        out.write(rule() + "\n")
        continue
    parts = line.split("\x01")
    cols = [wrapcell(parts[i] if i < len(parts) else "", n) for i, n in enumerate(spec)]
    for k in range(max(len(c) for c in cols)):
        cells = []
        for i, n in enumerate(spec):
            c = cols[i][k] if k < len(cols[i]) else ""
            cells.append(c + " " * max(0, n - w(c)))
        out.write("  | " + " | ".join(cells) + " |\n")
out.write(rule() + "\n")
' "$_spec"
}
fi

# ── 检测 Certbot 是否已安装 ──────────────────────────────────
check_certbot_installed() {
    if command -v certbot &>/dev/null; then
        log_info "Certbot 已安装: $(certbot --version 2>&1)"
        return 0
    fi
    return 1
}

# ── 判断 Certbot 是否为 Snap 版（仅用于迁移检测）─────────────────
# Snap 版已废弃：新装机不再安装 snap；若检测到旧的 snap 版 certbot，
# install_certbot() 会先卸载它，再装系统包版。
certbot_uses_snap() {
    command -v snap &>/dev/null && snap list certbot >/dev/null 2>&1
}

# ── 卸载 Snap 版 Certbot（迁移用，不动 snapd 本身）───────────────
remove_snap_certbot() {
    command -v snap &>/dev/null || return 0
    snap list certbot >/dev/null 2>&1 || return 0
    log_step "检测到旧的 Snap 版 Certbot，正在卸载并迁移到系统包版..."
    snap remove certbot-dns-cloudflare >/dev/null 2>&1 || true
    snap remove certbot >/dev/null 2>&1 || true
    # 删掉 snap 安装时建的软链，避免残留链指向已不存在的 /snap/bin/certbot
    [[ -L /usr/local/bin/certbot ]] && rm -f /usr/local/bin/certbot
}

# ── 用系统包安装 Certbot + CF 插件（主路径）─────────────────────
# RHEL 系（CentOS/Rocky/AlmaLinux/Fedora）：EPEL 提供 certbot 5.x 与
# python3-certbot-dns-cloudflare；Debian/Ubuntu：apt 自带同名包。
install_certbot_system() {
    log_step "使用系统包安装 Certbot + Cloudflare 插件..."

    case "$OS_ID" in
        centos|rhel|rocky|almalinux|fedora)
            $PKG_INSTALL epel-release -y >/dev/null 2>&1 || true
            $PKG_INSTALL certbot python3-certbot-dns-cloudflare -y >/dev/null 2>&1
            ;;
        ubuntu|debian)
            # 单独跑证书菜单时 apt lists 可能为空，先 update 再装，
            # 否则系统包与 pip 回退会双双静默失败（PKG_UPDATE 从未被执行）
            apt-get update -qq >/dev/null 2>&1 || true
            $PKG_INSTALL certbot python3-certbot-dns-cloudflare -y >/dev/null 2>&1
            ;;
        *)
            return 1
            ;;
    esac

    command -v certbot &>/dev/null || return 1
    # 插件必须真的能被 certbot 认到，光装了包不够
    certbot plugins 2>/dev/null | grep -q "dns-cloudflare" || return 1
    return 0
}

# ── PIP 回退安装（仅系统包不可用时）─────────────────────────────
install_certbot_pip() {
    log_warn "系统包安装失败，回退到 PIP 方式安装 Certbot"

    case "$OS_ID" in
        ubuntu|debian)
            apt-get update -qq >/dev/null 2>&1 || true
            $PKG_INSTALL python3-pip python3-venv -y >/dev/null 2>&1
            pip3 install certbot certbot-dns-cloudflare \
                --break-system-packages >/dev/null 2>&1 || \
            pip3 install certbot certbot-dns-cloudflare >/dev/null 2>&1
            ;;
        centos|rhel|rocky|almalinux|fedora)
            $PKG_INSTALL python3-pip -y >/dev/null 2>&1
            pip3 install certbot certbot-dns-cloudflare \
                >/dev/null 2>&1
            ;;
    esac
    command -v certbot &>/dev/null
}

# ── 安装 Certbot + CF 插件 ───────────────────────────────────────
update_certbot_deps() {
    log_step "========== Certbot 依赖检查/更新 =========="

    # pip 装的 certbot 在 /usr/local/bin，系统包的在 /usr/bin，按路径区分升级方式
    if [[ "$(command -v certbot 2>/dev/null)" == /usr/local/bin/* ]]; then
        log_info "检测到 PIP 版 certbot，升级插件..."
        pip3 install --upgrade certbot certbot-dns-cloudflare \
            --break-system-packages >/dev/null 2>&1 || \
        pip3 install --upgrade certbot certbot-dns-cloudflare >/dev/null 2>&1
    else
        log_info "检测到系统包版 certbot，升级插件..."
        install_certbot_system >/dev/null 2>&1 || \
            $PKG_INSTALL certbot python3-certbot-dns-cloudflare -y >/dev/null 2>&1
    fi
    log_info "插件更新完成"

    certbot --version 2>&1 | grep -v "^$" | head -3
}

install_certbot() {
    if check_certbot_installed; then
        if certbot_uses_snap; then
            # 旧机器：snap 版先卸载，再装系统包版，不直接跳过
            remove_snap_certbot
        else
            log_info "Certbot 已安装，跳过"
            return 0
        fi
    fi

    log_step "安装 Certbot + Cloudflare 插件..."

    if ! install_certbot_system; then
        install_certbot_pip
    fi

    if ! command -v certbot &>/dev/null; then
        log_error "Certbot 安装失败"
        exit 1
    fi

    log_info "Certbot 安装完成: $(certbot --version 2>&1)"
    if certbot_uses_snap; then
        log_warn "仍检测到 Snap 版 Certbot，迁移未完成"
    else
        log_info "当前使用系统包版 Certbot（dnf/apt，EPEL）"
    fi
}

# ════════════════════════════════════════════════════════════
# 账号管理
# ════════════════════════════════════════════════════════════

# ── 重建 CF_INI_FILES 数组 ───────────────────────────────────
rebuild_cf_ini_files() {
    CF_INI_FILES=()
    for i in $(seq 1 "${CF_ACCOUNT_COUNT:-1}"); do
        CF_INI_FILES+=("${CF_CONFIG_DIR}/cf_account_${i}.ini")
    done
}

# ════════════════════════════════════════════════════════════
# 配置事务：cert_txn_begin / cert_txn_commit / _cert_txn_rollback
#
# 目标：collect_domains / setup_cf_accounts（注：两者目前均无调用点，
# 故本事务机制当前实际不可达；「配置域名表」流程自身有 _purge_* 兜底，未接事务）
# 中途被打断时，把 /etc/cloudflare/ 和 /etc/xray-deploy/config.env
# 完整恢复到事务开始前的状态。
#
# 用法：
#   cert_txn_begin "<label>"   # 入口处
#   ... 业务逻辑 ...
#   cert_txn_commit            # 出口处（成功）
#
# trap 在 begin 时安装到 EXIT，自动处理 Ctrl+C / 异常退出 / return-with-error。
# 嵌套调用（外层 → 内层）共用一个 snapshot：内层 begin 仅递增引用计数，
# 内层 commit 仅递减，最外层 commit 才真正归档 snapshot 并卸 trap。
# ════════════════════════════════════════════════════════════

CERT_TXN_DEPTH=0
CERT_TXN_BACKUP_DIR=""
CERT_TXN_LABEL=""
CERT_TXN_COMMITTED=0
CERT_TXN_ARCHIVE_DIR="/etc/cloudflare/.txn-archive"
CERT_TXN_ARCHIVE_KEEP=5

cert_txn_begin() {
    local label="${1:-cert-txn}"

    # 嵌套：已在事务中只递增深度
    if [[ $CERT_TXN_DEPTH -gt 0 ]]; then
        CERT_TXN_DEPTH=$((CERT_TXN_DEPTH + 1))
        return 0
    fi

    mkdir -p "$CF_CONFIG_DIR" 2>/dev/null || true
    chmod 700 "$CF_CONFIG_DIR" 2>/dev/null || true

    CERT_TXN_LABEL="$label"
    CERT_TXN_COMMITTED=0
    CERT_TXN_BACKUP_DIR="${CF_CONFIG_DIR}/.txn-$(date +%s)-$$"

    if ! mkdir -p "$CERT_TXN_BACKUP_DIR"; then
        log_warn "无法创建事务备份目录 ${CERT_TXN_BACKUP_DIR}，事务保护已禁用"
        CERT_TXN_BACKUP_DIR=""
        return 0
    fi
    chmod 700 "$CERT_TXN_BACKUP_DIR" 2>/dev/null || true

    # 备份 /etc/cloudflare/ 下所有文件（排除自己 .txn-* / .txn-archive）
    local f base
    for f in "${CF_CONFIG_DIR}"/* "${CF_CONFIG_DIR}"/.[!.]*; do
        [[ -e "$f" ]] || continue
        base=$(basename "$f")
        case "$base" in
            .txn-*|.txn-archive) continue ;;
        esac
        cp -a "$f" "${CERT_TXN_BACKUP_DIR}/" 2>/dev/null || true
    done

    # 备份 config.env
    if [[ -f "$STATE_FILE" ]]; then
        cp -a "$STATE_FILE" "${CERT_TXN_BACKUP_DIR}/__state_config.env" 2>/dev/null || true
    fi

    CERT_TXN_DEPTH=1
    # 安装 trap：INT/TERM 抓 Ctrl+C 与 kill；EXIT 兜底脚本异常退出
    # 业务层 return 1 时需要显式调用 _cert_txn_rollback（trap 不会因 return 触发）
    trap '_cert_txn_rollback $?; exit 130' INT
    trap '_cert_txn_rollback $?; exit 143' TERM
    trap '_cert_txn_rollback $?' EXIT
    log_info "事务已开启：${CERT_TXN_LABEL}（backup: $(basename "$CERT_TXN_BACKUP_DIR")）"
}

cert_txn_commit() {
    if [[ $CERT_TXN_DEPTH -le 0 ]]; then
        return 0
    fi
    CERT_TXN_DEPTH=$((CERT_TXN_DEPTH - 1))
    [[ $CERT_TXN_DEPTH -gt 0 ]] && return 0

    CERT_TXN_COMMITTED=1
    trap - EXIT INT TERM

    if [[ -n "$CERT_TXN_BACKUP_DIR" && -d "$CERT_TXN_BACKUP_DIR" ]]; then
        mkdir -p "$CERT_TXN_ARCHIVE_DIR" 2>/dev/null || true
        chmod 700 "$CERT_TXN_ARCHIVE_DIR" 2>/dev/null || true

        if mv "$CERT_TXN_BACKUP_DIR" "${CERT_TXN_ARCHIVE_DIR}/" 2>/dev/null; then
            # 仅保留最近 N 份
            local archives count
            mapfile -t archives < <(ls -1dt "${CERT_TXN_ARCHIVE_DIR}"/.txn-* 2>/dev/null || true)
            count=${#archives[@]}
            if (( count > CERT_TXN_ARCHIVE_KEEP )); then
                local i
                for ((i = CERT_TXN_ARCHIVE_KEEP; i < count; i++)); do
                    rm -rf "${archives[$i]}"
                done
            fi
        else
            # 归档失败就直接删除（不影响业务）
            rm -rf "$CERT_TXN_BACKUP_DIR"
        fi
    fi

    log_info "事务已提交：${CERT_TXN_LABEL}"
    CERT_TXN_BACKUP_DIR=""
    CERT_TXN_LABEL=""
}

_cert_txn_rollback() {
    local exit_code="${1:-0}"

    # 已 commit 不回滚
    if [[ "$CERT_TXN_COMMITTED" == "1" ]]; then
        return 0
    fi

    # 没有有效 snapshot 也不回滚
    if [[ -z "$CERT_TXN_BACKUP_DIR" || ! -d "$CERT_TXN_BACKUP_DIR" ]]; then
        CERT_TXN_DEPTH=0
        return 0
    fi

    log_warn "事务回滚：${CERT_TXN_LABEL}（exit=${exit_code}）→ 还原 ${CF_CONFIG_DIR}"

    # 1. 删除事务开始后新增的文件
    local f base
    for f in "${CF_CONFIG_DIR}"/* "${CF_CONFIG_DIR}"/.[!.]*; do
        [[ -e "$f" ]] || continue
        base=$(basename "$f")
        case "$base" in
            .txn-*|.txn-archive) continue ;;
        esac
        if [[ ! -e "${CERT_TXN_BACKUP_DIR}/${base}" ]]; then
            rm -rf "$f"
        fi
    done

    # 2. 还原 backup 中的文件到原位
    for f in "${CERT_TXN_BACKUP_DIR}"/* "${CERT_TXN_BACKUP_DIR}"/.[!.]*; do
        [[ -e "$f" ]] || continue
        base=$(basename "$f")
        [[ "$base" == "__state_config.env" ]] && continue
        cp -a "$f" "${CF_CONFIG_DIR}/" 2>/dev/null || true
    done

    # 3. 还原 config.env
    if [[ -f "${CERT_TXN_BACKUP_DIR}/__state_config.env" ]]; then
        cp -a "${CERT_TXN_BACKUP_DIR}/__state_config.env" "$STATE_FILE" 2>/dev/null || true
        chmod 600 "$STATE_FILE" 2>/dev/null || true
    fi

    log_info "回滚完成（snapshot 保留在 ${CERT_TXN_BACKUP_DIR}）"

    # snapshot 留作事后审计，不删
    CERT_TXN_DEPTH=0
    CERT_TXN_BACKUP_DIR=""
    CERT_TXN_LABEL=""
    trap - EXIT INT TERM
}

# ── CF Token 验证（调用 Cloudflare API） ────────────────────
# 用法: verify_cf_token <token> [<root_domain>]
# 返回码:
#   0 = Token 有效且（如给了根域名）能访问该 Zone
#   1 = Token 无效（401 / success:false / 4xx）
#   2 = 网络错误（curl 失败 / 超时 / 5xx / 空响应）
#   3 = Token 有效，但无法访问指定根域名的 Zone（result 为空）
verify_cf_token() {
    local token="$1" root_domain="${2:-}"
    local resp body http_code curl_rc

    # ── 第一步：/user/tokens/verify ──
    resp=$(curl -sS --max-time 5 \
        -H "Authorization: Bearer ${token}" \
        -w $'\n%{http_code}' \
        "https://api.cloudflare.com/client/v4/user/tokens/verify" 2>/dev/null) || curl_rc=$?
    curl_rc="${curl_rc:-0}"

    if [[ "$curl_rc" -ne 0 || -z "$resp" ]]; then
        return 2
    fi

    http_code=$(printf '%s\n' "$resp" | tail -n1)
    body=$(printf '%s\n' "$resp" | sed '$d')

    case "$http_code" in
        200) ;;
        5*)  return 2 ;;
        *)   return 1 ;;
    esac

    if ! echo "$body" | grep -q '"success":[[:space:]]*true'; then
        return 1
    fi

    # ── 第二步（可选）：Zone 权限校验 ──
    [[ -z "$root_domain" ]] && return 0

    curl_rc=0
    resp=$(curl -sS --max-time 5 \
        -H "Authorization: Bearer ${token}" \
        -w $'\n%{http_code}' \
        "https://api.cloudflare.com/client/v4/zones?name=${root_domain}" 2>/dev/null) || curl_rc=$?

    if [[ "$curl_rc" -ne 0 || -z "$resp" ]]; then
        return 2
    fi

    http_code=$(printf '%s\n' "$resp" | tail -n1)
    body=$(printf '%s\n' "$resp" | sed '$d')

    case "$http_code" in
        200) ;;
        5*)  return 2 ;;
        *)   return 1 ;;
    esac

    if ! echo "$body" | grep -q '"success":[[:space:]]*true'; then
        return 1
    fi

    # result 为空数组 → 该 Token 无权访问该根域名
    if echo "$body" | grep -qE '"result"[[:space:]]*:[[:space:]]*\[[[:space:]]*\]'; then
        return 3
    fi

    return 0
}

# ── 只读 CF API GET（盘点用，best-effort）───────────────────
# 用法: body=$(_cf_api_get <token> <path_query>)   （注意用 || rc=$? 承接返回值）
# rc=0: HTTP 200 且 success:true，body 打到 stdout（result 可为空数组）；
# rc=1: 4xx / success:false（Token 无效 / 无权限）；
# rc=2: curl 失败 / 超时 / 5xx / 空响应。
# 仅 rc=0 输出 body，错误体不进日志。curl 范式镜像 verify_cf_token，
# 额外加 --connect-timeout 4 —— 本函数是 refresh 的首个网络调用，须快速失败。
_cf_api_get() {
    local token="$1" path_query="$2"
    local resp body http_code curl_rc
    resp=$(curl -sS --connect-timeout 4 --max-time 5 \
        -H "Authorization: Bearer ${token}" \
        -w $'\n%{http_code}' \
        "https://api.cloudflare.com/client/v4/${path_query}" 2>/dev/null) || curl_rc=$?
    curl_rc="${curl_rc:-0}"

    if [[ "$curl_rc" -ne 0 || -z "$resp" ]]; then
        return 2
    fi

    http_code=$(printf '%s\n' "$resp" | tail -n1)
    body=$(printf '%s\n' "$resp" | sed '$d')

    case "$http_code" in
        200) ;;
        5*)  return 2 ;;
        *)   return 1 ;;
    esac

    if ! echo "$body" | grep -q '"success":[[:space:]]*true'; then
        return 1
    fi

    printf '%s\n' "$body"
    return 0
}

# ── 查找已使用该 Token 的账号文件（去重检测用） ─────────────
# 用法: find_cf_token_owner_file <token> [<exclude_ini_file>]
# 成功输出匹配的 ini 文件全路径并返回 0；无匹配返回 1
find_cf_token_owner_file() {
    local token="$1" exclude_file="${2:-}"
    local f t
    for f in $(_scan_cf_account_files); do
        [[ -n "$exclude_file" && "$f" == "$exclude_file" ]] && continue
        t=$(_cf_ini_token "$f")
        if [[ -n "$t" && "$t" == "$token" ]]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

# ── 查找根域名已关联的 CF 账号文件 ──────────────────────────
# 用法: find_root_domain_owner_file <root_domain>
# 输出: 关联的账号 ini 文件全路径（找不到则空），返回 0/1
find_root_domain_owner_file() {
    local root="$1"
    local filebase
    filebase=$(domain_to_ini_name "$root")

    # 新格式 per-root 账号文件直接命中
    if [[ -f "${CF_CONFIG_DIR}/${filebase}.ini" ]]; then
        echo "${CF_CONFIG_DIR}/${filebase}.ini"
        return 0
    fi

    # domain_<root>.ini 映射存在 → 反查源账号 ini
    local mapping="${CF_CONFIG_DIR}/domain_${filebase}.ini"
    if [[ -f "$mapping" ]]; then
        local mapped_token
        mapped_token=$(_cf_ini_token "$mapping")
        if [[ -n "$mapped_token" ]]; then
            local f t
            for f in $(_scan_cf_account_files); do
                t=$(_cf_ini_token "$f")
                if [[ -n "$t" && "$t" == "$mapped_token" ]]; then
                    echo "$f"
                    return 0
                fi
            done
        fi
        # 找不到源账号则返回映射文件本身
        echo "$mapping"
        return 0
    fi

    return 1
}

# ── Token 写入前的去重确认（供 prompt_cf_token 内部使用） ───
# 用法: _accept_cf_token <token> [<exclude_ini_file>]
# 成功（无重复 / 用户确认覆盖）: 写 PROMPT_CF_TOKEN_RESULT 返回 0
# 用户拒绝覆盖: 返回 1，由上层循环重新提示输入
_accept_cf_token() {
    local token="$1" exclude_file="${2:-}"
    local dup_file dup_name cont
    dup_file=$(find_cf_token_owner_file "$token" "$exclude_file" || true)
    if [[ -n "$dup_file" ]]; then
        dup_name=$(basename "$dup_file" .ini)
        log_warn "该 Token 已被账号 [${dup_name}] 使用"
        read -rp "  是否继续写入？[y/N]: " cont
        if [[ "${cont,,}" != "y" ]]; then
            log_info "请重新输入 Token..."
            return 1
        fi
    fi
    PROMPT_CF_TOKEN_RESULT="$token"
    return 0
}

# ── 交互式 Token 输入 + 验证（三种失败场景分别处理） ────────
# 用法: prompt_cf_token <prompt_label> [<root_domain>] [<exclude_ini_file>]
# 成功: 把校验通过的 Token 写入全局变量 PROMPT_CF_TOKEN_RESULT，返回 0
# 用户放弃 / 连续 3 次无效: 清空 PROMPT_CF_TOKEN_RESULT，返回 1
# exclude_ini_file: 去重检测时排除的目标文件（重配置/覆盖写场景）
prompt_cf_token() {
    local label="$1" root_domain="${2:-}" exclude_file="${3:-}"
    PROMPT_CF_TOKEN_RESULT=""
    local token rc invalid_attempts=0 choice

    while true; do
        read -rp "  ${label}: " token
        if [[ -z "$token" ]]; then
            log_warn "Token 不能为空，请重新输入"
            continue
        fi

        rc=0
        verify_cf_token "$token" "$root_domain" || rc=$?

        case "$rc" in
            0)
                if [[ -n "$root_domain" ]]; then
                    log_info "Token 验证通过（可访问 ${root_domain} 的 Zone）"
                else
                    log_info "Token 验证通过"
                fi
                _accept_cf_token "$token" "$exclude_file" && return 0
                ;;
            1)
                invalid_attempts=$((invalid_attempts + 1))
                if [[ $invalid_attempts -ge 3 ]]; then
                    log_error "Token 连续 3 次验证失败，放弃本次配置（未写入任何文件）"
                    return 1
                fi
                log_warn "Token 无效（CF API 拒绝），请重新输入 [${invalid_attempts}/3]"
                ;;
            2)
                log_warn "无法连接 api.cloudflare.com（超时 / 连接失败 / 5xx）"
                echo "  a. 重试验证（保留刚才输入的 Token）"
                echo "  b. 跳过验证强行写入（你自己确认 Token 正确，后续 certbot 会再验一次）"
                echo "  c. 放弃返回菜单"
                read -rp "  请选择 [a/b/c]: " choice
                case "${choice,,}" in
                    b)
                        log_warn "已跳过 CF API 验证，按你的输入写入"
                        _accept_cf_token "$token" "$exclude_file" && return 0
                        ;;
                    c)
                        log_warn "已放弃，未写入任何文件"
                        return 1
                        ;;
                    *)
                        log_info "重试验证..."
                        ;;
                esac
                ;;
            3)
                log_warn "Token 有效，但无法访问域名 ${root_domain} 的 Zone"
                log_warn "请确认该 Token 的权限范围 / 所属 CF 账号是否正确"
                echo "  a. 重新输入 Token"
                echo "  b. 忽略并继续（使用此 Token 写入配置）"
                read -rp "  请选择 [a/b]: " choice
                case "${choice,,}" in
                    b)
                        log_warn "已忽略 Zone 权限警告，按你的输入写入"
                        _accept_cf_token "$token" "$exclude_file" && return 0
                        ;;
                    *)
                        log_info "请重新输入 Token..."
                        ;;
                esac
                ;;
        esac
    done
}

# ── 重新配置指定 CF 账号 ─────────────────────────────────────
reconfigure_cf_accounts() {
    local account_indexes=("$@")

    mkdir -p "$CF_CONFIG_DIR"
    chmod 700 "$CF_CONFIG_DIR"

    for i in "${account_indexes[@]}"; do
        echo ""
        log_info "── 配置第 ${i} 个 CF 账号 ──"
        local ini_file="${CF_CONFIG_DIR}/cf_account_${i}.ini"
        if ! prompt_cf_token "账号 ${i} 的 CF API Token" "" "$ini_file"; then
            log_error "账号 ${i} 配置已放弃，停止配置剩余账号"
            return 1
        fi
        local cf_token="$PROMPT_CF_TOKEN_RESULT"

        cat > "$ini_file" << INI
# Cloudflare API Token - 账号 ${i}
dns_cloudflare_api_token = ${cf_token}
INI
        chmod 600 "$ini_file"
        log_info "账号 ${i} 配置已保存: $ini_file"
    done

    rebuild_cf_ini_files
}

# ── 配置 Cloudflare 账号 ─────────────────────────────────────
setup_cf_accounts() {
    echo ""
    log_step "配置 Cloudflare 账号"
    echo ""

    load_cert_request_status >/dev/null 2>&1 || true

    if ls "${CF_CONFIG_DIR}"/cf_account_*.ini &>/dev/null 2>&1; then
        CF_ACCOUNT_COUNT=$(ls "${CF_CONFIG_DIR}"/cf_account_*.ini \
            2>/dev/null | wc -l)
        rebuild_cf_ini_files

        log_info "发现已有 CF 账号配置："
        ls "${CF_CONFIG_DIR}"/cf_account_*.ini | while read -r f; do
            echo "  $f"
        done
        echo ""

        if [[ ${#FAILED_CF_ACCOUNTS[@]} -gt 0 ]]; then
            local -A seen_failed_accounts=()
            local failed_account_indexes=()

            for cf_idx in "${FAILED_CF_ACCOUNTS[@]}"; do
                [[ -n "${seen_failed_accounts[$cf_idx]:-}" ]] && continue
                seen_failed_accounts["$cf_idx"]=1
                failed_account_indexes+=("$cf_idx")
            done

            if [[ ${#failed_account_indexes[@]} -gt 0 ]]; then
                echo "上次失败涉及账号: ${failed_account_indexes[*]}"
                read -rp "是否只重新配置失败账号？[Y/n]: " reconf_failed
                if [[ "${reconf_failed,,}" != "n" ]]; then
                    cert_txn_begin "setup_cf_accounts(failed)"
                    if ! reconfigure_cf_accounts "${failed_account_indexes[@]}"; then
                        _cert_txn_rollback 0
                        return 1
                    fi
                    cert_txn_commit
                    log_info "其余 CF 账号配置保持不变"
                    return
                fi
            fi
        fi

        read -rp "是否重新配置全部 CF 账号？[y/N]: " reconf
        if [[ "${reconf,,}" != "y" ]]; then
            log_info "使用已有 ${CF_ACCOUNT_COUNT} 个CF账号配置"
            return
        fi
    fi

    read -rp "你有几个 Cloudflare 账号？[默认1]: " CF_ACCOUNT_COUNT
    CF_ACCOUNT_COUNT=${CF_ACCOUNT_COUNT:-1}

    cert_txn_begin "setup_cf_accounts(all)"
    rm -f "${CF_CONFIG_DIR}"/cf_account_*.ini 2>/dev/null || true
    # shellcheck disable=SC2046
    if ! reconfigure_cf_accounts $(seq 1 "$CF_ACCOUNT_COUNT"); then
        _cert_txn_rollback 0
        return 1
    fi
    cert_txn_commit
}

# ════════════════════════════════════════════════════════════
# 域名↔账号映射（方案 A：per-domain ini 文件）
#
# 文件布局：
#   /etc/cloudflare/cf_account_1.ini   ← 账号凭证（用户填写）
#   /etc/cloudflare/cf_account_2.ini   ← 账号凭证（用户填写）
#   /etc/cloudflare/domain_<root>.ini  ← 每根域名一份，复制自对应 cf_account_N.ini
#
# 申请证书时直接读 domain_<root>.ini，不再依赖任何内存数组。
# ════════════════════════════════════════════════════════════

# ── 将根域名与 CF 账号绑定（写文件）────────────────────────
link_domain_to_cf_account() {
    local root_domain="$1"
    local cf_idx="$2"
    local src="${CF_CONFIG_DIR}/cf_account_${cf_idx}.ini"
    local _base _dst
    _base=$(domain_to_ini_name "$root_domain")
    local dst="${CF_CONFIG_DIR}/domain_${_base}.ini"

    if [[ ! -f "$src" ]]; then
        log_error "CF账号配置文件不存在: $src"
        return 1
    fi

    cp "$src" "$dst"
    chmod 600 "$dst"
    log_info "域名 *.${root_domain} → 账号${cf_idx} (${dst})"
}

# ── 获取根域名对应的 ini 文件路径 ───────────────────────────
get_domain_ini() {
    local root_domain="$1"
    local _base
    _base=$(domain_to_ini_name "$root_domain")
    local f="${CF_CONFIG_DIR}/domain_${_base}.ini"

    if [[ -f "$f" ]]; then
        echo "$f"
    else
        local fallback="${CF_CONFIG_DIR}/cf_account_1.ini"
        if [[ ! -f "$fallback" ]]; then
            log_error "域名 ${root_domain} 无 ini 映射，回退文件也不存在: ${fallback}，请先配置 CF 账号"
            return 1
        fi
        log_warn "未找到 ${f}，回退到 cf_account_1.ini"
        echo "$fallback"
    fi
}

# ── 列出所有已绑定的 domain ini 文件 ────────────────────────
list_domain_ini_files() {
    ls "${CF_CONFIG_DIR}"/domain_*.ini 2>/dev/null
}

# ── 检查某根域名是否已有 domain ini ─────────────────────────
has_domain_ini() {
    local root_domain="$1"
    local _base
    _base=$(domain_to_ini_name "$root_domain")
    [[ -f "${CF_CONFIG_DIR}/domain_${_base}.ini" ]]
}

# ════════════════════════════════════════════════════════════
# 域名配置持久化（只保存域名变量，不再保存映射数组）
# ════════════════════════════════════════════════════════════

# ── 保存域名配置 ─────────────────────────────────────────────
save_domain_config() {
    mkdir -p "$CF_CONFIG_DIR"
    chmod 700 "$CF_CONFIG_DIR"

    declare -A acct_domains_map
    local tmp_file="${CF_DOMAIN_MAP_FILE}.tmp.$$"

    {
        echo "# Auto-generated by xray-nginx-deploy cert module"
        echo "CF_ACCOUNT_COUNT='${CF_ACCOUNT_COUNT:-1}'"
        echo "XHTTP_DOMAIN='${XHTTP_DOMAIN:-}'"
        echo "GRPC_DOMAIN='${GRPC_DOMAIN:-}'"
        echo "REALITY_DOMAIN='${REALITY_DOMAIN:-}'"
        echo "XHTTP_REALITY_DOMAIN='${XHTTP_REALITY_DOMAIN:-}'"
        echo "ANYTLS_DOMAIN='${ANYTLS_DOMAIN:-}'"
        echo "NAIVE_DOMAIN='${NAIVE_DOMAIN:-}'"
        echo "HYSTERIA2_DOMAIN='${HYSTERIA2_DOMAIN:-}'"
        # 域名数组：逐行写入，不使用 shell 数组语法（避免命令注入）
        echo "# --- ALL_DOMAINS ---"
        for _dom_item in "${ALL_DOMAINS[@]}"; do echo "$_dom_item"; done
        echo "# --- END ALL_DOMAINS ---"
        echo "# --- CDN_DOMAINS ---"
        for _dom_item in "${CDN_DOMAINS[@]}"; do echo "$_dom_item"; done
        echo "# --- END CDN_DOMAINS ---"
        echo "# --- DIRECT_DOMAINS ---"
        for _dom_item in "${DIRECT_DOMAINS[@]}"; do echo "$_dom_item"; done
        echo "# --- END DIRECT_DOMAINS ---"
        # 域名↔账号映射：从 domain_*.ini 反查，写入 CF_ACCOUNT_N 条目
        for dom_ini in "${CF_CONFIG_DIR}"/domain_*.ini; do
            [[ -f "$dom_ini" ]] || continue
            local dom_token dom_root
            dom_token=$(grep 'dns_cloudflare_api_token' "$dom_ini" 2>/dev/null \
                | awk -F' = ' '{print $2}' | xargs || true)
            [[ -z "$dom_token" ]] && continue
            dom_root=$(basename "$dom_ini" | sed 's/^domain_//;s/\.ini$//')
            # 匹配到所有账号 ini（新旧格式：N.ini / example_tk.ini）
            for cf_ini in "${CF_CONFIG_DIR}"/*.ini; do
                [[ -f "$cf_ini" ]] || continue
                [[ "$(basename "$cf_ini")" =~ ^(domain_|domain_map|cert_request) ]] && continue
                local cf_token cf_key
                cf_token=$(grep 'dns_cloudflare_api_token' "$cf_ini" 2>/dev/null \
                    | awk -F' = ' '{print $2}' | xargs || true)
                [[ "$cf_token" == "$dom_token" ]] || continue
                cf_key=$(basename "$cf_ini" .ini | sed 's/^cf_account_//')
                acct_domains_map["$cf_key"]="${acct_domains_map[$cf_key]:-} ${dom_root}"
                break
            done
        done
        for key in "${!acct_domains_map[@]}"; do
            echo "CF_ACCOUNT_${key}='${acct_domains_map[$key]# }'"
        done
    } > "$tmp_file" || { rm -f "$tmp_file"; log_error "写入 ${tmp_file} 失败"; return 1; }

    chmod 600 "$tmp_file" 2>/dev/null || true
    if ! mv -f "$tmp_file" "$CF_DOMAIN_MAP_FILE"; then
        rm -f "$tmp_file"
        log_error "替换 ${CF_DOMAIN_MAP_FILE} 失败"
        return 1
    fi
    log_info "域名配置已保存: $CF_DOMAIN_MAP_FILE"
}

# ── 加载域名配置 ─────────────────────────────────────────────
load_domain_config() {
    [[ -f "$CF_DOMAIN_MAP_FILE" ]] || return 1

    ALL_DOMAINS=()
    CDN_DOMAINS=()
    DIRECT_DOMAINS=()

    local _section=""
    while IFS= read -r _line || [[ -n "$_line" ]]; do
        [[ -z "$_line" ]] && continue

        case "$_line" in
            "# --- ALL_DOMAINS ---")
                _section="ALL"; continue ;;
            "# --- END ALL_DOMAINS ---")
                _section=""; continue ;;
            "# --- CDN_DOMAINS ---")
                _section="CDN"; continue ;;
            "# --- END CDN_DOMAINS ---")
                _section=""; continue ;;
            "# --- DIRECT_DOMAINS ---")
                _section="DIRECT"; continue ;;
            "# --- END DIRECT_DOMAINS ---")
                _section=""; continue ;;
        esac

        if [[ -n "$_section" ]]; then
            case "$_section" in
                ALL) ALL_DOMAINS+=("$_line") ;;
                CDN) CDN_DOMAINS+=("$_line") ;;
                DIRECT) DIRECT_DOMAINS+=("$_line") ;;
            esac
            continue
        fi

        # 跳过注释行
        [[ "$_line" == "#"* ]] && continue
        # 只处理 KEY='VALUE' 格式的行（简单变量）
        [[ "$_line" == *"="* ]] || continue

        local _key _value
        _key="${_line%%=*}"
        _value="${_line#*=}"
        # 去掉可选的引号
        [[ "$_value" == '"'* || "$_value" == "'"* ]] && _value="${_value:1}"
        [[ "$_value" == *'"' || "$_value" == *"'" ]] && _value="${_value%?}"

        declare -g "$_key=$_value" 2>/dev/null || true
    done < "$CF_DOMAIN_MAP_FILE"

    rebuild_cf_ini_files

    # 兼容旧格式：ALL_DOMAINS 为空时从四个变量重建
    if [[ ${#ALL_DOMAINS[@]} -eq 0 ]]; then
        [[ -n "${XHTTP_DOMAIN:-}"   ]] && ALL_DOMAINS+=("$XHTTP_DOMAIN")   && CDN_DOMAINS+=("$XHTTP_DOMAIN")
        [[ -n "${GRPC_DOMAIN:-}"    ]] && ALL_DOMAINS+=("$GRPC_DOMAIN")    && CDN_DOMAINS+=("$GRPC_DOMAIN")
        [[ -n "${REALITY_DOMAIN:-}" ]] && ALL_DOMAINS+=("$REALITY_DOMAIN") && DIRECT_DOMAINS+=("$REALITY_DOMAIN")
        [[ -n "${ANYTLS_DOMAIN:-}"  ]] && ALL_DOMAINS+=("$ANYTLS_DOMAIN")  && DIRECT_DOMAINS+=("$ANYTLS_DOMAIN")
        [[ -n "${NAIVE_DOMAIN:-}"   ]] && ALL_DOMAINS+=("$NAIVE_DOMAIN")   && DIRECT_DOMAINS+=("$NAIVE_DOMAIN")
        [[ -n "${HYSTERIA2_DOMAIN:-}" ]] && ALL_DOMAINS+=("$HYSTERIA2_DOMAIN") && DIRECT_DOMAINS+=("$HYSTERIA2_DOMAIN")
    fi

    return 0
}

normalize_domain_arrays() {
    local normalized_all=()
    local normalized_cdn=()
    local normalized_direct=()

    [[ -n "${XHTTP_DOMAIN:-}"   ]] && normalized_all+=("$XHTTP_DOMAIN")   && normalized_cdn+=("$XHTTP_DOMAIN")
    [[ -n "${GRPC_DOMAIN:-}"    ]] && normalized_all+=("$GRPC_DOMAIN")    && normalized_cdn+=("$GRPC_DOMAIN")
    [[ -n "${REALITY_DOMAIN:-}" ]] && normalized_all+=("$REALITY_DOMAIN") && normalized_direct+=("$REALITY_DOMAIN")
    [[ -n "${ANYTLS_DOMAIN:-}"  ]] && normalized_all+=("$ANYTLS_DOMAIN")  && normalized_direct+=("$ANYTLS_DOMAIN")
    [[ -n "${NAIVE_DOMAIN:-}"   ]] && normalized_all+=("$NAIVE_DOMAIN")   && normalized_direct+=("$NAIVE_DOMAIN")
    [[ -n "${HYSTERIA2_DOMAIN:-}" ]] && normalized_all+=("$HYSTERIA2_DOMAIN") && normalized_direct+=("$HYSTERIA2_DOMAIN")

    if [[ ${#normalized_all[@]} -gt 0 ]]; then
        ALL_DOMAINS=("${normalized_all[@]}")
        CDN_DOMAINS=("${normalized_cdn[@]}")
        DIRECT_DOMAINS=("${normalized_direct[@]}")
    fi
}

# ════════════════════════════════════════════════════════════
# 域名收集
# ════════════════════════════════════════════════════════════

# ── 收集域名信息 ─────────────────────────────────────────────
_collect_domain_cf() {
    local domain="$1"
    local root_domain
    root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')

    [[ -z "$domain" ]] && return
    has_domain_ini "$root_domain" && return

    local cf_idx="1"

    if [[ "${CF_ACCOUNT_COUNT:-1}" -gt 1 ]]; then
        echo ""
        echo "  为 *.${root_domain} 选择 Cloudflare 账号："
        for j in $(seq 1 "$CF_ACCOUNT_COUNT"); do
            local token_preview
            token_preview=$(grep 'api_token' \
                "${CF_CONFIG_DIR}/cf_account_${j}.ini" 2>/dev/null | \
                awk '{print $3}' | cut -c1-12)
            echo "    [${j}] ${token_preview}..."
        done
        read -rp "  使用第几个 CF 账号？[1-${CF_ACCOUNT_COUNT}]: " cf_idx
        cf_idx="${cf_idx:-1}"
    fi

    link_domain_to_cf_account "$root_domain" "$cf_idx"
}

# ── 协议槽位冲突检测 ────────────────────────────────────────
# 用法: _check_protocol_slot_conflict <new_domain> <protocols>
# 协议标签即槽位 ID，逐个标签检测是否与现有域名抢同一槽位
# - 无冲突 → 返回 0
# - 有冲突 → 列出当前占用域名，提示 [y/N]；y 返回 0（覆盖），N 返回 1（取消）
#
# 注：mode 不再参与槽位判定 —— X1 改良版协议拆分后，xray-xhttp / xray-grpc /
# xray-reality 是独立标签，每个标签的 mode 由协议本身决定（xhttp/grpc=cdn,
# reality=direct），不再需要外部 mode 与协议组合作为槽位 key。
_check_protocol_slot_conflict() {
    local new_domain="$1" new_protocols="$2"

    # 协议标签 → 槽位（一一对应）
    local -A slot_label_map=(
        ["xray-xhttp"]="VLESS XHTTP (CDN)"
        ["xray-grpc"]="VLESS gRPC (CDN)"
        ["xray-reality"]="VLESS Reality (Direct)"
        ["xhttp-reality"]="VLESS XHTTP Reality (Direct)"
        ["singbox"]="AnyTLS (Direct)"
        ["hysteria2"]="Hysteria2 (Direct)"
        ["naiveproxy"]="NaiveProxy (Direct)"
    )
    # nginx 独立站点不参与 SNI 路由槽位竞争，跳过

    local -a check_tags=()
    local tag
    for tag in "${!slot_label_map[@]}"; do
        case ",${new_protocols}," in
            *,${tag},*) check_tags+=("$tag") ;;
        esac
    done

    local registry
    registry=$(get_state "DOMAIN_REGISTRY")

    local d suffix d_protos
    for tag in "${check_tags[@]}"; do
        local -a occupants=()
        for d in $registry; do
            [[ "$d" == "$new_domain" ]] && continue
            suffix=$(echo "$d" | tr '.' '_')
            d_protos=$(get_state "DOMAIN_PROTO_${suffix}")
            [[ -z "$d_protos" ]] && continue
            case ",${d_protos}," in
                *,${tag},*) occupants+=("$d") ;;
            esac
        done

        [[ ${#occupants[@]} -eq 0 ]] && continue

        local slot_id_upper="${tag^^}"
        slot_id_upper="${slot_id_upper//-/_}"

        log_warn "协议槽位冲突: ${slot_label_map[$tag]} [${tag}]"
        log_warn "  当前占用: ${occupants[*]}"
        log_warn "  本架构每槽位仅一个域名能生效，新增 ${new_domain} 后只能其一作为主域名"
        local confirm
        read -rp "  是否继续，让 ${new_domain} 成为该槽位的新主域名？[y/N]: " confirm
        if [[ "${confirm,,}" != "y" ]]; then
            log_info "已取消"
            return 1
        fi
        # 用户确认 → 显式设 PRIMARY，覆盖"取最后"的回退行为
        # ⚠️ 永不接线（2026-10-02 规则 1）：本函数所在的 collect_domains 子树当前无任何
        #    调用者（cert.sh:263 注释亦如此记载），且它**只写 DOMAIN_PRIMARY_* 不写配置表**，
        #    一接线就会造出「表 A / PRIMARY B」分叉，并让下次跑「域名与证书 → 申请证书/配置表 → 配置域名表」的 _purge_stale_domains
        #    把新主域判为陈旧而静默回退。域名分配只能由「域名与证书 → 申请证书/配置表 → 配置域名表」的表编辑器改。
        save_state "DOMAIN_PRIMARY_${slot_id_upper}" "$new_domain"
    done
    return 0
}

# ── 协议菜单 + mode 自动推导 ────────────────────────────────
# X1 改良版：协议拆分到 sub-protocol，mode 由协议决定
_print_protocol_menu() {
    echo "    1. xray-xhttp    - VLESS XHTTP（CDN）"
    echo "    2. xray-grpc     - VLESS gRPC（CDN）"
    echo "    3. xray-reality  - VLESS Reality（直连）"
    echo "    4. xhttp-reality - VLESS XHTTP Reality（直连）"
    echo "    5. singbox       - AnyTLS（直连）"
    echo "    6. hysteria2     - Hysteria2（直连）"
    echo "    7. naiveproxy    - NaiveProxy（直连）"
    echo "    8. nginx         - 独立站点（开发中）"
}

# 协议序号 → 标签（stdout 输出标签，无效返回 1）
_proto_choice_to_tag() {
    case "$1" in
        1) echo "xray-xhttp" ;;
        2) echo "xray-grpc" ;;
        3) echo "xray-reality" ;;
        4) echo "xhttp-reality" ;;
        5) echo "singbox" ;;
        6) echo "hysteria2" ;;
        7) echo "naiveproxy" ;;
        8) echo "nginx" ;;
        *) return 1 ;;
    esac
}

# 多选序号 → 逗号分隔协议列表
_collect_protocols_from_choices() {
    local choices="$1"
    local out="" choice tag
    for choice in $choices; do
        if tag=$(_proto_choice_to_tag "$choice"); then
            out="${out:+$out,}$tag"
        else
            log_warn "无效选项: $choice"
        fi
    done
    echo "$out"
}

# 当同时选择 xray-xhttp 和 xray-grpc 时，询问用户该域名绑定哪个协议
# 用于 collect_domains 的协议选择后置处理（add_domain_and_cert 已随菜单合并移除）
# 调用方式：protocols=$(_resolve_cdn_proto_split "$domain" "$protocols")
_resolve_cdn_proto_split() {
    local domain="$1" protocols="$2"

    # 未同时包含两个 CDN 协议时直接返回
    case ",${protocols}," in *,xray-xhttp,*) ;; *) echo "$protocols"; return ;; esac
    case ",${protocols}," in *,xray-grpc,*)  ;; *) echo "$protocols"; return ;; esac

    echo "" >&2
    log_warn "同时选择了 xray-xhttp + xray-grpc，每个协议槽位只能绑定一个主域名。" >&2
    echo "  请为 ${domain} 指定绑定方式：" >&2
    echo "    a) 合并：两个协议共用 ${domain}（:20443 按 path 分流）" >&2
    echo "    b) 分离：${domain} 只绑 xhttp（gRPC 另行指定域名）" >&2
    echo "    c) 分离：${domain} 只绑 gRPC（xhttp 另行指定域名）" >&2
    local split_choice
    read -rp "  请选择 [a/b/c，默认 a]: " split_choice

    local out="" tag
    IFS=',' read -ra _split_tags <<< "$protocols"
    case "${split_choice,,}" in
        b) for tag in "${_split_tags[@]}"; do [[ "$tag" != "xray-grpc"  ]] && out="${out:+$out,}$tag"; done ;;
        c) for tag in "${_split_tags[@]}"; do [[ "$tag" != "xray-xhttp" ]] && out="${out:+$out,}$tag"; done ;;
        *) out="$protocols" ;;
    esac
    echo "$out"
}

# 由协议列表自动推导 mode（CDN 当且仅当包含 xhttp 或 grpc）
_derive_mode_from_protocols() {
    local protos="$1"
    case ",${protos}," in
        *,xray-xhttp,*|*,xray-grpc,*) echo "cdn" ;;
        *) echo "direct" ;;
    esac
}

# ════════════════════════════════════════════════════════════
# 域名配置交互式编辑器（collect_domains 的 b 分支使用）
# ════════════════════════════════════════════════════════════

# ── 编辑器：添加单个域名 ─────────────────────────────────────
_editor_add_domain() {
    local domain protocols mode choices choice

    read -rp "请输入要添加的域名: " domain
    domain="${domain,,}"
    [[ -z "$domain" ]] && return 0

    if domain_is_registered "$domain"; then
        log_warn "域名 $domain 已存在，请用 e 编辑或先 d 删除"
        return 0
    fi

    echo "  请选择协议（多选，空格分隔）："
    _print_protocol_menu
    read -rp "  输入序号如 1 4: " choices
    protocols=$(_collect_protocols_from_choices "$choices")
    [[ -z "$protocols" ]] && { log_warn "未选择协议，已取消"; return 0; }

    mode=$(_derive_mode_from_protocols "$protocols")
    log_info "推导连接方式: ${mode}（含 xhttp/grpc → cdn，其它 → direct）"

    if ! _check_protocol_slot_conflict "$domain" "$protocols"; then
        return 0
    fi

    register_domain "$domain" "$mode" "$protocols"
    _collect_domain_cf "$domain"
    log_info "已添加: $domain [mode=$mode, proto=$protocols]"
}

# ── 编辑器：修改已存在域名的协议 / mode ─────────────────────
_editor_modify_domain() {
    local domain="$1"
    local suffix mode protos
    suffix=$(echo "$domain" | tr '.' '_')
    mode=$(get_state "DOMAIN_MODE_${suffix}")
    protos=$(get_state "DOMAIN_PROTO_${suffix}")

    echo "  当前: $domain [mode=$mode, proto=$protos]"
    echo "  重新选择协议（留空保持原值）："
    _print_protocol_menu
    local choices new_protos=""
    read -rp "  输入序号如 1 4（留空保持）: " choices
    if [[ -n "$choices" ]]; then
        new_protos=$(_collect_protocols_from_choices "$choices")
    fi
    [[ -z "$new_protos" ]] && new_protos="$protos"

    local new_mode
    new_mode=$(_derive_mode_from_protocols "$new_protos")
    log_info "推导连接方式: ${new_mode}"

    if ! _check_protocol_slot_conflict "$domain" "$new_protos"; then
        return 0
    fi

    # 直接覆盖（编辑语义 = 替换；register_domain 是 merge 协议，这里要 replace）
    save_state "DOMAIN_MODE_${suffix}"  "$new_mode"
    save_state "DOMAIN_PROTO_${suffix}" "$new_protos"
    log_info "已修改: $domain [mode=$new_mode, proto=$new_protos]"
}

# ── 编辑器：删除域名 ────────────────────────────────────────
_editor_delete_domain() {
    local domain="$1"
    local confirm
    read -rp "确认删除 $domain？[y/N]: " confirm
    [[ "${confirm,,}" != "y" ]] && { log_info "已取消"; return 0; }

    local suffix
    suffix=$(echo "$domain" | tr '.' '_')

    # 从 DOMAIN_REGISTRY 移除
    local registry new_reg="" d
    registry=$(get_state "DOMAIN_REGISTRY")
    for d in $registry; do
        [[ "$d" == "$domain" ]] && continue
        new_reg="${new_reg:+$new_reg }$d"
    done
    save_state "DOMAIN_REGISTRY" "$new_reg"
    save_state "DOMAIN_MODE_${suffix}"  ""
    save_state "DOMAIN_PROTO_${suffix}" ""
    log_info "已删除: $domain"

    # 同根子域名还在 → 保留 ini 与证书；只有当本根域名彻底没人用了才询问
    local root_domain still_used=false rd
    root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')
    for d in $new_reg; do
        rd=$(echo "$d" | awk -F. '{print $(NF-1)"."$NF}')
        if [[ "$rd" == "$root_domain" ]]; then
            still_used=true
            break
        fi
    done
    $still_used && return 0

    local filebase
    filebase=$(domain_to_ini_name "$root_domain")

    local rm_ini
    read -rp "  根域名 ${root_domain} 已无子域使用，是否删除 domain_${filebase}.ini 关联？[y/N]: " rm_ini
    if [[ "${rm_ini,,}" == "y" ]]; then
        rm -f "${CF_CONFIG_DIR}/domain_${filebase}.ini"
        log_info "已删除 domain_${filebase}.ini"
    fi

    local rm_cert
    read -rp "  是否删除 Let's Encrypt 证书 /etc/letsencrypt/live/${root_domain}？[y/N]: " rm_cert
    if [[ "${rm_cert,,}" == "y" ]]; then
        if command -v certbot >/dev/null 2>&1; then
            certbot delete --cert-name "$root_domain" --non-interactive >/dev/null 2>&1 || \
                rm -rf "/etc/letsencrypt/live/${root_domain}" \
                       "/etc/letsencrypt/archive/${root_domain}" \
                       "/etc/letsencrypt/renewal/${root_domain}.conf"
        else
            rm -rf "/etc/letsencrypt/live/${root_domain}" \
                   "/etc/letsencrypt/archive/${root_domain}" \
                   "/etc/letsencrypt/renewal/${root_domain}.conf"
        fi
        log_info "已删除证书 ${root_domain}"
    fi
}

# ── 编辑器主循环：展示列表 + a/e/d/s/q 操作 ─────────────────
# 返回值：0 = 用户选择保存（s），1 = 用户选择放弃（q）
_domain_editor_loop() {
    local cmd extra
    while true; do
        echo ""
        echo "── 当前域名列表 ────────────────────────────────────"
        local registry domains_arr=() idx=1
        registry=$(get_state "DOMAIN_REGISTRY")
        if [[ -z "$registry" ]]; then
            echo "  （暂无）"
        else
            local d
            for d in $registry; do
                local suffix mode protos
                suffix=$(echo "$d" | tr '.' '_')
                mode=$(get_state "DOMAIN_MODE_${suffix}")
                protos=$(get_state "DOMAIN_PROTO_${suffix}")
                # 跳过被 _editor_delete_domain 清空过的残留键
                [[ -z "$mode" && -z "$protos" ]] && continue
                printf "  %d. %-32s [%s / %s]\n" "$idx" "$d" "$mode" "$protos"
                domains_arr+=("$d")
                idx=$((idx + 1))
            done
        fi
        echo "────────────────────────────────────────────────────"
        echo "操作:  a 添加  |  e <N> 编辑  |  d <N> 删除  |  s 保存退出  |  q 放弃退出"
        echo ""
        read -rp "  请选择: " cmd extra

        case "${cmd,,}" in
            a)
                _editor_add_domain
                ;;
            e)
                if ! [[ "$extra" =~ ^[0-9]+$ ]] || (( extra < 1 || extra > ${#domains_arr[@]} )); then
                    log_warn "用法: e <编号>（1-${#domains_arr[@]}）"
                    continue
                fi
                _editor_modify_domain "${domains_arr[$((extra - 1))]}"
                ;;
            d)
                if ! [[ "$extra" =~ ^[0-9]+$ ]] || (( extra < 1 || extra > ${#domains_arr[@]} )); then
                    log_warn "用法: d <编号>（1-${#domains_arr[@]}）"
                    continue
                fi
                _editor_delete_domain "${domains_arr[$((extra - 1))]}"
                ;;
            s)
                # Preflight 互锁：保存前提前发现冲突，避免 do_conf_* 阶段才被挡
                # rebuild_protocol_domains 还未在编辑器内运行，这里先用 state 现状跑一遍
                local _editor_save_force="no"
                if declare -F preflight_config_check &>/dev/null; then
                    sync_restore_domain_arrays 2>/dev/null || true
                    if ! preflight_config_check "domain_editor"; then
                        echo ""
                        log_warn "保存前预检失败。选项："
                        echo "  f - 强制保存（state 会写入冲突状态，后续 do_conf_* 仍会被预检挡下）"
                        echo "  c - 继续编辑（推荐：先修复冲突再保存）"
                        local _force_ans
                        read -rp "  选择 [f/c]: " _force_ans
                        case "${_force_ans,,}" in
                            f) _editor_save_force="yes" ;;
                            *) continue ;;
                        esac
                    fi
                fi
                return 0
                ;;
            q)
                return 1
                ;;
            "")
                ;;
            *)
                log_warn "无效操作: $cmd"
                ;;
        esac
    done
}

# ⚠️ 无调用者（2026-10-02 核实）：本函数及其子树 _domain_editor_loop / _editor_add|modify|delete_domain
#    / _check_protocol_slot_conflict / _print_protocol_menu / _proto_choice_to_tag
#    / _collect_protocols_from_choices 已全部下线（「域名与证书 → 申请证书/配置表 → 配置域名表」改走 edit_nodes.py）。
#    保留仅为历史参照，**勿接线**：它们会写域名分配族（DOMAIN_REGISTRY/PROTO/PRIMARY）而不写配置表。
collect_domains() {
    echo ""
    log_step "配置域名信息"
    echo ""

    cert_txn_begin "collect_domains"

    if load_domain_config; then
        log_info "发现已有域名配置："
        local _all _cdn _direct
        _all=$(get_state "ALL_DOMAINS")
        _cdn=$(get_state "CDN_DOMAINS")
        _direct=$(get_state "DIRECT_DOMAINS")
        [[ -n "$_all"    ]] && read -ra ALL_DOMAINS    <<< "$_all"
        [[ -n "$_cdn"    ]] && read -ra CDN_DOMAINS    <<< "$_cdn"
        [[ -n "$_direct" ]] && read -ra DIRECT_DOMAINS <<< "$_direct"

        for d in "${ALL_DOMAINS[@]}"; do
            local suffix mode protos
            suffix=$(echo "$d" | tr '.' '_')
            mode=$(get_state "DOMAIN_MODE_${suffix}")
            protos=$(get_state "DOMAIN_PROTO_${suffix}")
            echo "  $d  [${mode} / ${protos}]"
        done

        echo ""
        echo "请选择操作："
        echo "  a. 复用现有配置不修改（默认）"
        echo "  b. 在现有基础上 增 / 改 / 删（交互式编辑）"
        echo "  c. 全部清空重新填写"
        echo ""
        local domain_action
        read -rp "  请选择 [a/b/c]: " domain_action
        domain_action="${domain_action:-a}"

        case "${domain_action,,}" in
            a)
                normalize_domain_arrays

                local missing_ini=()
                for domain in "${ALL_DOMAINS[@]}"; do
                    local root_domain
                    root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')
                    if ! has_domain_ini "$root_domain"; then
                        local already=false
                        for m in "${missing_ini[@]}"; do
                            [[ "$m" == "$root_domain" ]] && already=true && break
                        done
                        $already || missing_ini+=("$root_domain")
                    fi
                done

                if [[ ${#missing_ini[@]} -gt 0 ]]; then
                    log_warn "以下根域名缺少账号映射文件，需要重新关联："
                    for rd in "${missing_ini[@]}"; do
                        echo "  *.${rd}"
                    done
                    echo ""
                    _prompt_link_domains "${missing_ini[@]}"
                fi

                log_info "复用已有域名配置"
                cert_txn_commit
                return
                ;;
            b)
                if ! _domain_editor_loop; then
                    log_warn "用户放弃编辑，正在回滚到事务开始前的状态..."
                    _cert_txn_rollback 0
                    return 1
                fi
                rebuild_protocol_domains
                load_domain_state

                # 补齐编辑后可能缺失的 CF 账号关联
                normalize_domain_arrays
                local missing_ini=()
                for domain in "${ALL_DOMAINS[@]}"; do
                    local root_domain
                    root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')
                    if ! has_domain_ini "$root_domain"; then
                        local already=false
                        for m in "${missing_ini[@]}"; do
                            [[ "$m" == "$root_domain" ]] && already=true && break
                        done
                        $already || missing_ini+=("$root_domain")
                    fi
                done
                if [[ ${#missing_ini[@]} -gt 0 ]]; then
                    log_warn "编辑后以下根域名缺少账号映射，请关联："
                    _prompt_link_domains "${missing_ini[@]}"
                fi

                echo ""
                log_info "编辑后的域名配置："
                local d
                for d in "${ALL_DOMAINS[@]}"; do
                    local suffix m p
                    suffix=$(echo "$d" | tr '.' '_')
                    m=$(get_state "DOMAIN_MODE_${suffix}")
                    p=$(get_state "DOMAIN_PROTO_${suffix}")
                    echo "  $d  [${m} / ${p}]"
                done

                save_domain_config
                cert_txn_commit
                return
                ;;
            c)
                # fall through 到下方的"全新填写"分支
                ;;
            *)
                log_warn "无效选择，按默认（复用）处理"
                normalize_domain_arrays
                cert_txn_commit
                return
                ;;
        esac
    fi

    # ── 全新填写域名 ──────────────────────────────────────────
    ALL_DOMAINS=()
    CDN_DOMAINS=()
    DIRECT_DOMAINS=()
    XHTTP_DOMAIN=""
    GRPC_DOMAIN=""
    REALITY_DOMAIN=""
    XHTTP_REALITY_DOMAIN=""
    ANYTLS_DOMAIN=""
    NAIVE_DOMAIN=""
    HYSTERIA2_DOMAIN=""

    rm -f "${CF_CONFIG_DIR}"/domain_*.ini 2>/dev/null || true
    save_state "DOMAIN_REGISTRY" ""
    # 清空协议槽位主域名，避免旧值污染冲突检测
    save_state "DOMAIN_PRIMARY_XRAY_XHTTP"    ""
    save_state "DOMAIN_PRIMARY_XRAY_GRPC"     ""
    save_state "DOMAIN_PRIMARY_XRAY_REALITY"  ""
    save_state "DOMAIN_PRIMARY_XHTTP_REALITY" ""
    save_state "DOMAIN_PRIMARY_SINGBOX"       ""
    save_state "DOMAIN_PRIMARY_HYSTERIA2"     ""
    save_state "DOMAIN_PRIMARY_NAIVEPROXY"    ""
    # 清理 v1 遗留键（迁移函数也会清，这里再保险一次）
    save_state "DOMAIN_PRIMARY_XRAY_CDN"     ""
    save_state "DOMAIN_PRIMARY_XRAY_DIRECT"  ""

    echo "  协议说明（X1 改良版：sub-protocol 拆分）："
    echo "    xray-xhttp     - VLESS XHTTP（CDN）"
    echo "    xray-grpc      - VLESS gRPC （CDN）"
    echo "    xray-reality   - VLESS Reality（直连）"
    echo "    xhttp-reality  - VLESS XHTTP Reality（直连，需额外直连域名）"
    echo "    singbox        - Sing-Box AnyTLS（直连）"
    echo "    hysteria2      - Hysteria2（直连）"
    echo "    naiveproxy     - NaiveProxy（直连）"
    echo "    nginx          - 独立 Nginx 站点（开发中）"
    echo ""
    echo "  连接方式由协议自动推导（含 xhttp/grpc → CDN，其余 → 直连）"
    echo ""

    while true; do
        local domain protocols mode

        read -rp "请输入域名（留空结束添加）: " domain
        domain="${domain,,}"
        [[ -z "$domain" ]] && break

        if domain_is_registered "$domain"; then
            log_warn "域名 $domain 已存在，跳过"
            continue
        fi

        # ── 多选协议 ──
        echo ""
        echo "  请为 $domain 选择协议（多选，空格分隔序号）："
        _print_protocol_menu
        local choices
        read -rp "  输入序号如: 1 4: " choices

        protocols=$(_collect_protocols_from_choices "$choices")
        [[ -z "$protocols" ]] && { log_warn "未选择协议，跳过"; continue; }
        protocols=$(_resolve_cdn_proto_split "$domain" "$protocols")
        [[ -z "$protocols" ]] && { log_warn "未选择协议，跳过"; continue; }

        # ── 连接方式自动推导 ──
        mode=$(_derive_mode_from_protocols "$protocols")
        log_info "推导连接方式: ${mode}"

        if ! _check_protocol_slot_conflict "$domain" "$protocols"; then
            continue
        fi

        # ── 注册 & 关联 ──
        register_domain "$domain" "$mode" "$protocols"
        log_info "已添加: $domain [mode=$mode, proto=$protocols]"
        _collect_domain_cf "$domain"

        read -rp "继续添加更多域名？[Y/n]: " more
        if [[ "${more,,}" == "n" ]]; then
            break
        fi
        echo ""
    done

    rebuild_protocol_domains
    load_domain_state

    echo ""
    log_info "域名配置汇总："
    for d in "${ALL_DOMAINS[@]}"; do
        local suffix m p
        suffix=$(echo "$d" | tr '.' '_')
        m=$(get_state "DOMAIN_MODE_${suffix}")
        p=$(get_state "DOMAIN_PROTO_${suffix}")
        echo "  $d  [${m} / ${p}]"
    done
    echo ""

    read -rp "确认以上配置？[Y/n]: " confirm
    if [[ "${confirm,,}" == "n" ]]; then
        # 用户主动放弃 → 显式回滚还原干净后退出
        log_warn "用户取消，正在回滚到事务开始前的状态..."
        _cert_txn_rollback 0
        return 1
    fi

    save_domain_config
    cert_txn_commit
}

# ── 补充关联：为指定根域名列表重新选择 CF 账号 ──────────────
_prompt_link_domains() {
    local root_domains=("$@")

    for root_domain in "${root_domains[@]}"; do
        local cf_idx="1"

        if [[ "${CF_ACCOUNT_COUNT:-1}" -gt 1 ]]; then
            echo ""
            echo "  为 *.${root_domain} 选择 Cloudflare 账号："
            for j in $(seq 1 "$CF_ACCOUNT_COUNT"); do
                local token_preview
                token_preview=$(grep 'api_token' \
                    "${CF_CONFIG_DIR}/cf_account_${j}.ini" 2>/dev/null | \
                    awk '{print $3}' | cut -c1-12)
                echo "    [${j}] ${token_preview}..."
            done
            read -rp "  使用第几个 CF 账号？[1-${CF_ACCOUNT_COUNT}]: " cf_idx
            cf_idx="${cf_idx:-1}"
        fi

        link_domain_to_cf_account "$root_domain" "$cf_idx"
    done
}

# ════════════════════════════════════════════════════════════
# 证书状态
# ════════════════════════════════════════════════════════════

# ── 保存证书请求状态 ─────────────────────────────────────────
save_cert_request_status() {
    mkdir -p "$CF_CONFIG_DIR"
    chmod 700 "$CF_CONFIG_DIR"

    local tmp_file="${CF_CERT_STATUS_FILE}.tmp.$$"

    {
        echo "# Auto-generated by xray-nginx-deploy cert module"
        # 逐行写入普通文本，不用 declare -p，避免 source 时执行恶意代码
        echo "# --- CERT_SUCCESS_ROOTS ---"
        for _item in "${CERT_SUCCESS_ROOTS[@]}"; do echo "$_item"; done
        echo "# --- END CERT_SUCCESS_ROOTS ---"
        echo "# --- CERT_RENEWED_ROOTS ---"
        for _item in "${CERT_RENEWED_ROOTS[@]}"; do echo "$_item"; done
        echo "# --- END CERT_RENEWED_ROOTS ---"
        echo "# --- CERT_EXISTING_ROOTS ---"
        for _item in "${CERT_EXISTING_ROOTS[@]}"; do echo "$_item"; done
        echo "# --- END CERT_EXISTING_ROOTS ---"
        echo "# --- CERT_FAILED_ROOTS ---"
        for _item in "${CERT_FAILED_ROOTS[@]}"; do echo "$_item"; done
        echo "# --- END CERT_FAILED_ROOTS ---"
        echo "# --- FAILED_CF_ACCOUNTS ---"
        for _item in "${FAILED_CF_ACCOUNTS[@]}"; do echo "$_item"; done
        echo "# --- END FAILED_CF_ACCOUNTS ---"
    } > "$tmp_file" || { rm -f "$tmp_file"; return 1; }

    chmod 600 "$tmp_file" 2>/dev/null || true
    mv -f "$tmp_file" "$CF_CERT_STATUS_FILE" || { rm -f "$tmp_file"; return 1; }
}

# ── 加载证书请求状态 ─────────────────────────────────────────
load_cert_request_status() {
    CERT_SUCCESS_ROOTS=()
    CERT_RENEWED_ROOTS=()
    CERT_EXISTING_ROOTS=()
    CERT_FAILED_ROOTS=()
    FAILED_CF_ACCOUNTS=()

    [[ -f "$CF_CERT_STATUS_FILE" ]] || return 1

    local _section=""
    while IFS= read -r _line || [[ -n "$_line" ]]; do
        [[ -z "$_line" ]] && continue

        case "$_line" in
            "# --- CERT_SUCCESS_ROOTS ---")
                _section="SUCCESS"; continue ;;
            "# --- END CERT_SUCCESS_ROOTS ---")
                _section=""; continue ;;
            "# --- CERT_RENEWED_ROOTS ---")
                _section="RENEWED"; continue ;;
            "# --- END CERT_RENEWED_ROOTS ---")
                _section=""; continue ;;
            "# --- CERT_EXISTING_ROOTS ---")
                _section="EXISTING"; continue ;;
            "# --- END CERT_EXISTING_ROOTS ---")
                _section=""; continue ;;
            "# --- CERT_FAILED_ROOTS ---")
                _section="FAILED"; continue ;;
            "# --- END CERT_FAILED_ROOTS ---")
                _section=""; continue ;;
            "# --- FAILED_CF_ACCOUNTS ---")
                _section="CF"; continue ;;
            "# --- END FAILED_CF_ACCOUNTS ---")
                _section=""; continue ;;
        esac

        [[ "$_line" == "#"* ]] && continue

        case "$_section" in
            SUCCESS) CERT_SUCCESS_ROOTS+=("$_line") ;;
            RENEWED) CERT_RENEWED_ROOTS+=("$_line") ;;
            EXISTING) CERT_EXISTING_ROOTS+=("$_line") ;;
            FAILED) CERT_FAILED_ROOTS+=("$_line") ;;
            CF) FAILED_CF_ACCOUNTS+=("$_line") ;;
        esac
    done < "$CF_CERT_STATUS_FILE"

    return 0
}

# ── 汇总展示证书请求结果 ─────────────────────────────────────
show_cert_request_summary() {
    local _v
    for _v in CERT_SUCCESS_ROOTS CERT_RENEWED_ROOTS CERT_EXISTING_ROOTS CERT_FAILED_ROOTS FAILED_CF_ACCOUNTS; do
        declare -p "$_v" >/dev/null 2>&1 || declare -g -a "$_v=()"
    done
    echo ""
    log_info "证书处理结果："

    if [[ ${#CERT_SUCCESS_ROOTS[@]} -gt 0 ]]; then
        echo "  本次申请成功："
        for root_domain in "${CERT_SUCCESS_ROOTS[@]}"; do
            echo "    *.${root_domain}"
        done
    fi

    if [[ ${#CERT_RENEWED_ROOTS[@]} -gt 0 ]]; then
        echo "  本次续期成功："
        for root_domain in "${CERT_RENEWED_ROOTS[@]}"; do
            echo "    *.${root_domain}"
        done
    fi

    if [[ ${#CERT_EXISTING_ROOTS[@]} -gt 0 ]]; then
        echo "  已存在并跳过："
        for root_domain in "${CERT_EXISTING_ROOTS[@]}"; do
            echo "    *.${root_domain}"
        done
    fi

    if [[ ${#CERT_FAILED_ROOTS[@]} -gt 0 ]]; then
        echo "  申请失败："
        for root_domain in "${CERT_FAILED_ROOTS[@]}"; do
            echo "    *.${root_domain}"
        done
    fi

    if [[ ${#FAILED_CF_ACCOUNTS[@]} -gt 0 ]]; then
        local -A seen_failed_accounts=()
        echo "  需要检查的 CF 账号（对应 domain ini 文件）："
        for root_domain in "${FAILED_CF_ACCOUNTS[@]}"; do
            [[ -n "${seen_failed_accounts[$root_domain]:-}" ]] && continue
            seen_failed_accounts["$root_domain"]=1
            local _ini_base _ini_file
            _ini_base=$(domain_to_ini_name "$root_domain")
            _ini_file="${CF_CONFIG_DIR}/domain_${_ini_base}.ini"
            echo "    *.${root_domain} → ${_ini_file}"
        done
    fi
}

# ════════════════════════════════════════════════════════════
# 证书申请
# ════════════════════════════════════════════════════════════

# ── 检查已有证书 ─────────────────────────────────────────────
check_existing_certs() {
    log_step "检查已有证书..."

    CERT_EXISTING_ROOTS=()
    local all_exist=true
    local checked_roots=()

    if [[ ${#ALL_DOMAINS[@]} -eq 0 ]]; then
        log_warn "未找到有效域名配置，不能跳过证书申请"
        return 1
    fi

    for domain in "${ALL_DOMAINS[@]}"; do
        local root_domain
        root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')

        local already=false
        for r in "${checked_roots[@]}"; do
            [[ "$r" == "$root_domain" ]] && already=true && break
        done
        $already && continue
        checked_roots+=("$root_domain")

        if [[ -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
            local expiry
            expiry=$(openssl x509 \
                -enddate -noout \
                -in "/etc/letsencrypt/live/${root_domain}/fullchain.pem" \
                2>/dev/null | cut -d= -f2)
            log_info "证书已存在: *.${root_domain} (到期: ${expiry})"
            if ! openssl x509 -checkend 604800 -noout \
                -in "/etc/letsencrypt/live/${root_domain}/fullchain.pem" >/dev/null 2>&1; then
                log_warn "证书 7 天内到期或已过期，需续期: *.${root_domain}"
                all_exist=false
            fi
            CERT_EXISTING_ROOTS+=("$root_domain")
        else
            log_warn "证书不存在: *.${root_domain}"
            all_exist=false
        fi
    done

    $all_exist && return 0 || return 1
}

# ── 申请证书 ─────────────────────────────────────────────────
request_certificates() {
    log_step "开始申请 SSL 证书..."

    CERT_SUCCESS_ROOTS=()
    CERT_RENEWED_ROOTS=()
    CERT_EXISTING_ROOTS=()
    CERT_FAILED_ROOTS=()
    FAILED_CF_ACCOUNTS=()

    declare -gA ROOT_DOMAIN_DONE=()

    for domain in "${ALL_DOMAINS[@]}"; do
        local root_domain
        root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')

        # 同根域名只处理一次（无论成功还是失败）
        if [[ -n "${ROOT_DOMAIN_DONE[$root_domain]:-}" ]]; then
            log_info "*.${root_domain} 已处理，跳过 $domain"
            continue
        fi

        # 直接从 domain ini 文件获取凭证路径，不再依赖任何映射数组
        local ini_file
        ini_file=$(get_domain_ini "$root_domain")

        # 已有证书：7 天内到期/已过期先续期，否则跳过
        if [[ -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
            if ! openssl x509 -checkend 604800 -noout \
                -in "/etc/letsencrypt/live/${root_domain}/fullchain.pem" >/dev/null 2>&1; then
                log_warn "证书 7 天内到期或已过期，执行续期: *.${root_domain}"
                if certbot renew --cert-name "$root_domain" --non-interactive; then
                    log_info "证书续期成功: *.${root_domain}"
                    CERT_RENEWED_ROOTS+=("$root_domain")
                else
                    log_error "证书续期失败: *.${root_domain}"
                    CERT_FAILED_ROOTS+=("$root_domain")
                fi
            else
                log_info "证书已存在，跳过: *.${root_domain}"
                CERT_EXISTING_ROOTS+=("$root_domain")
            fi
            ROOT_DOMAIN_DONE["$root_domain"]="existing"
            save_state "CERT_PATH_${root_domain//./_}" "/etc/letsencrypt/live/${root_domain}"
            continue
        fi

        log_info "申请证书: *.${root_domain}"
        log_info "使用凭证: $ini_file"

        local attempt=0 max_attempts=3 certbot_output certbot_rc
        while (( attempt < max_attempts )); do
            ((attempt++))
            log_info "证书申请尝试 ${attempt}/${max_attempts}: *.${root_domain}"

            # 显式指定 ECDSA P-384：certbot 新版默认 P-256 叶子，Apple/Chrome
            # 2027-03-15 起封锁 P-256 的 CA 密钥且敦促停发 P-256 叶子；
            # P-384 与 LE 的 YE 中间链同曲线，不受影响。
            if certbot_output=$(certbot certonly \
                --dns-cloudflare \
                --dns-cloudflare-credentials "$ini_file" \
                --dns-cloudflare-propagation-seconds 30 \
                --key-type ecdsa \
                --elliptic-curve secp384r1 \
                -d "${root_domain}" \
                -d "*.${root_domain}" \
                --email "admin@${root_domain}" \
                --agree-tos \
                --non-interactive \
                --expand 2>&1); then
                certbot_rc=0
            else
                certbot_rc=$?
            fi

            while IFS= read -r line; do
                echo "  $line"
            done <<< "$certbot_output"

            if [[ $certbot_rc -eq 0 && -f "/etc/letsencrypt/live/${root_domain}/fullchain.pem" ]]; then
                log_info "证书申请成功: *.${root_domain} (第 ${attempt} 次尝试)"
                CERT_SUCCESS_ROOTS+=("$root_domain")
                ROOT_DOMAIN_DONE["$root_domain"]="success"
                save_state "CERT_PATH_${root_domain//./_}" "/etc/letsencrypt/live/${root_domain}"
                break
            fi

            # ── 检测 LE 限流 ─────────────────────────────────
            local rate_limit_hint=""
            if echo "$certbot_output" | grep -qi "too many certificates already issued\|rate limit"; then
                rate_limit_hint="Let's Encrypt 限流：该域名本周已申请超过 5 张重复证书，请等待 7 天后重试。"
            elif echo "$certbot_output" | grep -qi "too many failed authorizations\|too many invalid"; then
                rate_limit_hint="Let's Encrypt 限流：一小时内有过多失败验证，已被暂停。请等待 1 小时后重试。"
            elif echo "$certbot_output" | grep -qi "too many registrations\|too many accounts\|too many new orders"; then
                rate_limit_hint="Let's Encrypt 限流：请求频率过高。请等待一段时间后重试。"
            elif echo "$certbot_output" | grep -qi "429"; then
                rate_limit_hint="HTTP 429 检测到限流响应，可能是 Let's Encrypt 或 Cloudflare 触发了频率限制。"
            fi

            if (( attempt >= max_attempts )); then
                log_error "证书申请失败: ${root_domain}（已重试 ${max_attempts} 次）"
                log_warn "certbot 退出码: ${certbot_rc}"
                CERT_FAILED_ROOTS+=("$root_domain")
                FAILED_CF_ACCOUNTS+=("$root_domain")
                ROOT_DOMAIN_DONE["$root_domain"]="failed"
                if [[ -n "$rate_limit_hint" ]]; then
                    log_error "${rate_limit_hint}"
                fi
                log_warn "请检查："
                echo "  1. 域名是否在该CF账号下: ${ini_file}"
                echo "  2. API Token 是否有 Zone:DNS:Edit 权限"
                echo "  3. 域名是否已添加到CF"
                echo "  4. 上面 certbot 输出中的具体报错"
            elif [[ -n "$rate_limit_hint" ]]; then
                log_error "检测到限流，不再重试: ${rate_limit_hint}"
                CERT_FAILED_ROOTS+=("$root_domain")
                FAILED_CF_ACCOUNTS+=("$root_domain")
                ROOT_DOMAIN_DONE["$root_domain"]="failed"
                break
            else
                log_warn "证书申请失败（退出码: ${certbot_rc}），60秒后重试..."
                sleep 60
            fi
        done
    done

    save_cert_request_status
    show_cert_request_summary
}

# ── 存量证书曲线迁移：P-256 → P-384 ─────────────────────────
# Apple/Chrome 2027-03-15 起封锁 P-256 的 CA 密钥，P-256 叶子虽未封但
# 已被明确敦促停发。把存量 ECDSA 证书的 renewal 配置改到 secp384r1，
# 下次自动续期即签发 P-384 叶子：无需立即重签、不占 LE 限流额度。
migrate_renewal_curve_p384() {
    local conf changed=0
    for conf in /etc/letsencrypt/renewal/*.conf; do
        [[ -f "$conf" ]] || continue
        # RSA 证书不涉及 P-256，跳过（key_type 缺省时新版 certbot 默认 ecdsa）
        if grep -qE '^[[:space:]]*key_type[[:space:]]*=[[:space:]]*rsa' "$conf"; then
            continue
        fi
        if grep -qE '^[[:space:]]*elliptic_curve[[:space:]]*=[[:space:]]*secp384r1' "$conf"; then
            continue
        fi
        if ! cp -a "$conf" "${conf}.bak-$(date +%Y%m%d%H%M%S)"; then
            log_warn "renewal 配置备份失败，跳过曲线迁移: $conf"
            continue
        fi
        if grep -qE '^[[:space:]]*elliptic_curve[[:space:]]*=' "$conf"; then
            sed -i -E 's|^[[:space:]]*elliptic_curve[[:space:]]*=.*|elliptic_curve = secp384r1|' "$conf" || true
        else
            sed -i '/^\[renewalparams\]/a elliptic_curve = secp384r1' "$conf" || true
        fi
        if grep -qE '^[[:space:]]*elliptic_curve[[:space:]]*=[[:space:]]*secp384r1' "$conf"; then
            log_info "renewal 曲线已迁移到 P-384（下次续期生效）: $(basename "$conf")"
            changed=1
        else
            log_warn "renewal 曲线迁移未生效，请手动检查: $conf"
        fi
    done
    if [[ "$changed" == "1" ]]; then
        log_info "存量证书将在下次自动续期时换成 P-384 叶子"
    fi
}

# ── 配置自动续期 ─────────────────────────────────────────────
setup_auto_renew() {
    log_step "配置证书自动续期..."

    migrate_renewal_curve_p384

    mkdir -p /etc/letsencrypt/renewal-hooks/deploy

    cat > /etc/letsencrypt/renewal-hooks/deploy/xray-nginx-deploy-reload.sh << 'HOOK'
#!/bin/bash
# renew hook: reload services to pick up updated LetsEncrypt certs
systemctl reload  nginx    2>/dev/null && echo "nginx reloaded"     || true
systemctl restart xray     2>/dev/null && echo "xray restarted"     || true
systemctl restart sing-box 2>/dev/null && echo "sing-box restarted" || true
HOOK
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/xray-nginx-deploy-reload.sh
    # 清理旧版本遗留的重复 hook（功能已被上面的脚本覆盖）
    rm -f /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

    # 系统包自带 timer 优先：RHEL/EPEL 是 certbot-renew.timer，
    # Debian/Ubuntu 是 certbot.timer；都没有才回落到 crontab。
    if systemctl enable --now certbot-renew.timer >/dev/null 2>&1; then
        crontab -l 2>/dev/null | grep -v certbot | crontab - || true
        log_info "自动续期配置完成（使用 certbot-renew.timer）"
        log_info "可用 systemctl list-timers | grep certbot 查看续期计划"
    elif systemctl enable --now certbot.timer >/dev/null 2>&1; then
        crontab -l 2>/dev/null | grep -v certbot | crontab - || true
        log_info "自动续期配置完成（使用 certbot.timer）"
        log_info "可用 systemctl list-timers | grep certbot 查看续期计划"
    else
        (crontab -l 2>/dev/null | grep -v certbot; \
         echo "0 3 * * * $(command -v certbot || echo /usr/bin/certbot) renew --quiet") | crontab -
        log_info "自动续期配置完成（每天凌晨3点检查）"
    fi
}

# ── 域名→文件名转换 ─────────────────────────────────────────
domain_to_ini_name() {
    echo "$1" | tr '.' '_'
}

# ── 扫描所有 CF 账号文件 ─────────────────────────────────────
# 兼容新旧两种格式：<root>.ini（新）+ cf_account_N.ini（旧）
_scan_cf_account_files() {
    local f base
    for f in "${CF_CONFIG_DIR}"/*.ini; do
        [[ -f "$f" ]] || continue
        base=$(basename "$f")
        case "$base" in
            domain_*|cert_request*) ;;
            *) echo "$f" ;;
        esac
    done
}

_cf_ini_token() {
    grep 'dns_cloudflare_api_token' "$1" 2>/dev/null | cut -d= -f2 | tr -d ' '
}

_cf_tokens_match() {
    local left="$1" right="$2"
    local left_token right_token
    [[ -f "$left" && -f "$right" ]] || return 1
    left_token=$(_cf_ini_token "$left")
    right_token=$(_cf_ini_token "$right")
    [[ -n "$left_token" && "$left_token" == "$right_token" ]]
}

# ── 根据根域名反查 CF 账号 ───────────────────────────────────
get_cf_account_by_domain() {
    local input_domain="$1"
    local root_domain
    root_domain=$(echo "$input_domain" | awk -F. '{print $(NF-1)"."$NF}')

    local matched_file=""
    local cf_dir="${CF_CONFIG_DIR}"

    # 新格式：直接按根域名查找 <root_with_underscores>.ini
    local filebase
    filebase=$(domain_to_ini_name "$root_domain")
    if [[ -f "${cf_dir}/${filebase}.ini" ]]; then
        echo "${cf_dir}/${filebase}.ini"
        return
    fi

    # 旧格式兼容：扫描 cf_account_*.ini + domain_map.conf 的 CF_ACCOUNT_N 条目
    for ini in "${cf_dir}"/cf_account_*.ini; do
        [[ -f "$ini" ]] || continue
        # 跳过新格式文件（已检查过或非编号文件）
        local bname
        bname=$(basename "$ini" .ini | sed 's/^cf_account_//')
        [[ "$bname" =~ ^[0-9]+$ ]] || continue
        local idx="$bname"
        local mapped_domains
        mapped_domains=$(grep "^CF_ACCOUNT_${idx}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null \
            | cut -d= -f2- | tr -d "'\"")
        for d in $mapped_domains; do
            local r
            r=$(echo "$d" | awk -F. '{print $(NF-1)"."$NF}')
            if [[ "$r" == "$root_domain" ]]; then
                matched_file="$ini"
                break 2
            fi
        done
    done

    echo "$matched_file"
}

# ── 本机公网 IPv4（best-effort；全空则跳过"指向本机"标注）───
_cf_self_ipv4() {
    curl -fsSL -4 --connect-timeout 3 --max-time 4 https://api.ipify.org 2>/dev/null \
        || curl -fsSL -4 --connect-timeout 3 --max-time 4 https://ip.sb 2>/dev/null \
        || hostname -I 2>/dev/null | awk '{print $1}'
}

# ── 本机公网 IPv6（best-effort；无 v6 路由则回退本机全局地址，均可空）───
_cf_self_ipv6() {
    curl -fsSL -6 --connect-timeout 3 --max-time 4 https://api.ipify.org 2>/dev/null \
        || curl -fsSL -6 --connect-timeout 3 --max-time 4 https://ip.sb 2>/dev/null \
        || { ip -o -6 addr show scope global 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1; }
}

# ── CF 线上域名盘点（只读，best-effort）─────────────────────
# 枚举各去重 token 的 zones + A/AAAA 子记录，把**未登记**域按可用性分类写入
# 模块级缓冲 _CF_*（不打印清单——展示由 print_domain_protocol_overview 统一负责）。
# 已登记 = DOMAIN_REGISTRY + 各槽位非空标量；已登记项只计 _found_reg 防误报。
# 分类：proxied 且指向本机 → CDN 域候选；灰云且指向本机 → 直连/Reality 自建候选
#      （v4/v6 都算"本机"，修复旧版仅比 IPv4 致自指 AAAA 误报他处的 bug）；
#       其余 → 他处/托管（不可用）。纯只读：不改 state、不读 stdin、恒返回 0；
#       网络/权限失败一律降级 log_warn 并 continue，绝不影响 refresh 修复/级联。
# 注：本函数是 refresh_domain_assignments 的首个网络调用，逐调用超时封顶。
# JSON 解析为 grep-only（repo 无 jq），字段序已按活体响应锁定；若 CF 变更
# 字段序只会退化为空/部分清单，不会崩溃。
_CF_SPARE_GREY=()      # 未登记 · 灰云直指本机 → 直连/Reality 自建域候选
_CF_SPARE_PROXIED=()   # 未登记 · CDN代理指向本机 → CDN 域候选
_CF_OTHER_UNREG=()     # 其它未登记（指向他处 / Worker 托管等，不可自动用）
_CF_SCAN_OK=0          # 1 = 本次盘点实际读到 ≥1 个 zone（区分"扫过但无未登记"与"没扫"）
scan_cf_domain_inventory() {
    (( ${CF_SCAN_OFF:-0} )) && return 0
    _CF_SPARE_GREY=(); _CF_SPARE_PROXIED=(); _CF_OTHER_UNREG=(); _CF_SCAN_OK=0

    # ── 去重枚举账号（按 token 值，首个文件 basename 作显示名，永不打印 token）
    local -a _acct_tokens=() _acct_labels=()
    local _seen=" " f token
    for f in $(_scan_cf_account_files); do
        token=$(_cf_ini_token "$f")
        [[ -z "$token" ]] && continue
        if [[ " ${_seen} " != *" ${token} "* ]]; then
            _seen+=" ${token} "
            _acct_tokens+=("$token")
            _acct_labels+=("$(basename "$f" .ini)")
        fi
    done

    if (( ${#_acct_tokens[@]} == 0 )); then
        log_info "  未配置 Cloudflare 账号，跳过自动盘点"
        return 0
    fi

    # 已登记集合 = DOMAIN_REGISTRY + 各槽位非空标量（空格包裹便于子串判含）
    local _known=" $(get_state "DOMAIN_REGISTRY" "") "
    local _slot
    for _slot in XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN \
                 ANYTLS_DOMAIN NAIVE_DOMAIN HYSTERIA2_DOMAIN; do
        [[ -n "${!_slot:-}" ]] && _known+=" ${!_slot} "
    done
    local _self_ip
    _self_ip="$(_cf_self_ipv4) $(_cf_self_ipv6)"

    local i p rc body _tp _tmp _line _zn _zid _name _ty _ct _px _reg
    for i in "${!_acct_tokens[@]}"; do
        local _tok="${_acct_tokens[$i]}" _label="${_acct_labels[$i]}"
        local -a _zone_ids=() _zone_names=()
        _reg=0

        # ── zones（分页 ≤2 防御；实际各 token 通常 1-2 个 zone）
        p=1; _tp=1; rc=0; body=""
        while (( p <= 2 )); do
            body=$(_cf_api_get "$_tok" "zones?per_page=50&page=${p}") || rc=$?
            if (( rc == 2 )); then
                log_warn "    账号 [${_label}]: Cloudflare 网络请求失败（超时/5xx），跳过该账号"
                _reg=-1; break
            elif (( rc == 1 )); then
                log_warn "    账号 [${_label}]: Token 无效或无权读取 Zone 列表，跳过"
                _reg=-1; break
            fi
            if (( p == 1 )); then
                _tp=$(echo "$body" | grep -oE '"total_pages":[0-9]+' | head -1 | cut -d: -f2)
                [[ "$_tp" =~ ^[0-9]+$ ]] || _tp=1
            fi
            while IFS= read -r _line; do
                [[ -z "$_line" ]] && continue
                echo "$_line" | grep -q '"status":"active"' || continue
                (( ${#_zone_ids[@]} < 10 )) || break
                _zid=$(echo "$_line" | sed -E 's/.*"id":"([^"]+)".*/\1/')
                _zn=$(echo "$_line" | sed -E 's/.*"name":"([^"]+)".*/\1/')
                _zone_ids+=("$_zid"); _zone_names+=("$_zn")
            done < <(echo "$body" | grep -oE '"id":"[^"]+","name":"[^"]+","status":"[^"]+"')
            (( p >= _tp )) && break
            (( p++ ))
        done
        (( _reg == -1 )) && continue
        if (( ${#_zone_ids[@]} == 0 )); then
            log_info "  可读 0 个 Zone，跳过该账号"
            continue
        fi

        # ── 逐 zone 拉 A/AAAA 记录并分组打印（先已登记、后未登记）──
        local z
        for z in "${!_zone_ids[@]}"; do
            local _zid2="${_zone_ids[$z]}" _zn2="${_zone_names[$z]}"
            local -a _u_name=() _u_content=() _u_proxied=()
            local u _found_reg=0 _name_shown=" "
            p=1; _tp=1; rc=0; body=""
            while (( p <= 3 )); do
                body=$(_cf_api_get "$_tok" "zones/${_zid2}/dns_records?per_page=100&page=${p}") || rc=$?
                if (( rc == 2 )); then
                    log_warn "      Zone ${_zn2}: 记录请求网络失败，跳过该 Zone"
                    _zid2=skip; break
                elif (( rc == 1 )); then
                    log_warn "      Zone ${_zn2}: 无权读取记录（403/4xx），跳过"
                    _zid2=skip; break
                fi
                if (( p == 1 )); then
                    _tp=$(echo "$body" | grep -oE '"total_pages":[0-9]+' | head -1 | cut -d: -f2)
                    [[ "$_tp" =~ ^[0-9]+$ ]] || _tp=1
                fi
                while IFS= read -r _line; do
                    [[ -z "$_line" ]] && continue
                    _name=$(echo "$_line" | sed -E 's/.*"name":"([^"]+)".*/\1/')
                    # apex（name==zone）与通配（*.zone）子记录跳过——zone 已作标题
                    [[ "$_name" == "${_zn2}" || "$_name" == \** ]] && continue
                    _ty=$(echo "$_line" | sed -E 's/.*"type":"([^"]+)".*/\1/')
                    _ct=$(echo "$_line" | sed -E 's/.*"content":"([^"]*)".*/\1/')
                    _px=$(echo "$_line" | sed -E 's/.*"proxied":(true|false).*/\1/')
                    # 同主机常有 A + AAAA 两条：只保留首见（实测 CF 先 A 后 AAAA，A 作权威）
                    [[ " ${_name_shown} " == *" ${_name} "* ]] && continue
                    _name_shown+="${_name} "
                    if [[ " ${_known} " == *" ${_name} "* ]]; then
                        _found_reg=1   # 已登记：仅计防误报，清单由协议一览统一展示
                    else
                        _u_name+=("$_name"); _u_content+=("$_ct"); _u_proxied+=("$_px")
                    fi
                done < <(echo "$body" | grep -oE '"name":"[^"]+","type":"(A|AAAA)","content":"[^"]*","proxiable":(true|false),"proxied":(true|false)')
                (( p >= _tp )) && break
                (( p++ ))
            done
            [[ "$_zid2" == "skip" ]] && continue
            _CF_SCAN_OK=1   # 读到 ≥1 个 zone 且未跳过
            # 未登记组按可用性进全局缓冲（v4/v6 指向本机均算，展示在协议一览）
            for u in "${!_u_name[@]}"; do
                if [[ -n "$_self_ip" && " ${_self_ip} " == *" ${_u_content[$u]} "* ]]; then
                    if [[ "${_u_proxied[$u]}" == "true" ]]; then
                        _CF_SPARE_PROXIED+=("${_u_name[$u]}")
                    else
                        _CF_SPARE_GREY+=("${_u_name[$u]}")
                    fi
                else
                    _CF_OTHER_UNREG+=("${_u_name[$u]}")
                fi
            done
            # 该 zone 存在但 A/AAAA 一条都没解析到 → 响应结构可能变化
            if (( ${#_u_name[@]} == 0 && _found_reg == 0 )); then
                log_warn "      Zone ${_zn2}: 未解析到任何 A/AAAA 子记录（响应结构可能变化）"
            fi
        done
    done
    return 0
}

# ── 协议 ↔ 域名 一览（纯本地，不碰网络）────────────────────
# 用户一屏看清三问：①哪个域分给哪个协议 ②剩下多少个空闲未分配 ③哪些协议没域。
# 7 槽位读 state 标量；空槽里 Reality 两槽若仍在借公共 SNI（REALITY_SNI/
# XHTTP_REALITY_SNI 非空）算"缺口"——协议在跑，补域=切自建，可自动无痛。
# 空闲/其它未登记清单读 scan_cf_domain_inventory 填好的 _CF_* 模块级缓冲。
print_domain_protocol_overview() {
    echo ""
    log_info "协议 ↔ 域名 一览："

    # 行序**刻意与配置表一致**（edit_nodes.py 的 data 常量：xhttp / grpc /
    # xhttp-reality / reality / AnyTLS / Hysteria2 / Naiveproxy），下面的「表行」
    # 列就是那张表 1-7 行的行号 —— 用户看一眼就知道该改哪一行，不用在两张表之间对名字。
    # （打印序原为 Reality 在前、vless-xhttp-reality 在后，与表相反，已按表序调整。）
    local -a _rows=(
        "VLESS-XHTTP|XHTTP_DOMAIN|"
        "gRPC-CDN|GRPC_DOMAIN|"
        "vless-xhttp-reality|XHTTP_REALITY_DOMAIN|XHTTP_REALITY_SNI"
        "vless-reality|REALITY_DOMAIN|REALITY_SNI"
        "AnyTLS|ANYTLS_DOMAIN|"
        "Hysteria2|HYSTERIA2_DOMAIN|"
        "NaiveProxy|NAIVE_DOMAIN|"
    )
    # 域 → 被多少槽位占用（同域多槽共用时标注）
    local -A _usage=()
    local _r _v _d
    for _r in "${_rows[@]}"; do
        _v="${_r#*|}"; _v="${_v%%|*}"
        _d=$(get_state "$_v" "")
        [[ -n "$_d" ]] && _usage[$_d]=$(( ${_usage[$_d]:-0} + 1 ))
    done

    local -a _unconf=()
    local _label _rest _var _snk _sni _note _row_no
    # 表格先攒进数组、再一次性交给 render_table：**不能**写成 `{ ... } | render_table`——
    # 那会让整个生成循环跑在子 shell 里，`_unconf+=()` 出了管道就没了（下面「尚未配置」
    # 那行提示会永远为空）。同理各 printf 都是命令替换，只影响自身。
    # 空槽**留空白**、不填 "(未配置)" 之类的占位字（2026-09-30 用户原话：
    # 「即使没有配置相关域名和选项你可以显示空白」）—— 表格按行看的是「有没有域」，
    # 空白最直观；哪个协议没配由表尾那行 WARN 汇总，不必在格子里重复。
    local -a _body=()
    _body+=("$(printf '表行\x01%s\x01%s\x01%s' "协议槽位" "域名 / 当前 SNI" "备注")")
    _body+=("__RT_SEP__")
    _row_no=0
    for _r in "${_rows[@]}"; do
        _row_no=$(( _row_no + 1 ))
        _label="${_r%%|*}"; _rest="${_r#*|}"
        _var="${_rest%%|*}"; _snk="${_rest#*|}"
        _d=$(get_state "$_var" "")
        if [[ -n "$_d" ]]; then
            _note="✓"
            (( ${_usage[$_d]:-0} > 1 )) && _note="✓ 共用"
            _body+=("$(printf '%s\x01%s\x01%s\x01%s' "$_row_no" "$_label" "$_d" "$_note")")
        else
            _sni=""
            [[ -n "$_snk" ]] && _sni=$(get_state "$_snk" "")
            if [[ -n "$_sni" ]]; then
                # Reality 槽借公共大站 SNI = 合法配置态，非缺口；自建与否由配置表第 3/4 行
                # 决定（见 collect_reality_params）。域名列留空白（本槽确实没有自有域），
                # SNI 放备注列，信息不丢。
                _body+=("$(printf '%s\x01%s\x01%s\x01%s' "$_row_no" "$_label" "" "借公共 ${_sni}")")
            else
                _body+=("$(printf '%s\x01%s\x01%s\x01' "$_row_no" "$_label" "")")
                _unconf+=("$_label")
            fi
        fi
    done
    # 行宽 = 2(缩进)+1(|)+Σ(列宽+3)+1(|) = 4+64+9+2 = 79 列，刻意压在 80 列终端内 ——
    # 终端一旦把表格折行就全废了（带边框后每列要多占 3 个字符，故比无边框时收窄了）。
    # 域名 列只需容下域名本身（SNI 挪去备注），备注列容下「借公共 <最长域名>」；
    # 真超出也只是该格折一行，边框不会破（render_table 的 wrapcell）。
    printf '%s\n' "${_body[@]}" | render_table "6,14,20,24"

    echo ""
    log_info "上表「表行」= 配置表（「域名与证书 → 申请证书/配置表 → 配置域名表」）里同一行的行号，两表行序一致"
    log_info "  新增/修改域名：「域名与证书 → 申请证书/配置表 → 配置域名表」直接改对应行；第 8-10 行是备用空行，填了会自动入册"
    log_info "  Reality 想从「借公共」改「自建」：在表第 3/4 行填一个自有域名（留空 = 借公共）"

    # 注册表里已登记却未挂任何协议标签的域
    local _reg _sfx _protos _domain
    _reg=$(get_state "DOMAIN_REGISTRY" "")
    local -a _orphan=()
    for _domain in $_reg; do
        _sfx=$(echo "$_domain" | tr '.' '_')
        _protos=$(get_state "DOMAIN_PROTO_${_sfx}" "")
        [[ -z "$_protos" ]] && _orphan+=("$_domain")
    done
    if (( ${#_orphan[@]} > 0 )); then
        echo ""
        log_warn "已注册但未挂任何协议：${_orphan[*]}（不占协议槽，需手动分配）"
    fi

    # 汇总（Reality 借公共 SNI 不再视为缺口；未配置槽位由下方 _unconf 单独提示）
    log_info "未分配空闲域名：$(( ${#_CF_SPARE_GREY[@]} + ${#_CF_SPARE_PROXIED[@]} )) 个"
    if (( ${#_CF_SPARE_GREY[@]} > 0 )); then
        printf "    灰云直指本机（可作直连 / Reality 自建）：%s\n" "${_CF_SPARE_GREY[*]}"
    fi
    if (( ${#_CF_SPARE_PROXIED[@]} > 0 )); then
        printf "    CDN 代理指向本机（可作 CDN 域）：%s\n" "${_CF_SPARE_PROXIED[*]}"
    fi
    if (( ${#_CF_OTHER_UNREG[@]} > 0 )); then
        echo ""
        log_warn "CF 上其它未登记记录（指向他处 / Worker 托管等，不可自动用）：${_CF_OTHER_UNREG[*]}"
    fi
    if (( ${#_CF_SPARE_GREY[@]} == 0 && ${#_CF_SPARE_PROXIED[@]} == 0 && ${#_CF_OTHER_UNREG[@]} == 0 )); then
        if (( _CF_SCAN_OK )); then
            echo ""
            log_info "CF 盘点：未发现未登记 / 空闲域名（账号内记录已全部入册）"
        fi
    fi
    # 未配置的协议槽（无域也无借 SNI）——非"缺域"，需走各自配置菜单
    if (( ${#_unconf[@]} > 0 )); then
        echo ""
        log_warn "以下协议尚未配置（无域名也无借公共 SNI）：${_unconf[*]}——请走其配置菜单"
    fi
}

# ── Reality 自建域预分配（配置表刷新流程的预分配环节，只 earmark 不设 SNI）────────
# 职责（2026-09-06 职责反转）：仅把「可作自建 SNI 的直连域」预指派给某个仍借公共
# SNI 的 Reality 槽（写 *_PREALLOC 键，advisory）。不挂 reality 标签、不改 *_DOMAIN、
# 不触发 diff/级联——真正切换 SNI 来源在「协议服务 → Xray → 配置/重新配置」（SNI 真分配）。
# 候选 = [当前预分配优先] + [其它真正可自建空闲直连域]，名额判定与 Xray 配置/重新配置共用
# _reality_own_candidates（xray 模块）。无候选 → 打步骤指引；两槽都自建 → return 0。
offer_reality_preassign() {
    # 候选过滤依赖 xray 模块的 reality 域能力函数；本菜单可能仅载 cert → 按需补载
    if ! declare -F _reality_own_candidates >/dev/null 2>&1; then
        declare -F load_module >/dev/null 2>&1 && load_module xray >/dev/null 2>&1 || true
    fi
    if ! declare -F _reality_own_candidates >/dev/null 2>&1; then
        log_warn "Reality 域能力函数不可用（xray 模块加载失败），跳过预分配"
        return 0
    fi

    echo ""
    log_info "Reality 自建域预分配（只 earmark 候选域，不切 SNI；「协议服务 → Xray → 配置/重新配置」选用自有域自建才真正切换）"
    log_info "预分配候选 = 已入册 + 灰云直连 + 已发证书 + 无 CDN/naive/anytls/另一 Reality 占用"

    local _slot_line _slot_key _rest _slot_name _slot_tag _dom_key _pre_key
    local _pre _cl _cand _count _i _sel _tgt
    for _slot_line in "REALITY|vless-reality|xray-reality" "XHTTP_REALITY|vless-xhttp-reality|xhttp-reality"; do
        _slot_key="${_slot_line%%|*}"; _rest="${_slot_line#*|}"
        _slot_name="${_rest%%|*}"; _slot_tag="${_rest##*|}"
        _dom_key="${_slot_key}_DOMAIN"; _pre_key="${_slot_key}_PREALLOC"

        # 已分配域名的槽：预分配无意义（现状即占用），跳过。
        # ⚠️ 判据优先看**配置表**（规则 1 的唯一来源）：state 派生键为空不代表该槽没域名。
        local _tbl_dom=""
        declare -F config_table_domain_for_slot >/dev/null 2>&1 \
            && _tbl_dom=$(config_table_domain_for_slot "$_slot_tag" 2>/dev/null || true)
        if [[ -n "$_tbl_dom" || -n "$(get_state "$_dom_key" "")" ]]; then
            if [[ -z "$(get_state "$_dom_key" "")" && -n "$_tbl_dom" ]]; then
                log_warn "${_slot_name} 在配置表里已有域名 ${_tbl_dom}，但 state 派生键为空 —— 已跳过预分配"
                log_warn "  请到「域名与证书 → 申请证书/配置表 → 配置域名表」（或「刷新/修复域名协议分配」）重跑一次以重建派生"
            fi
            continue
        fi

        _pre=$(get_state "$_pre_key" "")

        # 候选（stdout 每行一域）：当前预分配 usable 则排最前，其后是空闲直连候选
        local -a _cand=()
        while IFS= read -r _cl; do [[ -n "$_cl" ]] && _cand+=("$_cl"); done < <(_reality_own_candidates "$_slot_tag")

        echo ""
        if [[ -n "$_pre" ]]; then
            log_info "${_slot_name} 当前预分配: ${_pre}（「协议服务 → Xray → 配置/重新配置」启用前不改 SNI）"
        else
            log_info "${_slot_name} 未预分配"
        fi

        if (( ${#_cand[@]} == 0 && ${#_pre} == 0 )); then
            echo "  无可用自建域候选。如需让该槽用自有域自建："
            echo "    ① Cloudflare 为该域新增灰云（仅 DNS）A/AAAA 指向本机"
            echo "    ② 在「域名与证书 → 申请证书/配置表」为该域签发证书"
            echo "    ③ 重跑配置表刷新流程预分配"
            echo "    ④ 到「协议服务 → Xray → 配置/重新配置」选『用自有域自建』即切换（SNI map / 伪装站自动重建）"
            continue
        fi

        echo "  请选择该协议的预分配（不影响当前 SNI）："
        echo "    0) 不改动（默认）"
        _count=${#_cand[@]}
        _i=1
        local _cc
        for _cc in "${_cand[@]}"; do
            if [[ "$_cc" == "$_pre" ]]; then
                printf "    %d) %s（当前预分配，选此项保持）\n" "$_i" "$_cc"
            else
                printf "    %d) %s\n" "$_i" "$_cc"
            fi
            (( _i++ ))
        done
        # 仅当已有预分配时，追加「清除」项（含预分配域已不可用、未进候选的情形）
        if [[ -n "$_pre" ]]; then
            printf "    %d) 清除当前预分配（%s）\n" "$(( _count + 1 ))" "$_pre"
        fi
        _max=$(( _count + ( ${#_pre} > 0 ? 1 : 0 ) ))
        read -rp "  请选择 [0-$_max，默认0]: " _sel
        _sel="${_sel:-0}"

        if [[ "$_sel" == "0" ]]; then
            continue
        fi
        if [[ "$_sel" == "$(( _count + 1 ))" && -n "$_pre" ]]; then
            save_state "$_pre_key" ""
            log_info "已清除 ${_slot_name} 的预分配（${_pre}）"
            continue
        fi
        if (( _sel >= 1 && _sel <= _count )); then
            _tgt="${_cand[$(( _sel - 1 ))]:-}"
            if [[ -n "$_tgt" ]]; then
                save_state "$_pre_key" "$_tgt"
                log_info "已为 ${_slot_name} 预分配 ${_tgt}；到「协议服务 → Xray → 配置/重新配置」选『用自有域自建』即启用（SNI/dest→本地伪装站）"
            fi
            continue
        fi
        log_warn "无效选择 ${_sel}，跳过"
    done
    return 0
}

# ════════════════════════════════════════════════════════════
# ════════════════════════════════════════════════════════════
# Reality 槽位 SNI 来源切换（自建 ↔ 借公共），事务化
# ════════════════════════════════════════════════════════════
# 用法: apply_reality_sni_changes <slot> [<slot>...]   （目标模式见函数内注释）
#   <slot>   ∈ xray-reality（配置表第 4 行）| xhttp-reality（第 3 行）
#   <domain> 配置表分配给该槽的域（**只读参数**：本函数不改域名分配）
#   <mode>   SNI 来源：self = 用该自有域自建；public = SNI/dest 借公共大站
# 返回 0 成功；1 失败（已回滚或已中止，现场与调用前一致）
#
# 2026-10-02（规则 1）起**契约变更**：域名分配的唯一来源是「域名与证书 → 申请证书/配置表 → 配置域名表」的配置表。
# 本函数现在只做三件事：
#   ① 规则 3 冲突检测（命中即中止，一个字都不写）；
#   ② 写 ${slot}_SNI_MODE —— 唯一的持久化写入；
#   ③ 公共方向先备齐公共伪装参数（取不到即中止、不写任何东西），
#      再级联重建 nginx/xray/订阅 + 产物断言，失败回滚。
# **不再**写回配置表、不打/摘 reality 标签、不签证书 —— 旧行为会让「协议服务 → Xray → 配置/重新配置」的一次
# 选择」越权改掉 DOMAIN_PROTO / DOMAIN_PRIMARY / DOMAIN_REGISTRY。
#
# 为什么要事务：切换会动 state / nginx / xray / 订阅四处。中途失败若只停一半，会得到
# 「state 说 A、nginx 是 B、xray 是 C」。故先快照 state + /etc/nginx，任一步失败全部
# 还原；xray 侧由 _sni_switch_rollback 按还原后的 state 重建 config.json 并重启。
#
# ⚠️ 证书前置责任已转移：self 方向要求该域**已有**证书，由规则 3 的
#   _reality_sni_conflict_check 在动任何东西之前拦下并指路「域名与证书 → 申请证书/配置表 → 配置域名表」（旧代码在这里现签，
#   属「切换里签证」—— 已按要求移除）。
# ⚠️ 已知取舍（有意为之）：public 方向**不删**该域的证书 / domain_<根>.ini / nginx 块
#   （8322 落地块仍会生成并引用该证书）—— 证书按根域通配共享，删了会连坐别人的域；
#   要彻底清理请去「域名与证书 → 申请证书/配置表」的域名表停用该域。

# 只为单个域名签发证书。自建方向必须先签成功再生成 nginx —— nginx 里那个
# 自建域的 server 块要引用 /etc/letsencrypt/live/<root>/fullchain.pem，
# 证书不在就会退化成陷阱页（一次静默的「配了但不通」）。
# 复用 request_certificates 全部重试/限流识别逻辑，只把待办清单临时收窄到这一个域。
# ⚠️ 判据是**产物是否存在**，不是 request_certificates 的返回码 —— 那是
#    「一个会静默 return 0 的函数必须由调用方断言产物」的同款纪律。
_issue_cert_single() {
    local _domain="$1"
    local _root
    _root=$(echo "$_domain" | awk -F. '{print $(NF-1)"."$NF}')

    if [[ -f "/etc/letsencrypt/live/${_root}/fullchain.pem" ]]; then
        log_info "证书已存在，无需签发: *.${_root}"
        return 0
    fi

    local -a _saved_all=("${ALL_DOMAINS[@]:-}")
    ALL_DOMAINS=("$_domain")
    request_certificates || true
    ALL_DOMAINS=("${_saved_all[@]:-}")

    if [[ -f "/etc/letsencrypt/live/${_root}/fullchain.pem" ]]; then
        log_info "证书签发成功: *.${_root}"
        return 0
    fi
    log_error "证书签发失败: *.${_root}（自建方向必须先有证书，已中止本次切换）"
    return 1
}

# 轻量解析检查：只判「这个域在 DNS 里存不存在」，不判「是否指向本机」——
# 证书走的是 Cloudflare DNS-01 挑战，域名不必指向本机也能签；而 CDN 域的 A
# 记录本来就落在 CF 边缘。所以这里只用来提前抓「域名没在 CF 建过/打错」，
# 失败仅告警不拦截（真正的闸门是随后的证书签发）。
# stdout 回传结论 → 函数内不得调 log_*。
_domain_resolves() {
    local _d="$1"
    if command -v dig >/dev/null 2>&1; then
        [[ -n "$(dig +short +time=3 +tries=1 A "$_d" 2>/dev/null)" ]] && return 0
        [[ -n "$(dig +short +time=3 +tries=1 CNAME "$_d" 2>/dev/null)" ]] && return 0
    fi
    getent hosts "$_d" >/dev/null 2>&1
}

# 切换后的产物断言（决策 B：self → 该槽入站口 + 8321/8326 块；
#  public → 8322 落地站 + 无 8321/8326 块）。
# 用法: _sni_switch_verify <slot> <self|public>
# 返回 0 = 现场与「切换后的期望」一致；1 = 不一致（调用方回滚）。
# 判据刻意是**磁盘产物**（nginx.conf 的 443 分流 / servers.conf 的块 / config.json），
# 而不是任何函数的返回值 —— regen 那层对 nginx 失败只 warn。
# ⚠️ 块的有无用**生成器写出的注释头**判定（每域唯一，比 grep listen 更不易误判）。
_sni_switch_verify() {
    local _slot="$1" _mode="$2" _rc=0
    local _domain _map_port _dest_port _self_hdr _land_hdr
    # ⚠️ 断言只看 **state**（磁盘/boot 的事实来源），不看内存变量
    if [[ "$_slot" == "xray-reality" ]]; then
        _domain=$(get_state "REALITY_DOMAIN" "")
        _self_hdr="# Reality dest 伪装站 ${_domain}（8321）"
    else
        _domain=$(get_state "XHTTP_REALITY_DOMAIN" "")
        _self_hdr="# vless-xhttp-reality dest 伪装站 ${_domain}（8326）"
    fi
    if [[ "$_mode" == "self" ]]; then
        if [[ "$_slot" == "xray-reality" ]]; then _map_port=8320; _dest_port=8321
        else _map_port=8325; _dest_port=8326; fi
        _land_hdr=""
    else
        _map_port=8322
        if [[ "$_slot" == "xray-reality" ]]; then _dest_port=4431
        else _dest_port=4432; fi
        _land_hdr="# 自有域 SNI 落地站 ${_domain}（8322）"
    fi

    # 1) nginx -t 必须真的通过（「不留半成品」的底线）
    if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
        log_error "断言失败：nginx -t 未通过"; _rc=1
    fi

    local _servers="/etc/nginx/conf.d/servers.conf" _ngx="/etc/nginx/nginx.conf"
    if [[ -n "$_domain" ]]; then
        # 2) 域名必须仍在 443 分流里，且落点与 SNI 来源一致
        local _esc="${_domain//./\\.}"
        if ! grep -qE "(\s|^)${_esc}\s+127\.0\.0\.1:${_map_port};" "$_ngx" 2>/dev/null; then
            log_error "断言失败：443 分流里没有「${_domain} → 127.0.0.1:${_map_port}」"
            _rc=1
        fi
        # 3) servers.conf 的块有无与 SNI 来源一致
        if [[ "$_mode" == "self" ]]; then
            grep -qF "$_self_hdr" "$_servers" 2>/dev/null \
                || { log_error "断言失败：${_servers} 里没有 ${_domain} 的 ${_dest_port} 自建块"; _rc=1; }
            if grep -qF "# 自有域 SNI 落地站 ${_domain}（8322）" "$_servers" 2>/dev/null; then
                log_error "断言失败：自建态下 ${_domain} 仍在生成 8322 落地块"
                _rc=1
            fi
        else
            grep -qF "$_land_hdr" "$_servers" 2>/dev/null \
                || { log_error "断言失败：${_servers} 里没有 ${_domain} 的 8322 落地块"; _rc=1; }
            if grep -qF "$_self_hdr" "$_servers" 2>/dev/null; then
                log_error "断言失败：借公共态下 ${_domain} 仍在生成 8321/8326 块"
                _rc=1
            fi
        fi
    fi

    # 4) xray 侧：dest 端口按槽位+来源判定（self 走本地伪装站、public 走 dokodemo）
    if [[ -s /usr/local/etc/xray/config.json ]]; then
        if ! grep -q "127\.0\.0\.1:${_dest_port}" /usr/local/etc/xray/config.json; then
            if [[ "$(get_step CONF_XRAY)" == "1" ]]; then
                log_error "断言失败：xray config.json 未反映本次切换（该槽 dest 应为 127.0.0.1:${_dest_port}）"
                log_error "  多半是级联没走到 xray 分支，请先运行「协议服务 → Xray → 重新配置」补全 state 后再切换"
                _rc=1
            else
                log_warn "xray config.json 未反映本次切换（应为 127.0.0.1:${_dest_port}）；本机 Xray 未配置，不影响其它组件"
            fi
        fi
    fi
    return "$_rc"
}

# ── Reality SNI 来源事务：1..N 个槽一次落地 ──────────────────────────
# 用法: apply_reality_sni_changes <slot> [<slot>...]   slot ∈ xray-reality|xhttp-reality
#   目标来源：调用方先设内存变量 _REALITY_TARGET_MODE_<slot> = self|public（未设 = 保持当前）
#   流程：冲突检测 → 备份(state+nginx) → 写 state(各槽 mode) → 生成 xray/nginx 配置并各重启
#         一次 + 重建订阅（--sni-only，不碰 Unbound）→ 逐槽产物断言 →
#         成功删备份 / 失败回滚并打印原因。
# ⚠️ 正式 Xray 配置/重新配置：两个槽都问完后**一次**调用并传两个槽；
#    测试可逐槽调用同一函数 —— 只有调用方式不同，**不存在第二套逻辑**。
# ⚠️ 目标与当前一致时：不备份、不重建，直接返回 0（幂等）。
apply_reality_sni_changes() {
    local -a _slots=("$@")
    (( ${#_slots[@]} > 0 )) || { log_error "apply_reality_sni_changes: 至少需要一个槽"; return 1; }

    declare -F _reality_sni_conflict_check >/dev/null 2>&1 || load_module xray  >/dev/null 2>&1 || true
    declare -F nginx_config_snapshot      >/dev/null 2>&1 || load_module nginx >/dev/null 2>&1 || true
    if ! declare -F _reality_sni_conflict_check >/dev/null 2>&1 \
       || ! declare -F regen_after_domain_change >/dev/null 2>&1; then
        log_error "缺少 _reality_sni_conflict_check / regen_after_domain_change，无法执行切换"
        return 1
    fi

    # ── 0) 冲突检测（只读；命中即中止，一字不写）＋ 变更判定
    local _slot _tgt _cur _domain
    local -a _todo=() _regen_slots=()
    for _slot in "${_slots[@]}"; do
        case "$_slot" in
            xray-reality)  _domain="${REALITY_DOMAIN:-}" ;;
            xhttp-reality) _domain="${XHTTP_REALITY_DOMAIN:-}" ;;
            *) log_error "apply_reality_sni_changes: 未知槽位 '${_slot}'"; return 1 ;;
        esac
        local _tv="_REALITY_TARGET_MODE_${_slot//-/_}"
        _tgt="${!_tv:-}"
        [[ -z "$_tgt" ]] && continue
        [[ "$_tgt" == "self" || "$_tgt" == "public" ]] \
            || { log_error "apply_reality_sni_changes: ${_slot} 目标模式 '${_tgt}' 非法"; return 1; }
        if ! _reality_sni_conflict_check "$_slot" "$_tgt" "$_domain"; then
            log_warn "已取消本次 SNI 来源切换（冲突见上），现场未作任何改动"
            return 1
        fi
        if [[ "$_slot" == "xray-reality" ]]; then _cur=$(get_state "REALITY_SNI_MODE" "")
        else _cur=$(get_state "XHTTP_REALITY_SNI_MODE" ""); fi
        [[ "$_cur" == "$_tgt" ]] && continue
        _todo+=("$_slot")
        if [[ "$_slot" == "xray-reality" ]]; then _regen_slots+=("reality"); else _regen_slots+=("xhttp-reality"); fi
    done
    (( ${#_todo[@]} )) || { log_info "SNI 来源无变化，跳过切换（幂等）"; return 0; }

    # ── 1) 备份 state + /etc/nginx（在写任何 state 之前）
    local _snap_root="${STATE_DIR:-/etc/xray-deploy}/sni-switch.$$"
    rm -rf "$_snap_root"; mkdir -p "$_snap_root" || { log_error "快照目录创建失败"; return 1; }
    /usr/bin/cp -a "$STATE_FILE" "$_snap_root/state.env" 2>/dev/null || true
    local _nginx_snap=""
    declare -F nginx_config_snapshot >/dev/null 2>&1 && _nginx_snap=$(nginx_config_snapshot "$_snap_root")
    log_info "已快照（state${_nginx_snap:+/nginx}）→ ${_snap_root}"

    _sni_changes_rollback() {
        log_warn "回滚本次 SNI 来源切换（失败原因见上）……"
        [[ -f "${_snap_root}/state.env" ]] && /usr/bin/cp -a "${_snap_root}/state.env" "$STATE_FILE"
        if [[ -n "$_nginx_snap" ]] && declare -F nginx_config_restore >/dev/null 2>&1; then
            nginx_config_restore "$_nginx_snap" || log_error "nginx 快照还原失败（快照在 ${_nginx_snap}）"
        fi
        if [[ -s /usr/local/etc/xray/config.json ]] && declare -F _regen_xray_from_state >/dev/null 2>&1; then
            if ( _regen_xray_from_state ) >/dev/null 2>&1; then
                log_info "已按还原后的 state 重建 xray config.json 并重启"
            else
                log_error "xray 配置还原失败：请手动运行「协议服务 → Xray → 重新配置」对齐（快照 ${_snap_root}）"
            fi
        fi
        if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
            log_info "已回滚；nginx 配置复验通过，运行中的是改动前那套"
        else
            log_error "已回滚，但 nginx -t 仍不通过 —— 请手工检查 /etc/nginx（快照 ${_snap_root}）"
        fi
        load_domain_state 2>/dev/null || true
        declare -F save_domain_config >/dev/null 2>&1 \
            && { save_domain_config >/dev/null 2>&1 || log_warn "domain_map.conf 重派生失败，请手工核对"; }
    }

    # ── 2) 写 state：各槽目标 mode（公共方向先非交互备齐公共参数，失败即取消）
    local _mode_key _tag _label
    for _slot in "${_todo[@]}"; do
        if [[ "$_slot" == "xray-reality" ]]; then
            _mode_key="REALITY_SNI_MODE";       _tag="xray-reality";  _label="vless-reality"
        else
            _mode_key="XHTTP_REALITY_SNI_MODE"; _tag="xhttp-reality"; _label="vless-xhttp-reality"
        fi
        local _tv2="_REALITY_TARGET_MODE_${_slot//-/_}"
        _tgt="${!_tv2:-}"
        if [[ "$_tgt" == "public" ]]; then
            if declare -F _reality_reset_public_params >/dev/null 2>&1; then
                # 备齐失败（如候选被另一槽占满）→ 直接中止，state 一个字节都不动
                if ! _reality_reset_public_params "$_tag"; then
                    log_warn "「${_label}」公共伪装参数无法就绪，已取消本次切换"
                    rm -rf "$_snap_root"; return 1
                fi
            else
                log_warn "_reality_reset_public_params 不可用，公共伪装参数可能残留自建值"
            fi
        fi
        save_state "$_mode_key" "$_tgt"
        log_info "已落 state：${_label} SNI 来源 = ${_tgt}"
    done

    # ── 3) 生成 xray / nginx 配置（各重启一次）+ 重建订阅；SNI 事务不碰 Unbound
    if ! ( regen_after_domain_change --sni-only "${_regen_slots[@]}" ); then
        log_error "级联重建失败（nginx -t 未通过或下游报错）"
        _sni_changes_rollback; rm -rf "$_snap_root"; return 1
    fi

    # ── 4) 逐槽产物断言（不能只看级联退出码：它对 nginx 段失败也返回 0）
    for _slot in "${_todo[@]}"; do
        local _tv3="_REALITY_TARGET_MODE_${_slot//-/_}"
        _tgt="${!_tv3:-}"
        if ! _sni_switch_verify "$_slot" "$_tgt"; then
            log_error "产物断言失败：${_slot} 未达到目标模式 ${_tgt}"
            _sni_changes_rollback; rm -rf "$_snap_root"; return 1
        fi
    done

    rm -rf "$_snap_root"
    log_info "SNI 来源切换完成（${_todo[*]}）：nginx / xray / 订阅已重建；备份已删除"
    return 0
}

refresh_domain_assignments() {
    log_step "刷新域名协议分配"

    # 对各 slot 域做 before 快照（读 state 文件；末尾 diff 决定是否级联重建）
    local -a _slot_names=(XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN ANYTLS_DOMAIN HYSTERIA2_DOMAIN NAIVE_DOMAIN)
    local -A _before_dom=()
    local _sn
    for _sn in "${_slot_names[@]}"; do
        _before_dom[$_sn]=$(get_state "$_sn" "")
    done

    load_domain_state
    load_domain_config >/dev/null 2>&1 || true

    local domain
    for domain in "${ALL_DOMAINS[@]:-}"; do
        [[ -z "$domain" ]] && continue
        local suffix mode protocols
        suffix=$(echo "$domain" | tr '.' '_')
        mode=$(get_state "DOMAIN_MODE_${suffix}" "")
        protocols=$(get_state "DOMAIN_PROTO_${suffix}" "")
        if [[ -z "$mode" ]]; then
            [[ " ${CDN_DOMAINS[*]:-} " == *" ${domain} "* ]] && mode="cdn" || mode="direct"
        fi
        [[ -n "$protocols" ]] && register_domain "$domain" "$mode" "$protocols"
    done

    [[ -n "${XHTTP_DOMAIN:-}" ]] && register_domain "$XHTTP_DOMAIN" "cdn" "xray-xhttp"
    [[ -n "${GRPC_DOMAIN:-}" ]] && register_domain "$GRPC_DOMAIN" "cdn" "xray-grpc"
    [[ -n "${REALITY_DOMAIN:-}" ]] && register_domain "$REALITY_DOMAIN" "direct" "xray-reality"
    # xhttp-reality 自建域：独立槽位（SNI 与 xray-reality 互斥），仅在非空且与
    # xray-reality 主域不同时回填——两者同域属错误态（SNI 撞），由 wizard/预检纠正，
    # 这里不镜像以免把错误态固化进 DOMAIN_PROTO
    if [[ -n "${XHTTP_REALITY_DOMAIN:-}" && "${XHTTP_REALITY_DOMAIN}" != "${REALITY_DOMAIN:-}" ]]; then
        register_domain "$XHTTP_REALITY_DOMAIN" "direct" "xhttp-reality"
    fi
    [[ -n "${ANYTLS_DOMAIN:-}" ]] && register_domain "$ANYTLS_DOMAIN" "direct" "singbox"
    [[ -n "${NAIVE_DOMAIN:-}" ]] && register_domain "$NAIVE_DOMAIN" "direct" "naiveproxy"
    [[ -n "${HYSTERIA2_DOMAIN:-}" ]] && register_domain "$HYSTERIA2_DOMAIN" "direct" "hysteria2"

    rebuild_protocol_domains
    load_domain_state

    # ── XHTTP/gRPC 合并检测：两槽位落到同一域名时引导用户分离 ──
    if [[ -n "${XHTTP_DOMAIN:-}" && "${XHTTP_DOMAIN}" == "${GRPC_DOMAIN:-}" ]]; then
        local _reg _d _sfx _m
        _reg=$(get_state "DOMAIN_REGISTRY")
        local -a _other_cdn=()
        for _d in $_reg; do
            [[ "$_d" == "$XHTTP_DOMAIN" ]] && continue
            _sfx=$(echo "$_d" | tr '.' '_')
            _m=$(get_state "DOMAIN_MODE_${_sfx}" "direct")
            [[ "$_m" == "cdn" ]] && _other_cdn+=("$_d")
        done

        if [[ ${#_other_cdn[@]} -gt 0 ]]; then
            echo ""
            log_warn "xhttp 和 gRPC 均解析到同一域名: ${XHTTP_DOMAIN}"
            log_warn "注册表中存在其他 CDN 候选域名: ${_other_cdn[*]}"
            # 规则 1（2026-10-02）：本流程**不再自动重新分配** —— 域名分配只能由
            # 「域名与证书 → 申请证书/配置表 → 配置域名表」的配置表决定；且表里一行只放一个域名，代改必然与表分叉
            # （下次跑「域名与证书 → 申请证书/配置表 → 配置域名表」的 _purge_stale_domains 会把新主域判为陈旧而静默回退）。
            log_warn "请到「域名与证书 → 申请证书/配置表 → 配置域名表」：把第 1 行（vless-xhttp）与第 2 行（vless-grpc）填成不同域名后重跑"
            log_warn "  本次未改动任何 state；xhttp/gRPC 仍同域 ${XHTTP_DOMAIN}"
        fi
    fi

    if [[ -z "${HYSTERIA2_DOMAIN:-}" ]]; then
        # 域名一律取自配置表，不在这里再问一遍（2026-09-30 用户点名的手输点）。
        # 表里 Hysteria2 行（第 6 行）填了什么就用什么；留空 = 该协议本次不配。
        # 以前这里罗列全部 registry 域名让用户挑，与表平行、且能把表里的决定改掉。
        local hy_domain
        hy_domain="$(config_table_domain_for_slot hysteria2)" || hy_domain=""
        if [[ -z "$hy_domain" ]]; then
            log_warn "配置表 Hysteria2 行未填域名 → 本次不分配（到「域名与证书 → 申请证书/配置表 → 配置域名表」在该行填域名后重跑本项）"
        elif domain_is_registered "$hy_domain"; then
            local hy_suffix hy_mode
            hy_suffix=$(echo "$hy_domain" | tr '.' '_')
            hy_mode=$(get_state "DOMAIN_MODE_${hy_suffix}" "direct")
            if register_domain "$hy_domain" "$hy_mode" "hysteria2"; then
                rebuild_protocol_domains
                load_domain_state
                log_info "已将 ${hy_domain} 分配给 Hysteria2（配置表第 6 行）"
            else
                log_error "Hysteria2 域名分配失败，请检查 ${STATE_FILE}"
                return 1
            fi
        else
            log_error "配置表 Hysteria2 行填的 ${hy_domain} 不在 DOMAIN_REGISTRY 中；请到「域名与证书 → 申请证书/配置表 → 配置域名表」确认该域已在表里且已签发证书"
        fi
    fi

    save_domain_config

    # ── CF 线上域名盘点（只读）：发现并分类未登记/空闲域，填入 _CF_* 缓冲 ──
    scan_cf_domain_inventory
    # ── 协议↔域名 一览（Reality 借公共 SNI = 中性态；空闲域分类展示）──
    print_domain_protocol_overview
    # ── Reality 自建域预分配（advisory：只 earmark，不切 SNI、不改域归属、
    #    只写 *_PREALLOC 键 → 尾部槽位 diff 抓不到 → 不触发级联；启用走「协议服务 → Xray → 配置/重新配置」）──
    offer_reality_preassign

    # ── 级联：槽位域有变化 → 打印对照 → 触发通用全量重建（install.sh）──
    local -a _changed_slots=()
    for _sn in "${_slot_names[@]}"; do
        if [[ "${_before_dom[$_sn]:-}" != "$(get_state "$_sn" "")" ]]; then
            _changed_slots+=("$_sn")
        fi
    done

    if (( ${#_changed_slots[@]} == 0 )); then
        log_info "域名分配无变化，跳过配置级联重建（幂等）"
        return 0
    fi

    echo ""
    log_warn "检测到域名分配变化，触发相关配置级联重建："
    local -A _slot_tag=( [XHTTP_DOMAIN]=xhttp     [GRPC_DOMAIN]=grpc \
                         [REALITY_DOMAIN]=reality [XHTTP_REALITY_DOMAIN]=xhttp-reality \
                         [ANYTLS_DOMAIN]=anytls \
                         [HYSTERIA2_DOMAIN]=hysteria2 [NAIVE_DOMAIN]=naive )
    local _ch
    for _ch in "${_changed_slots[@]}"; do
        printf "  %-16s %s → %s\n" "${_ch}" "${_before_dom[$_ch]:-<空>}" "$(get_state "$_ch" "")"
    done

    local -a _changed_tags=()
    for _ch in "${_changed_slots[@]}"; do
        _changed_tags+=("${_slot_tag[$_ch]}")
    done
    regen_after_domain_change "${_changed_tags[@]}"
}

# ── 迁移旧 cf_account_N.ini 到域名命名格式 ──────────────────
migrate_cf_account_files() {
    local cf_dir="${CF_CONFIG_DIR}"
    local -a old_files=()
    local -A auto_root=()
    local -A ini_token=()
    local -A ini_email=()

    mkdir -p "$cf_dir"
    chmod 700 "$cf_dir"
    touch "$CF_DOMAIN_MAP_FILE"
    chmod 600 "$CF_DOMAIN_MAP_FILE"

    # ── 第一遍：收集所有待迁移文件，尝试自动识别域名 ────────
    for ini in "${cf_dir}"/cf_account_*.ini; do
        [[ -f "$ini" ]] || continue
        local bname
        bname=$(basename "$ini" .ini | sed 's/^cf_account_//')

        # 只处理旧编号格式（纯数字）
        [[ "$bname" =~ ^[0-9]+$ ]] || continue

        # 已迁移过则跳过
        grep -q "^CF_ACCOUNT_${bname}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null && continue
        if grep -q "^CF_INI_.*=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null; then
            local mapped_dup=false
            for mapped_ini in "${cf_dir}"/*.ini; do
                [[ -f "$mapped_ini" ]] || continue
                local mapped_bname
                mapped_bname=$(basename "$mapped_ini" .ini | sed 's/^cf_account_//')
                [[ "$mapped_bname" =~ ^[0-9]+$ ]] && continue
                _cf_tokens_match "$ini" "$mapped_ini" && mapped_dup=true && break
            done
            $mapped_dup && continue
        fi
        grep -q "^CF_INI_.*=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null && {
            # 检查是否有新格式文件已存在（token 内容相同）
            local already=false
            for dn in $(_scan_cf_account_files); do
                local dn_bname
                dn_bname=$(basename "$dn" .ini | sed 's/^cf_account_//')
                [[ "$dn_bname" =~ ^[0-9]+$ ]] && continue
                if _cf_tokens_match "$ini" "$dn"; then
                    already=true && break
                fi
            done
            $already && continue
        }

        # 缓存 token 和 email
        ini_token["$ini"]=$(grep 'dns_cloudflare_api_token' "$ini" 2>/dev/null | cut -d= -f2 | tr -d ' ')
        ini_email["$ini"]=$(grep 'dns_cloudflare_email' "$ini" 2>/dev/null | cut -d= -f2 | tr -d ' ')

        # ── 自动从 Let's Encrypt renewal conf 反查域名 ─────
        local auto_found=""
        local ini_path
        ini_path=$(realpath "$ini" 2>/dev/null || echo "$ini")

        for renew_conf in /etc/letsencrypt/renewal/*.conf; do
            [[ -f "$renew_conf" ]] || continue
            # 检查 renewal conf 里是否引用了本 ini 文件
            local cred_line
            cred_line=$(grep 'dns_cloudflare_credentials' "$renew_conf" 2>/dev/null | head -1)
            [[ -z "$cred_line" ]] && continue
            local cred_path
            cred_path=$(echo "$cred_line" | sed 's/.*=\s*//' | tr -d ' ')

            # 匹配：直接引用旧编号文件，或引用 domain_<root>.ini 且 token 相同
            if [[ "$cred_path" == "$ini_path" || "$cred_path" == *"cf_account_${bname}.ini" ]]; then
                auto_found=$(basename "$renew_conf" .conf)
                break
            fi
        done

        # renewal 里没找到，尝试通过 domain_*.ini + token 匹配
        if [[ -z "$auto_found" ]]; then
            for dom_ini in "${cf_dir}"/domain_*.ini; do
                [[ -f "$dom_ini" ]] || continue
                local dom_token
                dom_token=$(grep 'dns_cloudflare_api_token' "$dom_ini" 2>/dev/null | cut -d= -f2 | tr -d ' ')
                if [[ -n "$dom_token" && "$dom_token" == "${ini_token[$ini]}" ]]; then
                    auto_found=$(basename "$dom_ini" .ini | sed 's/^domain_//')
                    break
                fi
            done
        fi

        if [[ -n "$auto_found" ]]; then
            auto_root["$ini"]="$auto_found"

            local auto_base auto_ini
            auto_base=$(domain_to_ini_name "$auto_found")
            auto_ini="${cf_dir}/${auto_base}.ini"
            if [[ -f "$auto_ini" ]] && _cf_tokens_match "$ini" "$auto_ini"; then
                grep -q "^CF_ACCOUNT_${bname}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
                    echo "CF_ACCOUNT_${bname}='${auto_found}'" >> "${CF_DOMAIN_MAP_FILE}"
                grep -q "^CF_INI_${auto_base}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
                    echo "CF_INI_${auto_base}='${auto_base}'" >> "${CF_DOMAIN_MAP_FILE}"
                continue
            fi
        fi

        old_files+=("$ini")
    done

    # ── 没有待迁移文件则直接返回 ──────────────────────────
    [[ ${#old_files[@]} -eq 0 ]] && return 0 || true

    # ── 显示迁移计划 ──────────────────────────────────────
    echo ""
    log_info "检测到旧格式账号文件，自动分析对应域名："
    for ini in "${old_files[@]}"; do
        local bname label
        bname=$(basename "$ini" .ini | sed 's/^cf_account_//')
        if [[ -n "${auto_root[$ini]:-}" ]]; then
            label="发现证书：${auto_root[$ini]}（覆盖 *.${auto_root[$ini]}）→ 将重命名为 $(domain_to_ini_name "${auto_root[$ini]}").ini"
        else
            label="未找到对应证书，需手动输入"
        fi
        echo "  cf_account_${bname}.ini → ${label}"
    done

    # ── 确认 ──────────────────────────────────────────────
    echo ""
    local confirm_migrate
    read -rp "确认迁移？[Y/n]: " confirm_migrate
    [[ "${confirm_migrate,,}" == "n" ]] && { log_info "跳过迁移"; return 0; }

    # ── 第二遍：执行迁移 ──────────────────────────────────
    local migrated=0
    for ini in "${old_files[@]}"; do
        local bname cf_root
        bname=$(basename "$ini" .ini | sed 's/^cf_account_//')
        cf_root="${auto_root[$ini]:-}"

        # 自动识别失败则回退到手动输入
        if [[ -z "$cf_root" ]]; then
            local cf_email cf_token token_preview
            cf_email="${ini_email[$ini]}"
            cf_token="${ini_token[$ini]}"
            token_preview="${cf_token:0:12}"
            echo ""
            log_info "cf_account_${bname}.ini 未找到对应证书，请手动输入："
            [[ -n "$cf_email" ]] && echo "  邮箱: ${cf_email}" || true
            echo "  Token: ${token_preview}..."
            read -rp "  该账号管理的根域名是什么？（如 <domain>）: " cf_root
            cf_root="${cf_root,,}"
            [[ -z "$cf_root" ]] && { log_warn "跳过迁移 cf_account_${bname}.ini（未输入域名）"; continue; }
        fi

        local new_base
        new_base=$(domain_to_ini_name "$cf_root")
        local new_ini="${cf_dir}/${new_base}.ini"

        if [[ -f "$new_ini" ]] && _cf_tokens_match "$ini" "$new_ini"; then
            grep -q "^CF_ACCOUNT_${bname}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
                echo "CF_ACCOUNT_${bname}='${cf_root}'" >> "${CF_DOMAIN_MAP_FILE}"
            grep -q "^CF_INI_${new_base}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
                echo "CF_INI_${new_base}='${new_base}'" >> "${CF_DOMAIN_MAP_FILE}"
            log_info "已存在 ${new_base}.ini，跳过旧账号迁移提示"
            continue
        fi

        cp "$ini" "$new_ini"
        # 旧格式可能有 email 字段，Token 认证不需要，过滤掉
        sed -i '/^[[:space:]]*dns_cloudflare_email/d' "$new_ini"
        chmod 600 "$new_ini"

        grep -q "^CF_ACCOUNT_${bname}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
            echo "CF_ACCOUNT_${bname}='${cf_root}'" >> "${CF_DOMAIN_MAP_FILE}"
        grep -q "^CF_INI_${new_base}=" "${CF_DOMAIN_MAP_FILE}" 2>/dev/null || \
            echo "CF_INI_${new_base}='${new_base}'"  >> "${CF_DOMAIN_MAP_FILE}"

        log_info "已将 cf_account_${bname}.ini 迁移为 ${new_base}.ini（旧文件保留）"
        (( migrated++ )) || true
    done

    [[ $migrated -gt 0 ]] && log_info "迁移完成，共处理 ${migrated} 个旧账号文件" || true
}

# ════════════════════════════════════════════════════════════
# edit_nodes.py 集成：脚本定位 / TSV 切分 / 陈旧域名清理
# ════════════════════════════════════════════════════════════

# edit_nodes.py 的数据文件（config.txt / .config.tsv）落地目录。
# 【不读机器默认路径（原来是 /root）】：固定落在 STATE_DIR，即部署自己的目录，
# 也就是 /etc/xray-deploy。
#
# ⚠️ 为什么不是「跟随 edit_nodes.py 脚本所在目录」（5d5afdd 曾这么改，已废弃）：
# 同一台机器上脚本位置有两个答案 —— git 模式解析到仓库根那份，curl 模式
# （bash <(curl ...)）MODULES_DIR 不是真实目录，只能落到缓存
# ${STATE_DIR}/edit_nodes.py。于是两种启动方式各看各的表、互相看不见：在 curl
# 模式里按 S 存下去，回 ./install.sh 就「没这回事」。固定到 STATE_DIR 后两种模式
# 同一处，且令牌完全不进 git 工作区（仓库根曾是候选落点，靠 .gitignore 兜底）。
# 副作用：手动在仓库里跑 ./install.sh 时，表不再躺在仓库根 —— 这是刻意的。
# 逃生口：显式 export EDIT_NODES_DATA_DIR 仍以其为准。
: "${EDIT_NODES_DATA_DIR:=}"
_EDIT_NODES_CACHE="${STATE_DIR:-/etc/xray-deploy}/edit_nodes.py"

# ── 定位 edit_nodes.py ───────────────────────────────────────
# 与 load_module 相同的双模式：git 本地 → 仓库根目录；curl 模式 → 拉取到缓存。
# stdout 输出脚本路径；找不到返回 1。
resolve_edit_nodes_script() {
    local repo_script
    repo_script="$(dirname "${MODULES_DIR:-.}")/edit_nodes.py"
    if [[ -f "$repo_script" ]]; then
        printf '%s\n' "$repo_script"
        return 0
    fi
    # curl 模式：**每次都重新拉取**，与 load_module 同理（见 install.sh:1094-1096）。
    # 这里原先「缓存存在就直接用」，而缓存一旦写出就再也不会刷新 —— 改了
    # edit_nodes.py 等于没改，只是换个方式重演本文件顶部记的那个「缓存掩盖修复」。
    # 先落 .tmp 再 mv：curl 中途失败不会留下半截脚本。
    mkdir -p "$(dirname "$_EDIT_NODES_CACHE")"
    local _tmp="${_EDIT_NODES_CACHE}.tmp.$$"
    if curl -fsSL "${BASE_URL:-}/edit_nodes.py" -o "$_tmp" 2>/dev/null && [[ -s "$_tmp" ]]; then
        chmod 600 "$_tmp"
        mv -f "$_tmp" "$_EDIT_NODES_CACHE"
        printf '%s\n' "$_EDIT_NODES_CACHE"
        return 0
    fi
    rm -f "$_tmp"
    if [[ -s "$_EDIT_NODES_CACHE" ]]; then
        # ⚠️ 必须重定向到 stderr：本函数用 stdout 回传脚本路径，而 log_* 全是
        # `echo`（install.sh:85-88）—— 不重定向的话这行警告会被调用方的
        # `$( ... )` 一起捕获，拼成一个不存在的路径传给 python3。
        log_warn "下载 edit_nodes.py 失败，使用缓存（可能过期；若随后出错请重跑并选择「维护 → 同步模块」）" >&2
        printf '%s\n' "$_EDIT_NODES_CACHE"
        return 0
    fi
    return 1
}

# ── 按 Tab 切分一行 TSV ──────────────────────────────────────
# 注意：Tab 属于 IFS 的「空白字符」类，`IFS=$'\t' read` 会吞掉行首的空字段并
# 把整行左移——而配置表只有带令牌的行才填首列，多数行首列本就是空的。
# 这里先把 Tab 换成非空白哨兵 \x01 再切分，空字段得以保留。
# 用法: _tsv_split "$line" api_token protocol domain mode
_tsv_split() {
    local _line="${1//$'\t'/$'\x01'}"
    shift
    IFS=$'\x01' read -r "$@" <<< "$_line"
}

# ════════════════════════════════════════════════════════════
# 配置表读表工具（「域名一律取自配置表」的统一入口）
# ════════════════════════════════════════════════════════════
# ⚠️ 映射表**必须 declare 在函数内部**，不能提到文件作用域：模块是被
# install.sh 的 load_module() 里的 `source` 加载的，而 source 发生在函数体内
# ——文件作用域的 `declare -A` 会变成 load_module 的**局部**变量，函数一返回
# 就没了。届时 `${protocol_map[$protocol]:-}` 面对一个未声明的数组会按算术
# 下标求值（`vless-xhttp` → `vless` 未定义）报 unbound variable 而中止。
# 需要跨函数共享的变量只能靠 `declare -g` 或直接赋值（不带 declare）。
#
# 配置表数据文件路径。优先用 run_cert 已经算好的全局 TSV_FILE（它含「历史落点
# 回退」的结果，与用户刚在 TUI 里看到的是同一份）；没有则按同一套兜底链自行解析
# ——「域名与证书 → 申请证书/配置表 → 刷新/修复域名协议分配」等路径不经过 run_cert，那时 TSV_FILE 可能是空的。
# stdout 回传路径：本函数内不得调 log_*（全是裸 echo，会被调用方的 $(...) 捕获）。
_config_table_file() {
    if [[ -n "${TSV_FILE:-}" ]]; then
        printf '%s\n' "$TSV_FILE"
    else
        printf '%s\n' "${EDIT_NODES_DATA_DIR:-${STATE_DIR:-/etc/xray-deploy}}/.config.tsv"
    fi
}

# 读表：stdout 每行 "<协议槽位标签>\t<域名>"，只输出 7 个固定行中域名非空的。
# 解析口径与 run_cert 步骤 6/7 保持一致（去首尾空白 + 转小写），否则同一份表在
# 两处会算出不同的域。
# ⚠️ stdout 回传数据，函数内不得调 log_*（见上方 _config_table_file 的说明）。
config_table_slot_domains() {
    local _f
    _f="$(_config_table_file)"
    [[ -f "$_f" ]] || return 0

    # 行号（0-based）→ 协议槽位标签。顺序即 edit_nodes.py 里 data 常量的固定 7 行：
    # xhttp / grpc / xhttp-reality / reality / AnyTLS / Hysteria2 / Naiveproxy
    local -a _row_slot=(
        "xray-xhttp" "xray-grpc" "xhttp-reality" "xray-reality"
        "singbox" "hysteria2" "naiveproxy"
    )

    local _row=0 _line _tok _proto _dom _mode
    while IFS= read -r _line; do
        (( _row >= 7 )) && break
        _tsv_split "$_line" _tok _proto _dom _mode
        _dom="$(echo "$_dom" | xargs | tr '[:upper:]' '[:lower:]')"
        [[ -n "$_dom" ]] && printf '%s\t%s\n' "${_row_slot[$_row]}" "$_dom"
        _row=$(( _row + 1 ))
    done < "$_f"
    return 0
}

# 查表：$1 = 协议槽位标签 → stdout 回显该槽在表里的域名；表里没有/该行为空 → 返回 1。
# ⚠️ 同样用 stdout 回传值，函数内不得调 log_*。
config_table_domain_for_slot() {
    local _want="$1" _slot _dom
    while IFS=$'\t' read -r _slot _dom; do
        if [[ "$_slot" == "$_want" ]]; then
            printf '%s\n' "$_dom"
            return 0
        fi
    done < <(config_table_slot_domains)
    return 1
}

# 查表：$1 = 协议槽位标签 → stdout 回显该槽「模式」列的规范化值（cdn|direct）。
# 「直连」→ direct，其余 → cdn（与 run_cert 步骤 2 的 normalizer 同口径）。
# 表里没有该槽 / 该行为空 → rc=1、stdout 空。⚠️ 同样 stdout 回传，不得调 log_*。
config_table_mode_for_slot() {
    local _want="$1" _f _row=0 _line _tok _proto _dom _mode
    case "$_want" in
        xray-reality)  _want="vless-reality" ;;
        xhttp-reality) _want="vless-xhttp-reality" ;;
    esac
    _f="$(_config_table_file)"
    [[ -f "$_f" ]] || return 1
    while IFS= read -r _line; do
        (( _row >= 7 )) && break
        _tsv_split "$_line" _tok _proto _dom _mode
        _proto="$(echo "$_proto" | xargs)"
        _mode="$(echo "$_mode" | xargs)"
        if [[ "$_proto" == "$_want" ]]; then
            [[ -z "$_dom" || -z "$_mode" ]] && return 1
            [[ "$_mode" == "直连" ]] && printf 'direct\n' || printf 'cdn\n'
            return 0
        fi
        _row=$(( _row + 1 ))
    done < "$_f"
    return 1
}

# 写表：把某个 Reality 槽在配置表「域名」列改成给定值（空串 = 留空 = 借公共大站）。
# 用法: config_table_set_slot_domain <slot> <domain>     # slot ∈ xray-reality|xhttp-reality
# 存在意义：表是这两个槽位 SNI 来源的唯一事实来源，切换来源必须连表一起改，
# 否则下一次「域名与证书 → 申请证书/配置表 → 配置域名表」会按表把切换推翻（见 apply_reality_sni_switch 顶部注释）。
#
# ⚠️ 槽位词汇在本文件里有两套：交互/接口层用 cert.sh 的 `xray-reality` /
#    `xhttp-reality`，写进表里的协议名却是 `vless-reality` /
#    `vless-xhttp-reality`。映射**内联成 local**，不提文件作用域（会变成
#    load_module 的局部变量而失效，见本文件上方那段 ⚠️）。
# 返回 0 = 已写/无需写/本机无表；1 = 写失败。
config_table_set_slot_domain() {
    local _slot="${1:-}" _domain="${2:-}" _proto
    case "$_slot" in
        xray-reality)  _proto="vless-reality" ;;
        xhttp-reality) _proto="vless-xhttp-reality" ;;
        *) log_error "config_table_set_slot_domain: 未知槽位 '${_slot}'"; return 1 ;;
    esac

    local _tsv
    _tsv="$(_config_table_file)"
    if [[ ! -f "$_tsv" ]]; then
        # 这台机器从没保存过表 → 没有第二来源会推翻本次切换，不是错误。
        log_warn "本机没有配置表（${_tsv}），跳过写回：无表即无第二来源，切换不会被打架"
        return 0
    fi

    local _script _dir
    if ! _script=$(resolve_edit_nodes_script); then
        log_error "取不到 edit_nodes.py，无法写回配置表"
        return 1
    fi
    _dir="$(dirname "$_tsv")"

    local _out _rc
    _out=$(python3 "$_script" "$_dir" --set-slot "$_proto" "${_domain:--}" 2>&1); _rc=$?
    case "$_rc" in
        0) log_info "${_out:-配置表已更新}" ;;
        4) log_warn "配置表实际不存在（${_dir}/.config.tsv），跳过写回" ;;
        *) log_error "写回配置表失败：${_out}"; return 1 ;;
    esac
    return 0
}

# ── 清理已从配置表移除的陈旧域名 ─────────────────────────────
# 配置表是七个协议槽位的唯一事实来源：相对进入本流程前的快照 OLD_DOMAINS，
# 不在表内的域视为已废弃 → 摘出 DOMAIN_REGISTRY、清 DOMAIN_MODE_*/PROTO_*，
# 并在其根域名不再被任何存活域使用时删除 domain ini 与 Let's Encrypt 证书。
# 用法: _purge_stale_domains <配置表内的域名>...
_purge_stale_domains() {
    local -A _keep=()
    local _d
    for _d in "$@"; do
        [[ -n "$_d" ]] && _keep["$_d"]=1
    done

    # 1) 差集：旧有但已不在表内
    local -a _stale=()
    local _od
    for _od in "${OLD_DOMAINS[@]:-}"; do
        [[ -z "$_od" ]] && continue
        [[ -n "${_keep[$_od]:-}" ]] && continue
        _stale+=("$_od")
    done
    [[ ${#_stale[@]} -eq 0 ]] && return 0

    log_warn "以下域名已不在配置表中，将从注册表移除："
    for _d in "${_stale[@]}"; do echo "  - $_d"; done

    # 删证书不可恢复（certbot delete 连 archive/renewal 一起抹），所以必须由人确认。
    # 上面两道护栏挡的是「表不可信」，这道挡的是**其余一切**让它跑歪的原因 ——
    # 手滑删一行、域名打错、换根域名……任何一条都会走到这里。无 tty（脚本/CI）
    # 一律中止：宁可少删，也不能在没人看着的时候自毁。
    local _confirm=""
    if [[ -t 0 && -t 1 ]]; then
        log_warn "上述域名对应的证书将被 certbot delete（不可恢复）"
        printf '确认继续？输入 yes 继续，其它任意输入中止: '
        read -r _confirm || true
    fi
    if [[ "$_confirm" != "yes" ]]; then
        log_warn "已中止：未删除任何域名/证书，注册表与 state 均未改动"
        return 1
    fi

    # 2) 摘注册表 + 清标签
    local _registry _new_reg="" _suffix
    _registry=$(get_state "DOMAIN_REGISTRY" "")
    for _d in $_registry; do
        [[ " ${_stale[*]} " == *" $_d "* ]] && continue
        _new_reg="${_new_reg:+$_new_reg }$_d"
    done
    save_state "DOMAIN_REGISTRY" "$_new_reg"
    for _d in "${_stale[@]}"; do
        _suffix=$(echo "$_d" | tr '.' '_')
        save_state "DOMAIN_MODE_${_suffix}" ""
        save_state "DOMAIN_PROTO_${_suffix}" ""
    done

    # 3) 根域名彻底无存活域 → 删 domain ini 与证书
    # 存活集合 = 剪掉陈旧域后的注册表 ∪ 配置表内的域名。后者不可省：本函数在第 6
    # 步注册新域之前运行，此刻新域还没进注册表，只看注册表会把新域所在的根误判为
    # 已废弃，连证书一起删掉。
    local -a _alive=()
    for _d in $_new_reg; do
        [[ -n "$_d" ]] && _alive+=("$_d")
    done
    for _d in "${!_keep[@]}"; do
        [[ -n "$_d" ]] && _alive+=("$_d")
    done

    local _rd _d2 _rd2 _still _filebase
    for _d in "${_stale[@]}"; do
        _rd=$(echo "$_d" | awk -F. '{print $(NF-1)"."$NF}')
        _still=false
        for _d2 in "${_alive[@]}"; do
            _rd2=$(echo "$_d2" | awk -F. '{print $(NF-1)"."$NF}')
            [[ "$_rd2" == "$_rd" ]] && _still=true && break
        done
        $_still && continue

        _filebase=$(domain_to_ini_name "$_rd")
        if [[ -f "${CF_CONFIG_DIR}/domain_${_filebase}.ini" ]]; then
            rm -f "${CF_CONFIG_DIR}/domain_${_filebase}.ini"
            log_info "已删除 domain_${_filebase}.ini"
        fi
        if [[ -d "/etc/letsencrypt/live/${_rd}" ]]; then
            if command -v certbot >/dev/null 2>&1; then
                certbot delete --cert-name "$_rd" --non-interactive >/dev/null 2>&1 || \
                    rm -rf "/etc/letsencrypt/live/${_rd}" \
                           "/etc/letsencrypt/archive/${_rd}" \
                           "/etc/letsencrypt/renewal/${_rd}.conf"
            else
                rm -rf "/etc/letsencrypt/live/${_rd}" \
                       "/etc/letsencrypt/archive/${_rd}" \
                       "/etc/letsencrypt/renewal/${_rd}.conf"
            fi
            log_info "已删除证书 ${_rd}"
        fi
        save_state "CERT_PATH_${_rd//./_}" ""
    done
}

# ── 清理配置表不再引用的 CF 账号文件 ─────────────────────────
# 配置表是令牌的唯一事实来源：表里没有的令牌，其账号文件就是孤儿。换一个域、换两个、
# 全换、只换账号（账号数变少）都适用同一条规则，不需要为"换几个"写分支。
#
# 唯一的坑：老版本签发的证书，renewal conf 里 dns_cloudflare_credentials 可能直接
# 指向 cf_account_N.ini 而不是 domain_<root>.ini。若证书还在（说明其根域名仍在表内），
# 直接删文件会让 certbot renew 拿着已失效的凭证静默失败——所以先把引用改指到该根的
# domain_<root>.ini（第 5 步刚用表中的令牌重写过），改不动才放弃删除。
_purge_orphan_cf_files() {
    local _f _base _ftok _ref _root _new
    for _f in "${CF_CONFIG_DIR}"/*.ini; do
        [[ -f "$_f" ]] || continue
        _ftok=$(grep 'dns_cloudflare_api_token' "$_f" 2>/dev/null | head -1 | cut -d= -f2- | tr -d ' ')
        # 令牌仍在配置表内 → 保留
        [[ -n "$_ftok" && -n "${account_tokens[$_ftok]:-}" ]] && continue

        _base=$(basename "$_f")
        for _ref in /etc/letsencrypt/renewal/*.conf; do
            [[ -f "$_ref" ]] || continue
            grep -q "^dns_cloudflare_credentials *= *${_f}$" "$_ref" 2>/dev/null || continue
            _root=$(basename "$_ref" .conf)
            _new="${CF_CONFIG_DIR}/domain_$(domain_to_ini_name "$_root").ini"
            if [[ -f "$_new" ]]; then
                sed -i "s|^\(dns_cloudflare_credentials *= *\).*|\1${_new}|" "$_ref"
                log_info "renewal 凭证已改指: ${_root} → domain_$(domain_to_ini_name "$_root").ini"
            else
                log_warn "${_root} 的续期仍引用 ${_base}，但它已不在配置表中；保留该文件以免续期失败"
                continue 2
            fi
        done

        rm -f "$_f"
        log_info "已删除配置表不再引用的 CF 文件: ${_base}"
    done
}


# ── 域名分配表备份/恢复 ──────────────────────────────────────
# 只备份 CF 账号 + 域名分配表（.config.tsv / config.txt），不含 state
# 凭据（UUID/密码/订阅路径在 config.env，不在此列）。重装后恢复此表，
# 再跑选项 1 即可按表重建；凭据由脚本重新生成。
_domain_table_dir() {
    local d="${EDIT_NODES_DATA_DIR:-${STATE_DIR:-/etc/xray-deploy}}"
    if [[ ! -f "${d}/.config.tsv" && -f "/root/.config.tsv" ]]; then
        d="/root"
    fi
    echo "$d"
}

backup_domain_table() {
    local src_dir src dest_dir dest
    src_dir=$(_domain_table_dir)
    src="${src_dir}/.config.tsv"
    if [[ ! -f "$src" ]]; then
        log_error "未找到域名分配表: ${src}（先用选项 1 配置并按 S 保存）"
        return 1
    fi
    dest_dir="/root/domain-table-backup"
    mkdir -p "$dest_dir"
    chmod 700 "$dest_dir"
    dest="${dest_dir}/config-$(date +%Y%m%d-%H%M%S).tsv"
    cp -p "$src" "$dest"
    chmod 600 "$dest"
    [[ -f "${src_dir}/config.txt" ]] && cp -p "${src_dir}/config.txt" "${dest%.tsv}.txt" && chmod 600 "${dest%.tsv}.txt"
    log_info "备份完成（仅 CF 账号 + 域名分配表，不含节点凭据）"
    log_info "  来源: ${src}"
    log_info "  备份位置: ${dest}"
    log_warn "  表内含 CF API 令牌，请把该文件复制到本机以外保存（如下载到本地/云盘）"
}

restore_domain_table() {
    local dest_dir src dest
    dest_dir="/root/domain-table-backup"
    local latest=""
    latest=$(ls -t "${dest_dir}"/config-*.tsv 2>/dev/null | head -1)
    echo "  备份目录: ${dest_dir}"
    [[ -n "$latest" ]] && echo "  最新备份: ${latest}"
    read -rp "  输入要恢复的备份文件路径 [默认: ${latest:-无}]: " src
    src="${src:-$latest}"
    if [[ -z "$src" || ! -f "$src" ]]; then
        log_error "备份文件不存在: ${src:-（未指定）}"
        log_info "  请先把备份文件放到 ${dest_dir}/ 下，或输入其完整路径"
        return 1
    fi
    if ! grep -qP "\t" "$src"; then
        log_error "文件格式不对（不是域名分配表 TSV）: ${src}"
        return 1
    fi
    local target_dir
    target_dir="${EDIT_NODES_DATA_DIR:-${STATE_DIR:-/etc/xray-deploy}}"
    mkdir -p "$target_dir"
    dest="${target_dir}/.config.tsv"
    if [[ -f "$dest" ]]; then
        cp -p "$dest" "${dest}.bak-$(date +%Y%m%d%H%M%S)"
        log_info "现有表已备份为: ${dest}.bak-*"
    fi
    cp -p "$src" "$dest"
    chmod 600 "$dest"
    [[ -f "${src%.tsv}.txt" ]] && cp -p "${src%.tsv}.txt" "${target_dir}/config.txt" && chmod 600 "${target_dir}/config.txt"
    log_info "恢复完成（仅 CF 账号 + 域名分配表）"
    log_info "  来源: ${src}"
    log_info "  恢复位置: ${dest}"
    log_info "  下一步: 跑选项 1 配置域名表，按表处理 CF/证书并重建下游"
}

# ── 模块入口 ─────────────────────────────────────────────────
run_cert() {
    # 保存调用方的 errexit 状态并在返回时恢复：菜单子 shell 里 set -e 本被
    # || 上下文抑制，无条件 set -e 会让后续全流程任意非零命令静默中断
    local _saved_opts=$-
    set +e
    trap 'trap - RETURN; [[ "${_saved_opts:-}" == *e* ]] && set -e || set +e' RETURN
    log_step "========== SSL 证书申请 =========="

    # 自动迁移旧格式 CF 账号文件
    migrate_cf_account_files

    # 子菜单（2026-09-30 由 6 项并为 3 项：新增 CF 账号 / 新增域名 / 补证书
    # 原本是三条独立的交互式流程，与配置表完全平行；现已全部由「配置域名表」
    # 按表内容自动判定，且填完表自动级联重建下游。旧序号 2/3/4 的输入会落到
    # `*`（=配置域名表），对用户仍是"改域名"的语义；唯一歧义是 2 号从
    # "新增 CF 账号"变成了"更新 Certbot"。）
    echo ""
    echo "  请选择操作："
    echo "  1. 配置域名表（填表 → 自动处理新增CF账号/新增域名/补证书，并重建下游）"
    echo "  2. 检查/更新 Certbot 及 DNS 插件"
    echo "  3. 刷新/修复域名协议分配（同样先打开这张表，改完再刷新）"
    echo "  4. 备份域名分配表（仅 CF 账号+域名分配 → /root/domain-table-backup/）"
    echo "  5. 恢复域名分配表（从 /root/domain-table-backup/ 恢复到配置表目录）"
    echo ""
    read -rp "  请选择 [1-5，默认1]: " cert_choice
    cert_choice="${cert_choice:-1}"

    # ⚠️ 选项 3 **不再直接跑 refresh_domain_assignments**：用户的诉求是
    # 「刷新修改域名以表格的方式呈现」「为什么不能像1这样显示完整表格修改」——
    # 他要的是刷新这条路上**先看到那张完整的、能改的表**（与选项 1 同一张表），
    # 而不是一张只读的一览（旧行为：直接打 7 行汇总，改不了，他还得退回选项 1）。
    # 故 1 与 3 走**同一条路**（下面这段就是选项 1 的完整流程：打开表 → 应用表内容 →
    # 级联重建），差别只在 3 最后多跑一轮 refresh_domain_assignments。
    # 若按 Q 退出未改表，行为与旧的「纯刷新」基本一致（多走一遍幂等的应用逻辑）。
    local _also_refresh=0
    case "$cert_choice" in
        2)
            update_certbot_deps
            return
            ;;
        4)
            backup_domain_table
            return
            ;;
        5)
            restore_domain_table
            return
            ;;
        3)
            _also_refresh=1
            ;;
    esac

    # ── 选项 1（默认）：配置域名表 ──

    # 1. 安装 certbot
    install_certbot

    # 2. 运行 edit_nodes.py 配置 API 令牌、域名、协议和模式
    log_step "运行 edit_nodes.py 配置"
    local edit_nodes_script
    if ! edit_nodes_script=$(resolve_edit_nodes_script); then
        log_error "未找到 edit_nodes.py（git 模式应位于仓库根目录；curl 模式需能访问 ${BASE_URL}）"
        return 1
    fi
    # 数据目录固定为 STATE_DIR（理由见 EDIT_NODES_DATA_DIR 定义处）：git / curl
    # 两种启动方式算出同一个值，不会各看各的表；写与读共用这个局部变量。
    local edit_nodes_dir="${EDIT_NODES_DATA_DIR:-${STATE_DIR:-/etc/xray-deploy}}"

    # 兼容历史落点：7db1482~5d5afdd 之间那几版的默认目录是 /root（更早是硬编码
    # /root 兜底），5d5afdd 那一版又算成仓库根。表是**用户资产**，不该因为脚本
    # 换了个算法就「找不到自己的配置」——主目录里没有表时，依次回退到历史落点。
    # 只有「确实存在表」才回退：空目录回退没有意义，还会掩盖真正的首次安装。
    # 回退后读与写都用这个目录（保持单点，不制造第二个分叉）。
    if [[ ! -f "${edit_nodes_dir}/.config.tsv" ]]; then
        local _legacy
        for _legacy in "/root" "$(dirname "$edit_nodes_script")"; do
            [[ "$_legacy" == "$edit_nodes_dir" ]] && continue
            if [[ -f "${_legacy}/.config.tsv" ]]; then
                log_warn "配置表不在 ${edit_nodes_dir}，改用历史落点：${_legacy}/.config.tsv"
                log_warn "  建议迁移（迁完就不再走回退）："
                log_warn "    mkdir -p '${edit_nodes_dir}' && /usr/bin/cp -p '${_legacy}/.config.tsv' '${_legacy}/config.txt' '${edit_nodes_dir}/'"
                edit_nodes_dir="$_legacy"
                break
            fi
        done
    fi
    log_info "配置表目录: $edit_nodes_dir"

    # 快照「进入本流程前」的域名集合，供第 3b 步清理已从配置表移除的陈旧域名。
    # 必须显式从 state 读取：本函数可由主菜单直接进入，此前内存中未必加载过。
    load_domain_state
    OLD_DOMAINS=("${ALL_DOMAINS[@]}")

    # 快照各协议槽位域名，供步骤 12 判断是否需要级联重建下游配置。
    # 与 refresh_domain_assignments 同款范式（读 state 文件而非内存变量）。
    local -a _slot_names=(XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN ANYTLS_DOMAIN HYSTERIA2_DOMAIN NAIVE_DOMAIN)
    local -A _before_dom=()
    local _sn
    for _sn in "${_slot_names[@]}"; do
        _before_dom[$_sn]=$(get_state "$_sn" "")
    done

    # 表格前后各取一次指纹，用来区分「按 S 保存了改动」与「按 Q 什么都没写」。
    # 注意 edit_nodes.py 只在按 S 时写文件，按 Q/^C 一个字节都不写。
    TSV_FILE="${edit_nodes_dir}/.config.tsv"
    local _tsv_before=""
    [[ -f "$TSV_FILE" ]] && _tsv_before=$(md5sum "$TSV_FILE" 2>/dev/null | cut -d' ' -f1)

    local _en_mode="" ; local -a _en_args=()
    read -rp "编辑方式：1=表格（默认） 2=分步向导 [1]: " _en_mode || _en_mode=""
    [[ "$_en_mode" == "2" ]] && _en_args=(--wizard)
    python3 "$edit_nodes_script" "$edit_nodes_dir" "${_en_args[@]}"
    # 编辑后，用户按 S 保存并退出，或按 Q 放弃退出。

    # 3. 解析 edit_nodes.py 生成的配置并更新 Cloudflare 账号和域名设置
    if [[ ! -f "$TSV_FILE" ]]; then
        log_error "未找到配置表 $TSV_FILE"
        log_error "  编辑界面里按 S 才会写出该文件；按 Q/^C 退出则不写（属正常）。"
        log_error "  要配置域名请重跑本项，在界面里填好并按 S 保存。"
        return 1
    fi

    # 表已存在且按 Q 退出（内容与进来时逐字节相同）→ 沿用现有表继续往下走。
    # 这正是原「仅补申请证书」菜单项的用法：只想补证书、不想改表时按 Q 即可。
    # 旧代码在这里直接 return 1 报错，把该用法打死了，与下面注释「视为无更改」
    # 也自相矛盾。按 S 无改动与按 Q 内容相同，两者无法也不必区分。
    local _tsv_after
    _tsv_after=$(md5sum "$TSV_FILE" 2>/dev/null | cut -d' ' -f1)
    if [[ -n "$_tsv_before" && "$_tsv_before" == "$_tsv_after" ]]; then
        log_info "配置表未改动，沿用现有表继续"
    fi

    # 初始化
    declare -A domain_protocols   # key: domain, value: set of protocols (空格分隔)
    declare -A domain_mode        # key: domain, value: mode (cdn 或 direct)
    declare -A account_tokens     # key: API token, value: account index
    declare -A token_to_account   # key: API token, value: account index (same as above)
    declare -A domain_to_token    # key: domain, value: API token
    declare -A primary_domains    # key: protocol slot (xray-xhttp, etc.), value: domain
    # 协议名 → 系统槽位标签。只能 declare 在此处（函数内）：模块由 load_module()
    # 里的 source 加载，文件作用域的 declare 会变成那个函数的局部变量而失效
    # （详见 _tsv_split 下方 config_table_slot_domains 的说明）。
    declare -A protocol_map=(
        ["vless-xhttp"]="xray-xhttp"
        ["vless-grpc"]="xray-grpc"
        ["vless-xhttp-reality"]="xhttp-reality"
        ["vless-reality"]="xray-reality"
        ["Sing-Box AnyTLS"]="singbox"
        ["Hysteria2"]="hysteria2"
        ["Naiveproxy"]="naiveproxy"
    )

    # 读取 TSV 文件
    local _line
    local -a _tsv_domains=()
    account_index=1
    while IFS= read -r _line; do
        _tsv_split "$_line" api_token protocol domain mode
        # 跳过空行
        [[ -z "$domain" && -z "$protocol" && -z "$api_token" && -z "$mode" ]] && continue
        # 去除首尾空格
        api_token="$(echo "$api_token" | xargs)"
        protocol="$(echo "$protocol" | xargs)"
        domain="$(echo "$domain" | xargs | tr '[:upper:]' '[:lower:]')"
        mode="$(echo "$mode" | xargs)"

        # 如果域名为空，跳过此行（不处理）
        if [[ -z "$domain" ]]; then
            continue
        fi
        # 配置表内的域名集合（第 3b 步清陈旧域名的「保留集」）
        _tsv_domains+=("$domain")

        # 记录 API token 对应的账号（如果 token 不为空）
        # 注：本脚本运行在 install.sh 的 set -euo pipefail 之下，关联数组取未赋值
        # 的 key 会被当成 unbound variable 直接中止，故一律用 ${arr[key]:-} 取值。
        if [[ -n "$api_token" ]]; then
            if [[ -z "${account_tokens[$api_token]:-}" ]]; then
                account_tokens[$api_token]=$account_index
                ((account_index++))
            fi
            domain_to_token[$domain]=$api_token
        fi

        # 记录协议和模式
        if [[ -n "$protocol" && -n "${protocol_map[$protocol]:-}" ]]; then
            sys_proto="${protocol_map[$protocol]:-}"
            if [[ -z "${domain_protocols[$domain]:-}" ]]; then
                domain_protocols[$domain]="$sys_proto"
            else
                # 避免重复
                if [[ ! " ${domain_protocols[$domain]:-} " =~ " ${sys_proto} " ]]; then
                    domain_protocols[$domain]="${domain_protocols[$domain]:-} $sys_proto"
                fi
            fi
        fi

        if [[ -n "$mode" ]]; then
            # 标准化模式
            if [[ "$mode" == "直连" ]]; then
                norm_mode="direct"
            else
                norm_mode="cdn"
            fi
            domain_mode[$domain]=$norm_mode
        fi

        # 如果这是固定行（行号从0开始），记录主要域名
        # 我们需要要知道当前行号；但我们在读取 TSV 时没有行号。
                # 为了简单，我们跳过此处的主要域名设置，稍后我们将通过另一种方式处理。
        # 实际上，我们可以在读取时保持行号，但为了简化，我们稍后从固定行中读取域名来设置主要域名。
        # 我们将在处理完所有行后，再根据固定行的域名设置主要域名。
    done < "$TSV_FILE"

    # 根据固定行设置主要域名（假设 TSV 文件的前 7 行对应固定行）
    # 我们需要重新读取 TSV 文件以获取行号，或者我们可以在上面的循环中保存行号。
    # 为了简单，我们重新读取文件并跟踪行号。
    row=0
    while IFS= read -r _line; do
        _tsv_split "$_line" api_token protocol domain mode
        [[ -z "$domain" && -z "$protocol" && -z "$api_token" && -z "$mode" ]] && continue
        api_token="$(echo "$api_token" | xargs)"
        protocol="$(echo "$protocol" | xargs)"
        domain="$(echo "$domain" | xargs | tr '[:upper:]' '[:lower:]')"
        mode="$(echo "$mode" | xargs)"
        if [[ $row -lt 7 ]]; then
            if [[ -n "$domain" && -n "${protocol_map[$protocol]:-}" ]]; then
                sys_proto="${protocol_map[$protocol]:-}"
                primary_domains[$sys_proto]=$domain
            fi
        fi
        ((row++))
    done < "$TSV_FILE"

    # 3b-0. 空表护栏：_purge_stale_domains 没有空表保护，_keep 为空时会把
    # OLD_DOMAINS 全部判为陈旧 → 清 DOMAIN_REGISTRY、删 domain_*.ini、
    # certbot delete 删掉所有证书。合并后「配置域名表」是唯一入口，手滑清空
    # 域名列的概率大增，所以宁可在此中止（不写任何配置/证书），也不静默自毁。
    if (( ${#_tsv_domains[@]} == 0 )); then
        log_error "配置表里一个域名都没有，疑似误清空，已中止（未改动任何配置/证书）"
        log_error "  确实要停用全部域名请走 「维护 → 卸载/清理」；只改协议请保留域名列。"
        return 1
    fi
    # ⚠️ 内置占位符 example.com（RFC 2606 保留域，不可能有真证书）= 表根本没被填过。
    # 这条比空表更危险：表**非空**，看起来正常，于是 _purge_stale_domains 把本机
    # 真实域名全判为「已不在表中」，清 DOMAIN_REGISTRY、删 domain_*.ini、
    # certbot delete **一次删光所有证书**。实机已发生过一次（表是 edit_nodes.py
    # 的默认值落在 /root，用户按 1 直接跑完），故在此硬拦。
    local _placeholder_dom=""
    for _d in ${_tsv_domains[@]+"${_tsv_domains[@]}"}; do
        [[ "$_d" == "example.com" ]] && { _placeholder_dom="$_d"; break; }
    done
    if [[ -n "$_placeholder_dom" ]]; then
        log_error "配置表仍是 edit_nodes.py 的内置默认值（$HOME 下的占位符 example.com），已中止"
        log_error "  这不是本机配置。继续跑会删掉本机已注册的全部域名与证书，故直接停。"
        log_error "  请在表格里填好自己的域名与 Cloudflare API 令牌，按 S 保存后再跑。"
        log_error "  确实要停用全部域名请走 「维护 → 卸载/清理」。"
        return 1
    fi

    # 3b. 清理已从配置表移除的陈旧域名（注册表 + 标签 + domain ini + 证书）
    if ! _purge_stale_domains "${_tsv_domains[@]}"; then
        log_error "域名清理未获确认，已中止本次配置（此后未再改动任何配置/证书）"
        return 1
    fi

    # 4. 创建 Cloudflare 账号 ini 文件（基于唯一的 API token）
    # 无条件覆写：配置表是令牌的唯一事实来源。索引相同的账号在换令牌后若沿用
    # 旧文件，domain_*.ini 会拿到过期令牌，DNS-01 必然失败。
    mkdir -p "$CF_CONFIG_DIR"
    chmod 700 "$CF_CONFIG_DIR"
    CF_ACCOUNT_COUNT=0
    for token in "${!account_tokens[@]}"; do
        idx="${account_tokens[$token]}"
        ini_file="${CF_CONFIG_DIR}/cf_account_${idx}.ini"
        cat > "$ini_file" << EOF
# Cloudflare API Token - 账号 ${idx}
dns_cloudflare_api_token = ${token}
EOF
        chmod 600 "$ini_file"
        log_info "写入 CF 账号文件: $ini_file"
        # 取最大索引而非最后一次遍历值：account_tokens 是关联数组，遍历顺序不定，
        # 直接赋值会把账号总数写小，导致最大的账号被下游漏掉。
        (( idx > CF_ACCOUNT_COUNT )) && CF_ACCOUNT_COUNT=$idx
    done
    save_state "CF_ACCOUNT_COUNT" "$CF_ACCOUNT_COUNT"

    # 5. 为每个域名链接到对应的 CF 账号（基于其 API token）
    for domain in "${!domain_to_token[@]}"; do
        token="${domain_to_token[$domain]}"
        idx="${account_tokens[$token]}"
        ini_file="${CF_CONFIG_DIR}/cf_account_${idx}.ini"
        # 创建 domain_<root>.ini 文件
        root_domain=$(echo "$domain" | awk -F. '{print $(NF-1)"."$NF}')
        filebase=$(echo "$root_domain" | tr '.' '_')
        domain_ini="${CF_CONFIG_DIR}/domain_${filebase}.ini"
        if [[ -f "$ini_file" ]]; then
            cp "$ini_file" "$domain_ini"
            chmod 600 "$domain_ini"
            # 移除可能的 email 行（如果存在）
            sed -i '/^[[:space:]]*dns_cloudflare_email/d' "$domain_ini"
            log_info "域名 *.${domain} → 账号${idx} (${domain_ini})"
        else
            log_warn "找不到 CF 账号文件（token 对应的账号未配置）"
        fi
    done

    # 5b. 清理配置表不再引用的 CF 账号文件（换账号 / 账号数变少 / 旧命名残留）
    _purge_orphan_cf_files

    # 6. 注册域名并设置其模式和协议
    # 按配置表顺序遍历（而非 "${!domain_protocols[@]}" 的 hash 顺序）：ALL_DOMAINS /
    # CDN_DOMAINS / DIRECT_DOMAINS 是注册顺序的派生结果，而 _resolve_protocol_primary
    # 在多候选时取"最新注册"那个，hash 顺序会让主域在多次运行间漂移。
    for domain in "${_tsv_domains[@]}"; do
        [[ -z "${domain_protocols[$domain]:-}" ]] && continue   # 协议列无法识别的行不注册
        # 获取模式（如果未设置，则根据协议推断：如果协议包含 xray-xhttp 或 xray-grpc 则为 cdn，否则 direct）
        mode="${domain_mode[$domain]:-}"
        if [[ -z "$mode" ]]; then
            # 默认推断：如果有 xray-xhttp 或 xray-grpc 则为 cdn
            if [[ " ${domain_protocols[$domain]:-} " =~ " xray-xhttp " || " ${domain_protocols[$domain]:-} " =~ " xray-grpc " ]]; then
                mode="cdn"
            else
                mode="direct"
            fi
        fi
        # 协议列表（空格分隔转换为逗号分隔）
        proto_list="${domain_protocols[$domain]}"
        proto_list="${proto_list// /,}"
        # 注册域名
        register_domain "$domain" "$mode" "$proto_list"
        log_info "已注册域名: $domain [mode=$mode, proto=$proto_list]"
    done

    # 7. 设置主要域名（协议槽位）
    # ⚠️ 这里写的 7 个键，紧接着的第 8 步 rebuild_protocol_domains 会**无条件按域名
    # 标签重推覆盖**（install.sh:798-804）。真正的事实来源是每个域上的
    # DOMAIN_PROTO_<域> 标签，不是这几次 save_state。所以「表里清空某行的域名」
    # 要真正生效，必须让该域**掉标签** —— 只把键写空没用，rebuild 会把旧域填回来。
    for slot in "${!primary_domains[@]}"; do
        domain="${primary_domains[$slot]}"
        case "$slot" in
            "xray-xhttp") save_state "XHTTP_DOMAIN" "$domain" ;;
            "xray-grpc") save_state "GRPC_DOMAIN" "$domain" ;;
            "xhttp-reality") save_state "XHTTP_REALITY_DOMAIN" "$domain" ;;
            "xray-reality") save_state "REALITY_DOMAIN" "$domain" ;;
            "singbox") save_state "ANYTLS_DOMAIN" "$domain" ;;
            "hysteria2") save_state "HYSTERIA2_DOMAIN" "$domain" ;;
            "naiveproxy") save_state "NAIVE_DOMAIN" "$domain" ;;
        esac
        log_info "设置主要域名 $slot = $domain"
    done

    # 7b. 表里 Reality 行留空 = 该槽「借公共 SNI」。
    #     第 6 步注册走 register_domain 的 merge 语义（install.sh:245
    #     merge_domain_protocols）—— 只加不减，所以「把这个域从 reality 行挪走」
    #     不会摘掉它身上的 xray-reality/xhttp-reality 标签，rebuild 便继续把它当
    #     自建域、REALITY_DOMAIN 照旧填回来。结果就是表说「借公共」、state 却说
    #     「自建」，正是「协议服务 → Xray → 配置/重新配置」与表打架的根因（用户 2026-09-30 点名的那条）。
    #     故此处对两个 Reality 槽补一次显式摘标签，让表真正说了算。
    if [[ -z "${primary_domains[xray-reality]:-}" || -z "${primary_domains[xhttp-reality]:-}" ]]; then
        if ! declare -F reality_untag_self_domain >/dev/null 2>&1; then
            declare -F load_module >/dev/null 2>&1 && load_module xray >/dev/null 2>&1 || true
        fi
    fi
    local _rz_key _rz_tag _rz_cur
    for _rz_key in REALITY_DOMAIN XHTTP_REALITY_DOMAIN; do
        if [[ "$_rz_key" == "REALITY_DOMAIN" ]]; then _rz_tag="xray-reality"; else _rz_tag="xhttp-reality"; fi
        # 表里该行填了域名（= 要自建该域）→ 不动，交给第 6/8 步
        [[ -n "${primary_domains[$_rz_tag]:-}" ]] && continue
        _rz_cur="$(get_state "$_rz_key" "")"
        [[ -z "$_rz_cur" ]] && continue
        if declare -F reality_untag_self_domain >/dev/null 2>&1; then
            log_warn "${_rz_tag} 在配置表里未填域名 → 摘除 ${_rz_cur} 的自建标签（= 切回借公共 SNI）"
            reality_untag_self_domain "$_rz_cur" "$_rz_tag" || true
        else
            log_warn "xray 模块不可用，${_rz_cur} 的 ${_rz_tag} 标签可能残留（请到「协议服务 → Xray → 配置/重新配置」处理）"
        fi
    done

    # 8. 重建协议域名（更新 state 中的 ALL_DOMAINS、CDN_DOMAINS、DIRECT_DOMAINS 等）
    rebuild_protocol_domains
    load_domain_state

    # 9. 保存域名配置（生成 domain_map.conf）
    save_domain_config
    log_info "域名配置已保存"

    # 10. 检查已有证书，有则跳过申请
    if check_existing_certs; then
        log_info "所有域名证书已存在，跳过申请"
        CERT_SUCCESS_ROOTS=()
        CERT_RENEWED_ROOTS=()
        CERT_EXISTING_ROOTS=()
        CERT_FAILED_ROOTS=()
        FAILED_CF_ACCOUNTS=()
        save_cert_request_status
        show_cert_request_summary
    else
        request_certificates
    fi

    # 11. 配置自动续期
    setup_auto_renew

    # 12. 级联重建下游配置（照抄 refresh_domain_assignments 的槽位 diff 范式）。
    # 配置表改了域名/协议/模式后，Nginx(SNI map/servers.conf/伪装 webroot)、Xray、
    # Sing-Box、Naive、Hysteria2、Unbound 域名清单、客户端订阅都得跟着重生成，
    # 否则证书换了新域、服务端却还在用旧域。原来只有旧菜单 2/3 末尾调了一次
    # do_conf_nginx，且不覆盖 Xray 等 —— 现在统一走这个通用入口（它内部已含
    # do_conf_nginx 全量），不必再单独调。
    local -a _changed_slots=()
    for _sn in "${_slot_names[@]}"; do
        if [[ "${_before_dom[$_sn]:-}" != "$(get_state "$_sn" "")" ]]; then
            _changed_slots+=("$_sn")
        fi
    done

    if (( ${#_changed_slots[@]} == 0 )); then
        log_info "域名分配无变化，跳过配置级联重建（幂等）"
    else
        echo ""
        log_warn "检测到域名分配变化，触发相关配置级联重建："
        local -A _slot_tag=( [XHTTP_DOMAIN]=xhttp     [GRPC_DOMAIN]=grpc \
                             [REALITY_DOMAIN]=reality [XHTTP_REALITY_DOMAIN]=xhttp-reality \
                             [ANYTLS_DOMAIN]=anytls \
                             [HYSTERIA2_DOMAIN]=hysteria2 [NAIVE_DOMAIN]=naive )
        local _ch
        for _ch in "${_changed_slots[@]}"; do
            printf "  %-16s %s → %s\n" "${_ch}" "${_before_dom[$_ch]:-<空>}" "$(get_state "$_ch" "")"
        done

        local -a _changed_tags=()
        for _ch in "${_changed_slots[@]}"; do
            _changed_tags+=("${_slot_tag[$_ch]}")
        done
        regen_after_domain_change "${_changed_tags[@]}"
    fi

    log_info "========== SSL 证书模块完成 =========="
    echo ""
    log_info "Cert path (Let's Encrypt default):"
    echo "  fullchain: /etc/letsencrypt/live/<root-domain>/fullchain.pem"
    echo "  privkey:   /etc/letsencrypt/live/<root-domain>/privkey.pem"
    echo ""
    log_info "账号映射文件（可随时查看/手动修改）："
    list_domain_ini_files | while read -r f; do echo "  $f"; done

    # 选项 3：走完上面这条「完整表格 → 应用」的路之后，再补一轮刷新/修复
    # （重建协议→域名映射、清理陈旧标签、级联重建下游），最后打出那张带框的一览表。
    if (( _also_refresh )); then
        echo ""
        refresh_domain_assignments
    fi
    [[ "$_saved_opts" == *e* ]] && set -e || set +e
}
