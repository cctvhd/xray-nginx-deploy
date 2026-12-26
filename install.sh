#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# 公共工具函数（安装主程序与各模块共享）
# ============================================================

# ── IPv6 优先判断：双栈或纯 IPv6 时启用 ───────────────────
is_ipv6_preferred() {
    case "${HW_DUAL_STACK:-}" in
        "dual-stack"|"ipv6-only"|"ipv6")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# ── geosite:cn 误杀例外（Google 域名被上游 cn 分类收录）──────
# gstatic.com 等被 geosite 的 cn 分类收录，Hy2 的 reject(geosite:cn)
# 会误杀，Xray/SingBox 的 geosite:cn→warp 会错走 WARP 出口。
# 三处模块从这份共享列表生成各自语法（Hy2 suffix: / Xray domain: /
# SingBox domain_suffix），例外规则排在 geosite:cn 规则之前。
# 以后发现新的误杀域名只改这里一处。
GEOSITE_CN_EXCEPTION_DOMAINS=(gstatic.com googleapis.com gvt2.com)

# ============================================================
# xray-nginx-deploy main entry
# GitHub: https://github.com/cctvhd/xray-nginx-deploy
# ============================================================

BASE_URL="https://raw.githubusercontent.com/cctvhd/xray-nginx-deploy/main"
# curl 模式下 BASH_SOURCE 是 /dev/fd/63 之类 (甚至为空), dirname 会算出
# 当前目录, 若恰在仓库目录里运行就会误判成本地 git 模式去 cp 本地模块。
# 只有 BASH_SOURCE 是真实文件时才认本地 modules 目录。
if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
    MODULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/modules"
else
    MODULES_DIR="/nonexistent-curl-mode/modules"
fi
# 用 :- 默认赋值而非无条件覆写：测试/嵌入 harness 可在 source 前 export
# STATE_DIR/STATE_FILE 指向临时路径（真隔离）；正常运行未导出时落到默认路径。
: "${STATE_DIR:=/etc/xray-deploy}"
: "${STATE_FILE:=${STATE_DIR}/config.env}"
LOCAL_MODULES_DIR="${STATE_DIR}/modules"

DEFAULT_MODULES=(system unbound nginx cert xray singbox hysteria2 naive mosdns warp client sync security firewall crowdsec cleanup uninstall upgrade)
ALL_MODULES=()

init_module_list() {
    local module_name manifest
    ALL_MODULES=()

    if [[ -d "$MODULES_DIR" ]]; then
        while IFS= read -r module_name; do
            [[ -n "$module_name" ]] && ALL_MODULES+=("$module_name")
        done < <(find "$MODULES_DIR" -maxdepth 1 -type f -name '*.sh' -printf '%f\n' 2>/dev/null \
            | sed 's/\.sh$//' \
            | sort)
    fi

    if (( ${#ALL_MODULES[@]} > 0 )); then
        return
    fi

    manifest="${LOCAL_MODULES_DIR}/modules.list"
    if [[ -f "$manifest" ]]; then
        while IFS= read -r module_name; do
            [[ -z "$module_name" || "$module_name" == \#* ]] && continue
            ALL_MODULES+=("$module_name")
        done < "$manifest"
    fi

    if (( ${#ALL_MODULES[@]} > 0 )); then
        return
    fi

    if command -v curl >/dev/null 2>&1; then
        while IFS= read -r module_name; do
            [[ -z "$module_name" || "$module_name" == \#* ]] && continue
            ALL_MODULES+=("$module_name")
        done < <(curl -fsSL "${BASE_URL}/modules/modules.list" 2>/dev/null || true)
    fi

    if (( ${#ALL_MODULES[@]} == 0 )); then
        ALL_MODULES=("${DEFAULT_MODULES[@]}")
    fi
}

init_module_list

RED='\033[1;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;36m'
CYAN='\033[0;36m'
WHITE='\033[0;97m'
GRAY='\033[0;90m'
NC='\033[0m'
if [[ -n "${NO_COLOR:-}" ]]; then
    RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; WHITE=''; GRAY=''; NC=''
fi

log_info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "${CYAN}[STEP]${NC} $*"; }

# ── 表格渲染（带边框 + 东亚宽度感知）────────────────────────
# stdin 每行 = \x01 分隔的单元格（$1 = 逗号分隔的各列显示宽度）；
# 单行内容恰为 __RT_SEP__ 时输出一条横线（用于表头下 / 分组之间）。
# 输出形如（首尾自动补边框，与 edit_nodes.py 的配置表**同一视觉语言**）：
#   +------+--------------+--------------------+
#   | 表行 | 协议槽位     | 域名               |
#   +------+--------------+--------------------+
#   | 1    | VLESS-XHTTP  | example.com        |
#   +------+--------------+--------------------+
# ⚠️ 为什么要**画边框**（ASCII 的 + - |，与 edit_nodes.py 一致）：只有空格对齐、没有竖线的
#    输出，肉眼读起来是「一列列的文本」而不是表格 —— 用户 2026-09-30 的原话是
#    「我要的是表格」「你这是逗我吗」。他平时在配置表（「域名与证书 → 申请证书/配置表 → 配置域名表」）里看到的就是这种带框的
#    ASCII 表，**边框是「这是个表格」的视觉标志**，不是装饰。
# ⚠️ 为什么不用 printf "%-20s"：printf 按**字符数**补空格，而中文/全角符号在终端
#    占 2 列 —— 表头（多为中文）与数据行（多为 ASCII）从第二列起就差几个字符，
#    竖线对不齐，整张表是歪的。表格的全部价值在对齐，歪了等于没排。
#    本函数按真实显示宽度补空格，中英混排一律对齐（edit_nodes.py 的 cw()/wlen() 同理），
#    且**忽略 ANSI 颜色序列**（`\x1b[..m` 不计宽），故带色的单元格也能直接进来。
# 依赖 python3（配置表编辑器 edit_nodes.py 本就要求它）。
# ⚠️ modules/cert.sh 顶部有一份 `declare -F render_table || ...` 的**同实现兜底**，
#    改这里必须同步改那里：install.sh 与模块是两条独立更新通道，模块可能比
#    install.sh 新（curl 模式每次拉 / 「维护 → 同步模块」同步），那时模块调不到本函数会报
#    `render_table: command not found`，整张表变成一行报错（2026-09-30 实机踩到）。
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

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "请使用 root 权限运行此脚本"
        exit 1
    fi
}

# ── 获取全局文件锁，防止并发 ────────────────────────────────
acquire_lock() {
    local lock_file="${STATE_DIR}/install.lock"
    mkdir -p "$STATE_DIR" 2>/dev/null || lock_file="/tmp/xray-nginx-deploy.lock"
    exec {LOCK_FD}>"$lock_file"
    if ! flock -n "$LOCK_FD" 2>/dev/null; then
        log_error "另一个 xray-nginx-deploy 实例正在运行"
        exit 1
    fi
}

acquire_upgrade_lock() {
    local lock_file="${STATE_DIR}/upgrade.lock"
    mkdir -p "$STATE_DIR" 2>/dev/null || lock_file="/tmp/xray-nginx-deploy-upgrade.lock"
    exec {UPGRADE_LOCK_FD}>"$lock_file"
    if ! flock -n "$UPGRADE_LOCK_FD" 2>/dev/null; then
        log_error "另一个组件升级任务正在运行"
        exit 1
    fi
}

get_state() {
    local key="$1"
    local default="${2:-}"

    if [[ ! -f "$STATE_FILE" ]]; then
        echo "$default"
        return
    fi

    local value
    value=$(awk -F= -v k="$key" '$1 == k { v=substr($0, index($0, "=") + 1) } END { print v }' \
        "$STATE_FILE" 2>/dev/null | sed "s/^['\"]//;s/['\"]$//" || true)

    if [[ -n "$value" ]]; then
        echo "$value"
    else
        echo "$default"
    fi
}

save_state() {
    local key="$1"
    local value="$2"
    local escaped tmp_file

    mkdir -p "$STATE_DIR" || return 1
    chmod 700 "$STATE_DIR" || return 1
    touch "$STATE_FILE" || return 1
    chmod 600 "$STATE_FILE" || return 1

    escaped=$(printf '%s' "$value" | sed "s/'/'\\\\''/g")
    tmp_file="${STATE_FILE}.tmp.$$"

    # 原子写入：在内存构建完整内容 → 写 .tmp → mv（同 fs 下原子）
    # 任一步失败都不污染正式文件
    {
        grep -v "^${key}=" "$STATE_FILE" 2>/dev/null || true
        echo "${key}='${escaped}'"
    } > "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    chmod 600 "$tmp_file" 2>/dev/null || true
    mv -f "$tmp_file" "$STATE_FILE" || { rm -f "$tmp_file"; return 1; }
}

get_step() {
    get_state "$1" "0"
}

# ── 域名注册与重建 ──────────────────────────────────────────
_domain_state_suffix() {
    local domain="$1"
    echo "${domain//./_}"
}

# ── 静态模板分配（域名，协议）→ 模板 ──────────────────────────
# 模板池：assets/ 下的相对路径，EU 在前、NA 在后；新增模板追加到末尾
# （已分配的不受影响）。heritage 用子目录路径 fake-site-na/usa1/index.html，
# 以便保留其 Music/ 子目录。
TEMPLATE_POOL=(
    "fake-site-eu.html"
    "fake-site-eu-museum.html"
    "fake-site-eu-park.html"
    "fake-site-eu-vilnius.html"
    "fake-site-eu-spit.html"
    "fake-site-eu-kaunas.html"
    "fake-site-eu-trakai.html"
    "fake-site-na-journal.html"
    "fake-site-na-shoes.html"
    "fake-site-na-travel.html"
    "fake-site-na/usa1/index.html"
    "fake-site-na-yosemite.html"
    "fake-site-na-nyc.html"
    "fake-site-na-napa.html"
)
# 池子用尽时的回退模板（一定存在）。
TEMPLATE_FALLBACK="fake-site-eu.html"

# _template_state_key <域名> <协议>：转成合法的 state 键名。
# 例：(lt.avbv.tk, hysteria2) -> TEMPLATE_lt_avbv_tk_hysteria2
_template_state_key() {
    local domain="$1" protocol="$2"
    local d p
    d="$(_domain_state_suffix "$domain")"
    p="${protocol//./_}"; p="${p//-/_}"
    echo "TEMPLATE_${d}_${p}"
}

# assign_template <域名> <协议>：给 (域名, 协议) 分配一个静态模板。
# 规则：同一对只分配一次（幂等，重跑返回同一个）；不同对永不共用同一模板
# （取池子里第一个未被占用的）。结果记入 state，stdout 只输出模板相对路径
# （日志一律走 stderr，以免污染命令替换的返回值）。
assign_template() {
    local domain="$1" protocol="$2"
    local key existing used tpl
    key="$(_template_state_key "$domain" "$protocol")"
    existing="$(get_state "$key" "")"
    if [[ -n "$existing" ]]; then
        echo "$existing"
        return 0
    fi
    used="$(grep -E '^TEMPLATE_[A-Za-z0-9_]+=' "$STATE_FILE" 2>/dev/null | sed "s/^[^=]*=//;s/^['\"]//;s/['\"]$//" || true)"
    for tpl in "${TEMPLATE_POOL[@]}"; do
        if ! grep -qxF "$tpl" <<< "$used"; then
            save_state "$key" "$tpl"
            log_info "模板分配: ${domain}/${protocol} -> ${tpl}" >&2
            echo "$tpl"
            return 0
        fi
    done
    log_warn "模板池已用完，${domain}/${protocol} 回退到 ${TEMPLATE_FALLBACK}（将与其它域共用）" >&2
    save_state "$key" "$TEMPLATE_FALLBACK"
    echo "$TEMPLATE_FALLBACK"
    return 0
}

# fetch_template <模板相对路径> <目标文件>：把模板取到目标位置。
# 顺序：已安装 /etc/xray-deploy/assets/ → 仓库 assets/ → 远程 BASE_URL。
# 成功返回 0；本地源若有 Music/ 兄弟目录，一并复制到目标目录。
fetch_template() {
    local tpl="$1" dest="$2"
    local dest_dir src="" _here _repo
    dest_dir="$(dirname "$dest")"
    mkdir -p "$dest_dir" 2>/dev/null || true
    _here="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
    # 顺序：仓库 assets/（最新，source of truth）→ 已安装 → 远程。
    # 注意 /etc/xray-deploy/assets/ 可能滞后（现只有 heritage 一个文件），故放后。
    for _repo in "$_here" "$(dirname "$_here")" "${STATE_DIR:-/etc/xray-deploy}"; do
        if [[ -f "${_repo}/assets/${tpl}" ]]; then src="${_repo}/assets/${tpl}"; break; fi
    done
    if [[ -n "$src" ]]; then
        if cp "$src" "$dest" 2>/dev/null; then
            chmod 644 "$dest" 2>/dev/null || true
            log_info "静态模板已复制 (本地): ${src}" >&2
            _fetch_template_music "$src" "$dest_dir"
            return 0
        fi
        log_warn "本地模板复制失败: ${src}，尝试远程拉取" >&2
    fi
    if curl -fsSL "${BASE_URL}/assets/${tpl}" -o "$dest" 2>/dev/null; then
        chmod 644 "$dest" 2>/dev/null || true
        log_info "静态模板已拉取 (远程): ${BASE_URL}/assets/${tpl}" >&2
        return 0
    fi
    log_error "无法获取伪装模板 ${tpl}（本地与远程均失败），请手动将 index.html 放入 ${dest_dir}" >&2
    return 1
}

# _fetch_template_music <模板源文件> <目标目录>：源目录有 Music/ 则一并复制。
_fetch_template_music() {
    local src="$1" dest_dir="$2"
    local src_dir
    src_dir="$(dirname "$src")"
    if [[ -d "${src_dir}/Music" ]]; then
        cp -r "${src_dir}/Music" "${dest_dir}/Music" 2>/dev/null || true
        find "${dest_dir}/Music" -type f -exec chmod 644 {} \; 2>/dev/null || true
        log_info "已复制音乐文件: ${dest_dir}/Music/" >&2
    fi
}

domain_is_registered() {
    local domain="$1"
    local registry
    registry=$(get_state "DOMAIN_REGISTRY" "")
    [[ " ${registry} " == *" ${domain} "* ]]
}

merge_domain_protocols() {
    local existing="${1:-}" added="${2:-}"
    local result="" protocol

    for protocol in ${existing//,/ } ${added//,/ }; do
        [[ -z "$protocol" ]] && continue
        [[ ",${result}," == *",${protocol},"* ]] && continue
        result="${result:+$result,}$protocol"
    done

    echo "$result"
}

_save_state_verified() {
    local key="$1" value="$2" actual attempt rc

    for attempt in 1 2 3; do
        if save_state "$key" "$value"; then
            :
        else
            rc=$?
            log_warn "${key} 写入命令失败，退出码: ${rc}，正在重试 (${attempt}/3)"
            _debug_state_write "$key" "$value" ""
            sleep 0.2
            continue
        fi

        actual=$(get_state "$key" "")
        [[ "$actual" == "$value" ]] && return 0

        log_warn "${key} 写入验证失败，正在重试 (${attempt}/3)"
        _debug_state_write "$key" "$value" "$actual"
        sleep 0.2
    done

    log_error "${key} 写入失败，请检查 ${STATE_FILE}"
    _debug_state_write "$key" "$value" "$(get_state "$key" "")"
    return 1
}

_debug_state_write() {
    local key="$1" expected="$2" actual="${3:-}"

    log_warn "  期望值: [${expected}]"
    log_warn "  实际值: [${actual:-<空>}]"
    if [[ -d "$STATE_DIR" ]]; then
        log_warn "  状态目录: $(ls -ld "$STATE_DIR" 2>/dev/null || true)"
    else
        log_warn "  状态目录不存在: ${STATE_DIR}"
    fi
    if [[ -e "$STATE_FILE" ]]; then
        log_warn "  状态文件: $(ls -l "$STATE_FILE" 2>/dev/null || true)"
        log_warn "  ${key} 原始匹配行:"
        awk -F= -v k="$key" '$1 == k { printf "    %d:%s\n", NR, $0 }' "$STATE_FILE" 2>/dev/null || true
    else
        log_warn "  状态文件不存在: ${STATE_FILE}"
    fi
}

register_domain() {
    local domain="$1" mode="$2" protocols="$3"
    local suffix existing_protocols
    suffix=$(_domain_state_suffix "$domain")
    [[ -z "$domain" ]] && return 1

    existing_protocols=$(get_state "DOMAIN_PROTO_${suffix}" "")
    if domain_is_registered "$domain" && [[ -n "$existing_protocols" ]]; then
        protocols=$(merge_domain_protocols "$existing_protocols" "$protocols")
    fi

    _save_state_verified "DOMAIN_MODE_${suffix}" "$mode" || return 1
    _save_state_verified "DOMAIN_PROTO_${suffix}" "$protocols" || return 1

    local registry
    registry=$(get_state "DOMAIN_REGISTRY" "")
    if [[ " ${registry} " != *" ${domain} "* ]]; then
        registry="${registry:+$registry }$domain"
        _save_state_verified "DOMAIN_REGISTRY" "$registry" || return 1
    fi
}

# ── 解析协议槽位的主域名 ────────────────────────────────────
# 用法: _resolve_protocol_primary <slot> <候选1> [<候选2> ...]
# 0 候选 → 清空 + 输出空
# 1 候选 → 用之 + 设 DOMAIN_PRIMARY_<slot>
# 2+ 候选 → 优先用现有 DOMAIN_PRIMARY_<slot>（如仍在候选里），
#           否则用最后一个（最新注册），log_warn 提示用户
# 注意: 所有日志写 stderr，stdout 仅输出选中的域名
_resolve_protocol_primary() {
    local slot="$1"; shift
    local -a cands=("$@")
    local primary_key="DOMAIN_PRIMARY_${slot}"
    local current chosen

    if [[ ${#cands[@]} -eq 0 ]]; then
        save_state "$primary_key" ""
        echo ""
        return
    fi

    if [[ ${#cands[@]} -eq 1 ]]; then
        save_state "$primary_key" "${cands[0]}"
        echo "${cands[0]}"
        return
    fi

    # 多候选：先看是否已显式指定 PRIMARY 且仍在候选里
    current=$(get_state "$primary_key" "")
    if [[ -n "$current" ]]; then
        local c
        for c in "${cands[@]}"; do
            if [[ "$c" == "$current" ]]; then
                echo "$current"
                return
            fi
        done
    fi

    # 退回到最后一个候选（最新注册）
    chosen="${cands[-1]}"
    log_warn "协议槽位 ${slot} 有多个候选: ${cands[*]}" >&2
    log_warn "  未指定 DOMAIN_PRIMARY_${slot} 或已失效，自动选择最新: ${chosen}" >&2
    log_warn "  如需改主域名，可在编辑器或重配置时显式指定" >&2
    save_state "$primary_key" "$chosen"
    echo "$chosen"
}

# ════════════════════════════════════════════════════════════
# Preflight 配置健康互锁（5 项检查 + 软警告）
# ════════════════════════════════════════════════════════════
# 纯函数：只读 state，stderr 输出诊断，stdout 不污染
# 返回: 0 = 全过；非 0 = 至少一项硬失败
# 用法: preflight_config_check [<context>]
#       <context> 仅用于错误信息标注调用阶段（do_conf_nginx 等）
#
# 设计原则：
# - 任何 *_DOMAIN 为空时跳过对应槽位（首次安装/未启用不应阻塞）
# - Check 1 / 2 / 3 / 4a / 4c / 5b/c/d → 硬失败
# - Check 5a (domain_map.conf 漂移) → 软警告

_PREFLIGHT_FAIL_COUNT=0
_PREFLIGHT_WARN_COUNT=0

_preflight_fail() {
    # args: title, detail, impact, fix
    echo "" >&2
    echo -e "${RED}[PREFLIGHT FAIL]${NC} $1" >&2
    echo "  $2" >&2
    echo "  影响：$3" >&2
    echo "  修复：$4" >&2
    _PREFLIGHT_FAIL_COUNT=$((_PREFLIGHT_FAIL_COUNT + 1))
}

_preflight_warn() {
    echo "" >&2
    echo -e "${YELLOW}[PREFLIGHT WARN]${NC} $1" >&2
    echo "  $2" >&2
    echo "  影响：$3" >&2
    echo "  建议：$4" >&2
    _PREFLIGHT_WARN_COUNT=$((_PREFLIGHT_WARN_COUNT + 1))
}

# Check 1: nginx stream map SNI 唯一性（数据驱动）
# stream_slots 表列出所有进入 ssl_preread 路由表的槽位
# compatible_pairs 表列出允许同 SNI 的槽位对（架构上能合并的）
_preflight_check_sni_uniqueness() {
    local -a stream_slots=(
        "xray-xhttp:XHTTP_DOMAIN"
        "xray-grpc:GRPC_DOMAIN"
        "anytls:ANYTLS_DOMAIN"
        "naive:NAIVE_DOMAIN"
        # Reality 两节点自建域同样进 stream 预读路由（各自 SNI 独占，
        # 与 CDN/anytls/naive 或彼此都不允许同 SNI）；公共借 SNI 是第三方域，
        # 由 Check 2 与业务域比对。REALITY_DOMAIN==XHTTP_REALITY_DOMAIN 会在此命中。
        "xray-reality:REALITY_DOMAIN"
        "xhttp-reality:XHTTP_REALITY_DOMAIN"
    )
    # 同 SNI 允许的槽位对（双向）—— 当前架构会合并到同一 server 块
    local -a compatible_pairs=(
        "xray-xhttp:xray-grpc"
    )

    declare -A _compat=()
    local pair a b
    for pair in "${compatible_pairs[@]}"; do
        a="${pair%:*}"; b="${pair#*:}"
        _compat["${a}|${b}"]=1
        _compat["${b}|${a}"]=1
    done

    declare -A _dom_slots=()
    local entry slot var domain
    for entry in "${stream_slots[@]}"; do
        slot="${entry%:*}"; var="${entry#*:}"
        domain="${!var:-}"
        domain="${domain,,}"
        [[ -z "$domain" ]] && continue
        _dom_slots["$domain"]+="${slot} "
    done

    local d slots_str
    for d in "${!_dom_slots[@]}"; do
        slots_str="${_dom_slots[$d]}"
        local -a slots_arr
        read -ra slots_arr <<< "$slots_str"
        (( ${#slots_arr[@]} < 2 )) && continue

        local i j ok=true
        for ((i=0; i<${#slots_arr[@]}; i++)); do
            for ((j=i+1; j<${#slots_arr[@]}; j++)); do
                if [[ -z "${_compat["${slots_arr[i]}|${slots_arr[j]}"]:-}" ]]; then
                    ok=false; break 2
                fi
            done
        done
        if ! $ok; then
            _preflight_fail \
                "Check 1: SNI 唯一性冲突" \
                "域名 ${d} 同时分配给槽位: ${slots_arr[*]}" \
                "nginx stream map 同 key 多目标，nginx -t 失败" \
                "去域名编辑器，让冲突槽位指向不同域名"
        fi
    done
}

# Check 2: Reality SNI 污染
# REALITY_DOMAIN + XHTTP_REALITY_DOMAIN(+各自的公共 SNI / serverNames)
# 全部会被 nginx stream map 路由到 9443，不能与四个业务域名重合
_preflight_check_reality_pollution() {
    local -a own_domains=(
        "${XHTTP_DOMAIN:-}"
        "${GRPC_DOMAIN:-}"
        "${ANYTLS_DOMAIN:-}"
        "${NAIVE_DOMAIN:-}"
    )
    local -a reality_snis=()
    [[ -n "${REALITY_DOMAIN:-}" ]] && reality_snis+=("${REALITY_DOMAIN}")
    # xhttp-reality 节点：自建域（=XHTTP_REALITY_DOMAIN，经注册表派生）或借公共 SNI（XHTTP_REALITY_SNI）
    [[ -n "${XHTTP_REALITY_DOMAIN:-}" ]] && reality_snis+=("${XHTTP_REALITY_DOMAIN}")
    [[ -n "${XHTTP_REALITY_SNI:-}" ]] && reality_snis+=("${XHTTP_REALITY_SNI}")

    if declare -p REALITY_SERVER_NAMES &>/dev/null; then
        local sn
        for sn in "${REALITY_SERVER_NAMES[@]:-}"; do
            [[ -n "$sn" ]] && reality_snis+=("$sn")
        done
    fi
    (( ${#reality_snis[@]} == 0 )) && return 0

    local r d r_lc d_lc
    for r in "${reality_snis[@]}"; do
        r_lc="${r,,}"
        for d in "${own_domains[@]}"; do
            [[ -z "$d" ]] && continue
            d_lc="${d,,}"
            if [[ "$r_lc" == "$d_lc" ]]; then
                _preflight_fail \
                    "Check 2: Reality SNI 污染" \
                    "${d} 既是 Reality SNI（serverNames/REALITY_DOMAIN），又是用户业务域名" \
                    "nginx stream map 同 SNI 双值（既路由到 9443 又路由到 CDN/直连后端）" \
                    "重配 Reality 选不同的公共 SNI；或在域名编辑器移走该业务域名"
                break    # 同一个 reality SNI 只报一次，避免 XHTTP==GRPC 时重复
            fi
        done
    done
}

# Check 3: XHTTP_PATH 与 gRPC location 冲突
_preflight_check_xhttp_path() {
    [[ -z "${XHTTP_PATH:-}" ]] && return 0

    if [[ "${XHTTP_PATH}" != /* ]]; then
        _preflight_fail \
            "Check 3: XHTTP_PATH 格式错误" \
            "XHTTP_PATH=${XHTTP_PATH} 必须以 / 开头" \
            "nginx location 解析失败，xhttp 入口不可用" \
            "删除 state 中 XHTTP_PATH 后重跑配置 Xray，会自动重新生成"
    fi
    if [[ "${XHTTP_PATH}" == "/" ]]; then
        _preflight_fail \
            "Check 3: XHTTP_PATH 太宽" \
            "XHTTP_PATH=/ 会拦截所有路径" \
            "fallback 站点和 _fake 路径都被吞掉，业务异常" \
            "删除 state 中 XHTTP_PATH 后重跑配置 Xray"
    fi
    local _grpc_svc="${GRPC_SERVICE_NAME:-grpc.Service}"
    if [[ "${XHTTP_PATH}" == /${_grpc_svc}* ]]; then
        _preflight_fail \
            "Check 3: XHTTP_PATH 与 gRPC 路径冲突" \
            "XHTTP_PATH=${XHTTP_PATH} 以 /${_grpc_svc} 开头" \
            "同域名场景下 nginx 最长前缀匹配会让 location /${_grpc_svc} 抢走 xhttp 流量" \
            "删除 state 中 XHTTP_PATH 后重跑配置 Xray"
    fi
    if (( ${#XHTTP_PATH} < 8 )); then
        _preflight_warn \
            "Check 3: XHTTP_PATH 长度可疑" \
            "XHTTP_PATH=${XHTTP_PATH}（长度 ${#XHTTP_PATH}）" \
            "正常自动生成的 UUID 路径长度 ≥ 33；过短可能是手动改动" \
            "如需重置，删除 state 中 XHTTP_PATH 后重跑配置 Xray"
    fi
}

# Check 4a: 内部端口常量两两不同（防御性）
# 关联数组 key 重复会被 bash 静默覆盖，count 偏离 11 即异常
_preflight_check_internal_ports() {
    declare -A _internal_ports=(
        [8300]="xray vless-xhttp-cdn"
        [8310]="xray vless-grpc-cdn"
        [8330]="sing-box anytls"
        [8340]="caddy-naive"
        [8320]="xray reality-direct"
        [8325]="xray vless-xhttp-reality"
        [8360]="nginx middle->anytls"
        [8380]="nginx xhttp ssl"
        [8390]="nginx grpc ssl"
        [8400]="nginx SNI trap"
        [8410]="nginx DoH 入口"
        [15353]="mosdns-x DoH 后端"
    )
    if (( ${#_internal_ports[@]} != 12 )); then
        _preflight_fail \
            "Check 4a: 内部端口表数量异常" \
            "期望 12 个端口，实际 ${#_internal_ports[@]} 个 —— 可能某两个常量被改成同值" \
            "nginx upstream / proxy_pass 会指向错误后端，整个栈不可用" \
            "检查 modules/{nginx,xray,singbox,naive,mosdns}.sh 中的端口常量"
    fi
}

# Check 4c: 用户可配置端口（HYSTERIA2_PORT + 端口跳跃区间）冲突
# 注：Hysteria2 使用 UDP，与本工具内部的 TCP 端口（8001/8002/8443/8444 等）
# 协议不同，不构成端口冲突，因此不检测端口跳跃区间是否覆盖内部端口。
_preflight_check_user_ports() {
    [[ -z "${HYSTERIA2_PORT:-}" ]] && return 0

    # 端口越界硬失败；特权端口 (<1024) 仅软警告（Hysteria 以 root 运行可绑定）
    if ! [[ "${HYSTERIA2_PORT}" =~ ^[0-9]+$ ]] || (( HYSTERIA2_PORT < 1 || HYSTERIA2_PORT > 65535 )); then
        _preflight_fail \
            "Check 4c: HYSTERIA2_PORT 越界" \
            "HYSTERIA2_PORT=${HYSTERIA2_PORT}，期望范围 1-65535" \
            "Hysteria2 无法绑定该端口" \
            "重配 Hysteria2 选 1-65535 范围内的端口"
    elif (( HYSTERIA2_PORT < 1024 )); then
        _preflight_warn \
            "Check 4c: HYSTERIA2_PORT 为特权端口" \
            "HYSTERIA2_PORT=${HYSTERIA2_PORT} (<1024)" \
            "需要 root 权限；如以非特权用户运行会绑定失败。默认 443 属此类，systemd 服务以 root 启动正常" \
            "若以非 root 运行，改用 ≥1024 的端口"
    fi

    # Hysteria2 是 UDP，与本工具内部 TCP 端口不构成协议层冲突，不检测内部端口区间

    if [[ -n "${HYSTERIA2_PH_START:-}" && -n "${HYSTERIA2_PH_END:-}" ]]; then
        local s="${HYSTERIA2_PH_START}" e="${HYSTERIA2_PH_END}"
        if ! [[ "$s" =~ ^[0-9]+$ ]] || ! [[ "$e" =~ ^[0-9]+$ ]]; then
            _preflight_fail \
                "Check 4c: HYSTERIA2 端口跳跃区间格式错误" \
                "HYSTERIA2_PH_START=${s} HYSTERIA2_PH_END=${e}（非数字）" \
                "Hysteria2 配置生成失败" \
                "重配 Hysteria2 端口跳跃，输入数字端口"
        else
            if (( s >= e )); then
                _preflight_fail \
                    "Check 4c: HYSTERIA2 端口跳跃区间无效" \
                    "HYSTERIA2_PH_START=${s} 应小于 HYSTERIA2_PH_END=${e}" \
                    "Hysteria2 服务无法启动" \
                    "重配 Hysteria2 端口跳跃，确保 START < END"
            fi
            if (( s < 1 || e > 65535 )); then
                _preflight_fail \
                    "Check 4c: HYSTERIA2 端口跳跃区间越界" \
                    "端口跳跃区间 ${s}-${e} 超出 1-65535" \
                    "Hysteria2 无法绑定越界端口" \
                    "调整端口跳跃区间到 1-65535"
            fi
            # 主端口落在跳跃区间内会导致 listen 重复绑定
            if (( HYSTERIA2_PORT >= s && HYSTERIA2_PORT <= e )); then
                _preflight_fail \
                    "Check 4c: HYSTERIA2_PORT 落在跳跃区间内" \
                    "HYSTERIA2_PORT=${HYSTERIA2_PORT} 在端口跳跃区间 ${s}-${e} 内" \
                    "Hysteria2 listen 配置会重复绑定同一端口，启动失败" \
                    "主端口应在跳跃区间之外"
            fi
        fi
    fi
}

# Check 5b/c/d: state 内部一致性
_preflight_check_state_consistency() {
    local registry
    registry=$(get_state "DOMAIN_REGISTRY" "")

    # 5b: 注册表里每个域名都有非空 DOMAIN_PROTO_<suffix>
    local d suffix proto
    for d in $registry; do
        suffix=$(_domain_state_suffix "$d")
        proto=$(get_state "DOMAIN_PROTO_${suffix}" "")
        if [[ -z "$proto" ]]; then
            _preflight_fail \
                "Check 5b: 域名注册表悬空" \
                "DOMAIN_REGISTRY 含 ${d}，但 DOMAIN_PROTO_${suffix} 为空" \
                "rebuild_protocol_domains 会跳过该域名，下游协议变量异常" \
                "在域名编辑器删除并重新添加 ${d}"
        fi
    done

    # 5c: 每个非空 *_DOMAIN 都在 DOMAIN_REGISTRY 里
    local -a expected=(XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN ANYTLS_DOMAIN NAIVE_DOMAIN HYSTERIA2_DOMAIN)
    local var dom
    for var in "${expected[@]}"; do
        dom="${!var:-}"
        [[ -z "$dom" ]] && continue
        if ! echo " $registry " | grep -qF " $dom "; then
            _preflight_fail \
                "Check 5c: 协议域名未注册" \
                "${var}=${dom}，但 ${dom} 不在 DOMAIN_REGISTRY 中" \
                "下次 rebuild_protocol_domains 会清空该协议域名" \
                "在域名编辑器添加 ${dom} 并指定协议"
        fi
    done

    # 5d: DOMAIN_PRIMARY_* 指向已注册域名
    local -a primary_keys=(
        "DOMAIN_PRIMARY_XRAY_XHTTP"
        "DOMAIN_PRIMARY_XRAY_GRPC"
        "DOMAIN_PRIMARY_XRAY_REALITY"
        "DOMAIN_PRIMARY_XHTTP_REALITY"
        "DOMAIN_PRIMARY_SINGBOX"
        "DOMAIN_PRIMARY_HYSTERIA2"
        "DOMAIN_PRIMARY_NAIVEPROXY"
    )
    local key val
    for key in "${primary_keys[@]}"; do
        val=$(get_state "$key" "")
        [[ -z "$val" ]] && continue
        if ! echo " $registry " | grep -qF " $val "; then
            _preflight_fail \
                "Check 5d: 协议主域名指向已注销域名" \
                "${key}=${val}，但不在 DOMAIN_REGISTRY 中" \
                "_resolve_protocol_primary 会回退到最新候选或清空，造成意外切换" \
                "在域名编辑器重新指定该槽位的主域名"
        fi
    done
}

# Check 5a: domain_map.conf 漂移（软警告）
_preflight_check_domain_map_drift() {
    local map_file="/etc/cloudflare/domain_map.conf"
    [[ -f "$map_file" ]] || return 0

    local -a vars=(XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN ANYTLS_DOMAIN NAIVE_DOMAIN HYSTERIA2_DOMAIN)
    local var state_val map_val drifted=""
    for var in "${vars[@]}"; do
        state_val="${!var:-}"
        map_val=$(grep "^${var}=" "$map_file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"")
        if [[ "$state_val" != "$map_val" ]]; then
            drifted+=" ${var}(state='${state_val}' map='${map_val}')"
        fi
    done
    if [[ -n "$drifted" ]]; then
        _preflight_warn \
            "Check 5a: domain_map.conf 漂移" \
            "STATE 与 ${map_file} 不一致：${drifted}" \
            "运行时使用 STATE，domain_map.conf 仅作恢复镜像；漂移不影响当前运行" \
            "如需同步，重跑 SSL 证书申请，或重新走域名编辑器保存"
    fi
}

preflight_config_check() {
    local context="${1:-}"
    _PREFLIGHT_FAIL_COUNT=0
    _PREFLIGHT_WARN_COUNT=0

    _preflight_check_sni_uniqueness
    _preflight_check_reality_pollution
    _preflight_check_xhttp_path
    _preflight_check_internal_ports
    _preflight_check_user_ports
    _preflight_check_state_consistency
    _preflight_check_domain_map_drift

    echo "" >&2
    if (( _PREFLIGHT_FAIL_COUNT > 0 )); then
        echo -e "${RED}[PREFLIGHT]${NC} ${_PREFLIGHT_FAIL_COUNT} 项硬失败${context:+（${context} 阶段）}，已阻止配置生成" >&2
        echo -e "${RED}[PREFLIGHT]${NC} 修复入口：菜单 → 申请 SSL 证书 → 配置域名表" >&2
        return 1
    fi
    if (( _PREFLIGHT_WARN_COUNT > 0 )); then
        echo -e "${YELLOW}[PREFLIGHT]${NC} ${_PREFLIGHT_WARN_COUNT} 项软警告${context:+（${context} 阶段）}，配置已继续生成" >&2
    else
        echo -e "${GREEN:-}[PREFLIGHT]${NC:-} 全部检查通过${context:+（${context} 阶段）}" >&2
    fi
    return 0
}

# ── 数据迁移 v1 → v2：旧 "xray" 协议标签拆分为 sub-protocol ─
# 旧格式: DOMAIN_PROTO_<suffix>="xray" + DOMAIN_MODE=cdn/direct
# 新格式: DOMAIN_PROTO_<suffix>="xray-xhttp" / "xray-grpc" / "xray-reality"
#         mode 字段保留（用户语义、UI 显示），但协议消费方按 sub-protocol 区分
# 幂等：第二次起空跑（无 "xray" 裸标签 → 无操作）
_migrate_xray_proto_v1_to_v2() {
    local registry
    registry=$(get_state "DOMAIN_REGISTRY" "")
    [[ -z "$registry" ]] && return 0

    local migrated_count=0
    local d suffix protos mode
    for d in $registry; do
        suffix=$(_domain_state_suffix "$d")
        protos=$(get_state "DOMAIN_PROTO_${suffix}" "")
        # 老格式：协议列表中包含裸 "xray"
        case ",${protos}," in
            *,xray,*) ;;
            *) continue ;;
        esac
        mode=$(get_state "DOMAIN_MODE_${suffix}" "direct")

        local -a old_arr=()
        IFS=',' read -ra old_arr <<< "$protos"
        local new_list="" item
        for item in "${old_arr[@]}"; do
            if [[ "$item" == "xray" ]]; then
                if [[ "$mode" == "cdn" ]]; then
                    # CDN 模式：保守迁移为同时支持 xhttp + grpc（保留原有歧义）
                    # 用户后续在域名编辑器里可裁剪为单一 sub-protocol
                    new_list="${new_list:+$new_list,}xray-xhttp,xray-grpc"
                else
                    new_list="${new_list:+$new_list,}xray-reality"
                fi
            else
                new_list="${new_list:+$new_list,}$item"
            fi
        done
        # 去重仅对 CDN 域名执行：xhttp/grpc 迁移时可能产生重复标签；
        # direct 域名（reality 等）不受影响，直接写回
        # （mode 已在本循环顶部从 DOMAIN_MODE_${suffix} 读取）
        if [[ "$mode" == "cdn" ]]; then
            local _dp _seen_p="," _deduped=""
            IFS=',' read -ra _dp_arr <<< "$new_list"
            for _dp in "${_dp_arr[@]}"; do
                [[ -z "$_dp" ]] && continue
                case "$_seen_p" in *",${_dp},"*) continue ;; esac
                _deduped="${_deduped:+$_deduped,}${_dp}"
                _seen_p="${_seen_p}${_dp},"
            done
            new_list="$_deduped"
        fi
        save_state "DOMAIN_PROTO_${suffix}" "$new_list"
        migrated_count=$((migrated_count + 1))
    done

    # 槽位主域名键迁移
    local old_cdn old_direct
    old_cdn=$(get_state "DOMAIN_PRIMARY_XRAY_CDN" "")
    old_direct=$(get_state "DOMAIN_PRIMARY_XRAY_DIRECT" "")
    if [[ -n "$old_cdn" ]]; then
        # 不覆盖用户已显式设置的新键
        [[ -z "$(get_state "DOMAIN_PRIMARY_XRAY_XHTTP" "")" ]] && save_state "DOMAIN_PRIMARY_XRAY_XHTTP" "$old_cdn"
        [[ -z "$(get_state "DOMAIN_PRIMARY_XRAY_GRPC" "")" ]] && save_state "DOMAIN_PRIMARY_XRAY_GRPC"  "$old_cdn"
        save_state "DOMAIN_PRIMARY_XRAY_CDN" ""
        migrated_count=$((migrated_count + 1))
    fi
    if [[ -n "$old_direct" ]]; then
        [[ -z "$(get_state "DOMAIN_PRIMARY_XRAY_REALITY" "")" ]] && save_state "DOMAIN_PRIMARY_XRAY_REALITY" "$old_direct"
        save_state "DOMAIN_PRIMARY_XRAY_DIRECT" ""
        migrated_count=$((migrated_count + 1))
    fi

    if (( migrated_count > 0 )); then
        log_info "[迁移] xray 协议标签 v1→v2 拆分: ${migrated_count} 项更新（xray → xray-xhttp/xray-grpc/xray-reality）"
    fi
}

# ── 纯读派生：把注册表按协议标签算成各槽候选 + 三份域名清单 ──────────
# 结果放进以下全局（**不写任何 state**）：
#   _D_ALL _D_CDN _D_DIRECT
#   _D_C_XHTTP _D_C_GRPC _D_C_REALITY _D_C_XHTTP_REALITY
#   _D_C_SINGBOX _D_C_HYSTERIA2 _D_C_NAIVE        （空格分隔；无候选 = 空串）
# 规则 1（2026-10-02）：只有「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」能**修改**域名分配；
#   nginx/xray/client/启动自愈一律只读。故这里只算，持久化交给 rebuild_protocol_domains。
# ⚠️ 循环变量一律 local：bash 动态作用域会污染调用方同名变量（本文件已有先例）。
_derive_domain_vars() {
    local registry
    local all_d="" cdn_d="" direct_d=""
    local xhttp_c="" grpc_c="" reality_c="" xhttp_reality_c="" singbox_c="" hyst_c="" naive_c=""

    registry=$(get_state "DOMAIN_REGISTRY" "")
    for domain in $registry; do
        local suffix mode protocols
        suffix=$(_domain_state_suffix "$domain")
        mode=$(get_state "DOMAIN_MODE_${suffix}" "direct")
        protocols=$(get_state "DOMAIN_PROTO_${suffix}" "")
        [[ -z "$protocols" ]] && continue

        all_d="${all_d:+$all_d }$domain"
        if [[ "$mode" == "cdn" ]]; then cdn_d="${cdn_d:+$cdn_d }$domain"
        else direct_d="${direct_d:+$direct_d }$domain"; fi

        case ",${protocols}," in *,xray-xhttp,*)     xhttp_c="${xhttp_c:+$xhttp_c }$domain" ;; esac
        case ",${protocols}," in *,xray-grpc,*)      grpc_c="${grpc_c:+$grpc_c }$domain" ;; esac
        case ",${protocols}," in *,xray-reality,*)   reality_c="${reality_c:+$reality_c }$domain" ;; esac
        case ",${protocols}," in *,xhttp-reality,*)  xhttp_reality_c="${xhttp_reality_c:+$xhttp_reality_c }$domain" ;; esac
        case ",${protocols}," in *,singbox,*)        singbox_c="${singbox_c:+$singbox_c }$domain" ;; esac
        case ",${protocols}," in *,hysteria2,*)      hyst_c="${hyst_c:+$hyst_c }$domain" ;; esac
        case ",${protocols}," in *,naiveproxy,*)     naive_c="${naive_c:+$naive_c }$domain" ;; esac
    done

    _D_ALL="$all_d"; _D_CDN="$cdn_d"; _D_DIRECT="$direct_d"
    _D_C_XHTTP="$xhttp_c"; _D_C_GRPC="$grpc_c"
    _D_C_REALITY="$reality_c"; _D_C_XHTTP_REALITY="$xhttp_reality_c"
    _D_C_SINGBOX="$singbox_c"; _D_C_HYSTERIA2="$hyst_c"; _D_C_NAIVE="$naive_c"
}

# ── 纯函数：按「现有 PRIMARY → 最新注册」规则挑主域（**不写 state**）──
# stdout 输出选中的域名；无候选 → 空行。有副作用的版本是 _resolve_protocol_primary。
_pick_protocol_primary() {
    local _slot="$1"; shift
    local -a _cands=("$@")
    (( ${#_cands[@]} == 0 )) && return 0
    (( ${#_cands[@]} == 1 )) && { printf '%s\n' "${_cands[0]}"; return 0; }
    local _cur
    _cur=$(get_state "DOMAIN_PRIMARY_${_slot}" "")
    if [[ -n "$_cur" ]]; then
        local _c
        for _c in "${_cands[@]}"; do
            [[ "$_c" == "$_cur" ]] && { printf '%s\n' "$_cur"; return 0; }
        done
    fi
    printf '%s\n' "${_cands[-1]}"
}

# ── 只读派生（非配置表路径用）：算到内存 + 一次性告警，**绝不写 state** ──
# 规则 1：状态丢失后不再自动「自愈」回 state —— 那是域名分配，只能由「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」做。
_DOMAIN_READONLY_WARNED=""
_domain_state_readonly_warn() {
    [[ -n "$_DOMAIN_READONLY_WARNED" ]] && return 0
    _DOMAIN_READONLY_WARNED=1
    log_warn "域名分配以配置表为准：本次仅按注册表把派生值算到内存，**未写 state**"
    log_warn "  如需持久化/修复派生（例如 state 缺域名），请到「域名与证书 → 申请证书/配置表 → 配置域名表」（或「刷新/修复域名协议分配」）重跑一次"
}
_domain_state_readonly_refresh() {
    _derive_domain_vars
    XHTTP_DOMAIN=$(_pick_protocol_primary         "XRAY_XHTTP"   ${_D_C_XHTTP})
    GRPC_DOMAIN=$(_pick_protocol_primary          "XRAY_GRPC"    ${_D_C_GRPC})
    REALITY_DOMAIN=$(_pick_protocol_primary       "XRAY_REALITY" ${_D_C_REALITY})
    XHTTP_REALITY_DOMAIN=$(_pick_protocol_primary "XHTTP_REALITY" ${_D_C_XHTTP_REALITY})
    ANYTLS_DOMAIN=$(_pick_protocol_primary        "SINGBOX"      ${_D_C_SINGBOX})
    HYSTERIA2_DOMAIN=$(_pick_protocol_primary     "HYSTERIA2"    ${_D_C_HYSTERIA2})
    NAIVE_DOMAIN=$(_pick_protocol_primary         "NAIVEPROXY"   ${_D_C_NAIVE})

    ALL_DOMAINS=();    [[ -n "${_D_ALL:-}"    ]] && read -ra ALL_DOMAINS    <<< "${_D_ALL}"
    CDN_DOMAINS=();    [[ -n "${_D_CDN:-}"    ]] && read -ra CDN_DOMAINS    <<< "${_D_CDN}"
    DIRECT_DOMAINS=(); [[ -n "${_D_DIRECT:-}" ]] && read -ra DIRECT_DOMAINS <<< "${_D_DIRECT}"

    _domain_state_readonly_warn
}

rebuild_protocol_domains() {
    # 幂等迁移：确保下游按新 sub-protocol 标签运行（已是新格式 → 空操作，见函数注释）
    _migrate_xray_proto_v1_to_v2

    _derive_domain_vars

    local xhttp_domain grpc_domain reality_domain xhttp_reality_domain anytls_domain hyst_domain naive_domain
    xhttp_domain=$(_resolve_protocol_primary         "XRAY_XHTTP"   ${_D_C_XHTTP})
    grpc_domain=$(_resolve_protocol_primary          "XRAY_GRPC"    ${_D_C_GRPC})
    reality_domain=$(_resolve_protocol_primary       "XRAY_REALITY" ${_D_C_REALITY})
    xhttp_reality_domain=$(_resolve_protocol_primary "XHTTP_REALITY" ${_D_C_XHTTP_REALITY})
    anytls_domain=$(_resolve_protocol_primary        "SINGBOX"      ${_D_C_SINGBOX})
    hyst_domain=$(_resolve_protocol_primary          "HYSTERIA2"    ${_D_C_HYSTERIA2})
    naive_domain=$(_resolve_protocol_primary         "NAIVEPROXY"   ${_D_C_NAIVE})

    save_state "ALL_DOMAINS"    "${_D_ALL}"
    save_state "CDN_DOMAINS"    "${_D_CDN}"
    save_state "DIRECT_DOMAINS" "${_D_DIRECT}"
    save_state "XHTTP_DOMAIN"         "$xhttp_domain"
    save_state "GRPC_DOMAIN"          "$grpc_domain"
    save_state "REALITY_DOMAIN"       "$reality_domain"
    save_state "XHTTP_REALITY_DOMAIN" "$xhttp_reality_domain"
    save_state "ANYTLS_DOMAIN"        "$anytls_domain"
    save_state "HYSTERIA2_DOMAIN"     "$hyst_domain"
    save_state "NAIVE_DOMAIN"         "$naive_domain"

    # 派生完成后将本地变量同步到当前 shell，preflight 才能看到最新值
    XHTTP_DOMAIN="$xhttp_domain"
    GRPC_DOMAIN="$grpc_domain"
    REALITY_DOMAIN="$reality_domain"
    XHTTP_REALITY_DOMAIN="$xhttp_reality_domain"
    ANYTLS_DOMAIN="$anytls_domain"
    HYSTERIA2_DOMAIN="$hyst_domain"
    NAIVE_DOMAIN="$naive_domain"

    ALL_DOMAINS=();    [[ -n "${_D_ALL:-}"    ]] && read -ra ALL_DOMAINS    <<< "${_D_ALL}"
    CDN_DOMAINS=();    [[ -n "${_D_CDN:-}"    ]] && read -ra CDN_DOMAINS    <<< "${_D_CDN}"
    DIRECT_DOMAINS=(); [[ -n "${_D_DIRECT:-}" ]] && read -ra DIRECT_DOMAINS <<< "${_D_DIRECT}"
    # 软诊断：rebuild 不阻塞调用方（修复流程可能正处中间状态），仅打印
    preflight_config_check "rebuild_protocol_domains" || true
}

# ── 域名分配变更 → 级联重建相关产物（通用，不含任何具体域名）────
# 由 modules/cert.sh refresh_domain_assignments（「域名与证书 → 申请证书/配置表 → 刷新/修复域名协议分配」改表）与
# apply_reality_sni_changes（SNI 来源切换）调用。
# 用法: regen_after_domain_change [--sni-only] <changed-slot>...
#   --sni-only    SNI 来源切换专用：只重建 nginx / xray / 订阅，**跳过 Unbound**
#                 （SNI 模式不影响 DIRECT_DOMAINS/CDN_DOMAINS，已活机验证输出不变）
#   <changed-slot> ∈ xhttp | grpc | reality | xhttp-reality | anytls | hysteria2 | naive
# 派发规则：
#   xhttp/reality/xhttp-reality → Xray config（无交互从 state 重建）
#   anytls        → do_conf_singbox
#   naive         → do_conf_naive
#   hysteria2     → 重拷 letsencrypt 证书 + 伪装目录跟随新域 + 重启
#   grpc          → 无服务端产物，仅交给下方 nginx+订阅
#   任一变化      → do_conf_nginx 全量重建（SNI map/servers/伪装 webroot），再 do_client
# 全程守卫"服务已配置 + state 参数齐 → 无交互重建；缺则打印需手动跑的菜单入口"。
# 函数自身不做 diff；是否触发由调用方决定。
regen_after_domain_change() {
    # --sni-only：SNI 来源切换（Reality 自建↔借公共）专用。该切换**不改**
    # DIRECT_DOMAINS / CDN_DOMAINS（已活机验证：_build_own_domain_zones 输出逐字节不变），
    # 故不该牵动 Unbound；本模式只重建 nginx / xray / 客户端订阅。
    # 不带该参数（= 「域名与证书 → 申请证书/配置表 → 刷新/修复域名协议分配」改表后的级联）保持原行为，Unbound 照常刷新。
    local _sni_only=0
    if [[ "${1:-}" == "--sni-only" ]]; then _sni_only=1; shift; fi
    local slot
    local do_xray=0 do_singbox=0 do_naive=0 do_hyst=0
    local -a manual=()
    for slot in "$@"; do
        case "$slot" in
            xhttp|reality|xhttp-reality) do_xray=1 ;;
            anytls)        do_singbox=1 ;;
            naive)         do_naive=1 ;;
            hysteria2)     do_hyst=1 ;;
            grpc)          : ;;   # gRPC 槽位域不进 xray config.json，无服务端产物
            *)             log_warn "未知的域名分配槽位变化: ${slot}，已忽略" ;;
        esac
    done

    # 从 state 新鲜装载域/凭据数组，保证下游生成器读到新值
    restore_domain_arrays

    # 1) 服务端产物：按变化槽位精确派发
    if (( do_xray )); then
        if { [[ "$(get_step CONF_XRAY)" == "1" ]] || [[ -s /usr/local/etc/xray/config.json ]]; } \
            && _regen_xray_from_state; then
            log_info "已重建: Xray config"
        else
            manual+=("Xray（「协议服务 → Xray → 重新配置」，或配置）")
        fi
    fi
    if (( do_singbox )); then
        if [[ "$(get_step CONF_SINGBOX)" == "1" ]]; then
            # 配置过的机器非交互，仅末尾一次按回车；失败不中断整个级联
            do_conf_singbox && log_info "已重建: Sing-Box config" \
                || log_warn "Sing-Box 重建失败，请手动运行「协议服务 → Sing-Box → 配置」"
        else
            manual+=("Sing-Box（「协议服务 → Sing-Box → 配置」，或重新配置）")
        fi
    fi
    if (( do_naive )); then
        if [[ "$(get_step CONF_NAIVE)" == "1" ]]; then
            # 配置过的机器非交互，仅末尾一次按回车；失败不中断整个级联
            do_conf_naive && log_info "已重建: NaiveProxy config" \
                || log_warn "NaiveProxy 重建失败，请手动运行「协议服务 → NaiveProxy → 配置」"
        else
            manual+=("NaiveProxy（「协议服务 → NaiveProxy → 配置」，或重新配置）")
        fi
    fi
    if (( do_hyst )); then
        if { [[ "$(get_step CONF_HYSTERIA2)" == "1" ]] || [[ -f /etc/hysteria/config.yaml ]]; } \
            && _regen_hysteria2_cert; then
            log_info "已重建: Hysteria2 证书并重启服务"
        else
            manual+=("Hysteria2（「协议服务 → Hysteria2 → 配置」，或重新配置）")
        fi
    fi

    # 2) Nginx 全量重建（含 SNI map / servers / 伪装 webroot）；失败不中断整个级联
    if [[ "$(get_step CONF_NGINX)" == "1" ]] || command -v nginx &>/dev/null; then
        do_conf_nginx && log_info "已重建: Nginx 配置并 reload" \
            || log_warn "Nginx 重建失败，请手动运行「协议服务 → Nginx → 配置」"
    else
        log_warn "Nginx 未配置，跳过 nginx 全量重建"
    fi

    # 3) Unbound 自有域名内部解析：conf.d 里的 local-zone/local-data 随域名表重建。
    #    纯转发模式下 server 段与上游都不含域名，只有这份清单会过期——不刷新的话
    #    旧域仍被解析到本机、新域解析不到本机。refresh_unbound_generated_config
    #    自带 restart + 存活校验，失败不中断整个级联。
    if (( ! _sni_only )) && [[ "$(get_step INST_UNBOUND)" == "1" ]]; then
        load_module unbound
        if declare -F refresh_unbound_generated_config >/dev/null; then
            refresh_unbound_generated_config && log_info "已重建: Unbound 自有域名解析" \
                || log_warn "Unbound 刷新失败，请手动运行「系统准备 → Unbound → 仅刷新域名配置」"
        else
            manual+=("Unbound（「系统准备 → Unbound → 仅刷新域名配置」）")
        fi
    fi

    # 4) 客户端订阅统一重建：SUBSCRIPTION_PATH 是独立 token，纯换域不变
    #    → 同一订阅 URL 内容刷新，老客户端重拉即生效
    if [[ "$(get_step CONF_XRAY)" == "1" || "$(get_step CONF_SINGBOX)" == "1" || \
          "$(get_step CONF_HYSTERIA2)" == "1" || "$(get_step CONF_NAIVE)" == "1" ]]; then
        do_client && log_info "已重建: 客户端订阅" \
            || log_warn "客户端订阅重建失败，请手动运行「客户端订阅 → 生成客户端链接」"
    else
        log_warn "无任何协议已配置，跳过客户端订阅重建"
    fi

    echo ""
    if (( ${#manual[@]} > 0 )); then
        log_warn "以下项未自动重建，请在主菜单手动处理：${manual[*]}"
    fi
}

# Xray config.json 无交互重建（state 驱动）。仅当 Xray 已配置且凭据齐全时调用。
# 守卫严格：缺任一关键凭据即拒绝并提示手动——因为 generate_xray_params 对缺失
# 字段会"现场生成"，域名级联中静默轮换 UUID/密钥/路径会作废所有客户端，绝不允许。
_regen_xray_from_state() {
    local _k _missing=()
    for _k in XRAY_UUID XRAY_PRIVATE_KEY XHTTP_PATH GRPC_SERVICE_NAME \
              WGCF_PRIVATE_KEY WGCF_PEER_PUBKEY WGCF_ADDRESS WGCF_ENDPOINT; do
        [[ -z "$(get_state "$_k" "")" ]] && _missing+=("$_k")
    done
    # config.json 的 reality 入站始终生成（空 serverNames 即不启用）；
    # 只要 Reality 在册就需要其伪装参数，否则生成器读到空值。
    if [[ -n "$(get_state "REALITY_SERVER_NAMES" "")" || -n "$(get_state "REALITY_DOMAIN" "")" ]]; then
        for _k in REALITY_DEST REALITY_SPIDER_X REALITY_SHORT_IDS; do
            [[ -z "$(get_state "$_k" "")" ]] && _missing+=("$_k")
        done
    fi
    # CDN 入站当前已启用 VLESS Encryption 时还需种子，否则重建会退化为 none。
    if grep -q '"decryption": *"mlkem' /usr/local/etc/xray/config.json 2>/dev/null; then
        [[ -z "$(get_state "VLESS_ENC_SEED" "")" ]] && _missing+=("VLESS_ENC_SEED")
    fi
    if (( ${#_missing[@]} > 0 )); then
        log_warn "Xray state 缺关键字段: ${_missing[*]}，已跳过自动重建（避免误轮换凭据）"
        log_warn "请手动运行「协议服务 → Xray → 重新配置」补全后重建"
        return 1
    fi

    restore_domain_arrays
    XHTTP_PATH=$(get_state "XHTTP_PATH")
    GRPC_SERVICE_NAME=$(get_state "GRPC_SERVICE_NAME")
    XRAY_PADDING=$(get_state "XRAY_PADDING" "128-2048")
    REALITY_DEST=$(get_state "REALITY_DEST")
    REALITY_SPIDER_X=$(get_state "REALITY_SPIDER_X")
    WGCF_PRIVATE_KEY=$(get_state "WGCF_PRIVATE_KEY")
    WGCF_PEER_PUBKEY=$(get_state "WGCF_PEER_PUBKEY")
    WGCF_ADDRESS=$(get_state "WGCF_ADDRESS")
    WGCF_ENDPOINT=$(get_state "WGCF_ENDPOINT")
    WGCF_ENDPOINT_HOST=$(get_state "WGCF_ENDPOINT_HOST" "")
    WGCF_ENDPOINT_PORT=$(get_state "WGCF_ENDPOINT_PORT" "")

    load_module xray
    generate_xray_params
    generate_xray_config
    start_xray
    return 0
}

# Hysteria2 证书重拷 + 伪装目录跟随新域 + 重启（无需交互收集）。
# 证书源三段式与 configure_hysteria2 一致：域名 live 目录 → 根域 live 目录。
# 伪装目录是域名相关的（/var/www/<域>），换域必须同步改 config.yaml
# 的 masquerade.file.dir，否则 Hy2 还 serving 旧域的 webroot，TCP/UDP 不一致。
_regen_hysteria2_cert() {
    local hd root src_cert src_key
    hd=$(get_state "HYSTERIA2_DOMAIN" "")
    if [[ -z "$hd" ]]; then
        log_warn "HYSTERIA2_DOMAIN 为空，无法重拷证书"
        return 1
    fi
    if [[ -f "/etc/letsencrypt/live/${hd}/fullchain.pem" ]]; then
        root="$hd"
    else
        root=$(echo "$hd" | awk -F. '{print $(NF-1)"."$NF}')
    fi
    src_cert="/etc/letsencrypt/live/${root}/fullchain.pem"
    src_key="/etc/letsencrypt/live/${root}/privkey.pem"
    if [[ ! -f "$src_cert" || ! -f "$src_key" ]]; then
        log_warn "未找到 Hysteria2 证书源: ${src_cert}，请先在主菜单完成该域名证书申请"
        return 1
    fi

    mkdir -p /etc/hysteria
    cp "$src_cert" /etc/hysteria/fullchain.pem
    cp "$src_key"  /etc/hysteria/privkey.pem
    chown hysteria:hysteria /etc/hysteria/fullchain.pem /etc/hysteria/privkey.pem
    # 伪装目录跟随新域：config.yaml 的 masquerade.file.dir 改到新域 webroot，
    # 并保证 webroot 有内容（nginx 全量重建在后面才跑，webroot 可能还没生成）。
    local _cfg="/etc/hysteria/config.yaml" _webroot="/var/www/${hd}"
    if [[ -s "${_cfg}" ]]; then
        python3 - "${_cfg}" "${_webroot}" << 'PYEOF'
import sys, yaml
path, webroot = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    cfg = yaml.safe_load(f) or {}
msq = cfg.get("masquerade") or {}
if msq.get("type") == "file":
    msq["file"] = {"dir": webroot}
    cfg["masquerade"] = msq
    with open(path, "w", encoding="utf-8") as f:
        yaml.safe_dump(cfg, f, sort_keys=False, allow_unicode=True, default_flow_style=False)
PYEOF
    fi
    mkdir -p "${_webroot}"
    if [[ ! -s "${_webroot}/index.html" ]]; then
        local _tpl
        _tpl="$(assign_template "${hd}" "hysteria2")"
        fetch_template "${_tpl}" "${_webroot}/index.html" \
            && log_info "Hy2 伪装 webroot 已生成: ${_webroot} (模板: ${_tpl})" \
            || log_warn "Hy2 伪装 webroot 模板拉取失败，伪装将返回 404"
    fi
    if ! systemctl restart hysteria-server.service; then
        log_warn "hysteria-server 重启失败，请检查: journalctl -u hysteria-server -n 20"
        return 1
    fi
    log_info "Hysteria2 证书已重拷（源: ${root}）并重启服务"
    return 0
}

# state 半损告警（*_DOMAIN 空而 PRIMARY 有值）。**只告警不写 state**（规则 1）。
# 进程级去重：load_domain_state 会被 nginx/xray/client 多条读路径反复调用。
_DOMAIN_STATE_WARNED=""
_domain_state_inconsistent_warn() {
    [[ -n "$_DOMAIN_STATE_WARNED" ]] && return 0
    _DOMAIN_STATE_WARNED=1
    log_warn "state 与派生不一致：$1 为空，但 $2=$3 有值"
    log_warn "  本次仅在内存里按 PRIMARY 兜底，**未写 state**；请到「域名与证书 → 申请证书/配置表 → 配置域名表」（或「刷新/修复域名协议分配」）重跑以重建派生"
}

load_domain_state() {
    ALL_DOMAINS=(); CDN_DOMAINS=(); DIRECT_DOMAINS=()
    local all_str cdn_str direct_str
    all_str=$(get_state "ALL_DOMAINS")
    cdn_str=$(get_state "CDN_DOMAINS")
    direct_str=$(get_state "DIRECT_DOMAINS")
    [[ -n "$all_str" ]] && read -ra ALL_DOMAINS <<< "$all_str"
    [[ -n "$cdn_str" ]] && read -ra CDN_DOMAINS <<< "$cdn_str"
    [[ -n "$direct_str" ]] && read -ra DIRECT_DOMAINS <<< "$direct_str"

    XHTTP_DOMAIN=$(get_state "XHTTP_DOMAIN")
    GRPC_DOMAIN=$(get_state "GRPC_DOMAIN")
    REALITY_DOMAIN=$(get_state "REALITY_DOMAIN")
    # 规则 1（2026-10-02）：本函数是 nginx/xray/client 的**公共读路径 → 只读**。
    # state 半损（*_DOMAIN 空、DOMAIN_PRIMARY_* 有值）时只把 PRIMARY 值兜到内存，
    # **不写 state**；唯一合规写入点是「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」。若在此写回，会把「域名与证书 → 申请证书/配置表 → 配置域名表」
    # 「清空某行 → 摘标签 → rebuild 清 PRIMARY」的删除结果又填回来。
    if [[ -z "${REALITY_DOMAIN:-}" ]]; then
        local _primary_reality
        _primary_reality=$(get_state "DOMAIN_PRIMARY_XRAY_REALITY" "")
        if [[ -n "${_primary_reality}" ]]; then
            REALITY_DOMAIN="${_primary_reality}"
            _domain_state_inconsistent_warn "REALITY_DOMAIN" "DOMAIN_PRIMARY_XRAY_REALITY" "${_primary_reality}"
        fi
    fi
    ANYTLS_DOMAIN=$(get_state "ANYTLS_DOMAIN")
    NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")
    HYSTERIA2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")
    XHTTP_REALITY_SNI=$(get_state "XHTTP_REALITY_SNI")
    XHTTP_REALITY_DOMAIN=$(get_state "XHTTP_REALITY_DOMAIN")
    # 同上：只把 PRIMARY 兜到内存，不写 state
    if [[ -z "${XHTTP_REALITY_DOMAIN:-}" ]]; then
        local _primary_xhttp_reality
        _primary_xhttp_reality=$(get_state "DOMAIN_PRIMARY_XHTTP_REALITY" "")
        if [[ -n "${_primary_xhttp_reality}" ]]; then
            XHTTP_REALITY_DOMAIN="${_primary_xhttp_reality}"
            _domain_state_inconsistent_warn "XHTTP_REALITY_DOMAIN" "DOMAIN_PRIMARY_XHTTP_REALITY" "${_primary_xhttp_reality}"
        fi
    fi
}

# ── 读取延迟档位参数 → 设置协议生成变量 ────────────────────
# 调用后可用：LATENCY_XMUX_CONCURRENCY / LATENCY_XMUX_REQUEST_TIMES /
#             LATENCY_XMUX_REUSABLE_SECS / LATENCY_GRPC_TIMEOUT / LATENCY_PROXY_TIMEOUT
load_latency_params() {
    local level
    level=$(get_state "LATENCY_LEVEL" "medium")
    case "$level" in
        low)
            # shellcheck disable=SC2034
            LATENCY_XMUX_CONCURRENCY="8-16"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REQUEST_TIMES="300-500"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REUSABLE_SECS="1200-1800"
            # shellcheck disable=SC2034
            LATENCY_GRPC_TIMEOUT=60
            # shellcheck disable=SC2034
            LATENCY_PROXY_TIMEOUT=1800
            ;;
        high)
            # shellcheck disable=SC2034
            LATENCY_XMUX_CONCURRENCY="32-64"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REQUEST_TIMES="1000-1500"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REUSABLE_SECS="3000-5400"
            # shellcheck disable=SC2034
            # 该值只影响空闲或对端已死的连接占用时间，不影响速度；
            # 高延迟档设为 3600 以避免 CDN 链路空闲时被 nginx 提前切断。
            LATENCY_GRPC_TIMEOUT=3600
            # shellcheck disable=SC2034
            LATENCY_PROXY_TIMEOUT=7200
            ;;
        medium|*)
            # shellcheck disable=SC2034
            LATENCY_XMUX_CONCURRENCY="16-32"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REQUEST_TIMES="600-900"
            # shellcheck disable=SC2034
            LATENCY_XMUX_REUSABLE_SECS="1800-3000"
            # shellcheck disable=SC2034
            LATENCY_GRPC_TIMEOUT=120
            # shellcheck disable=SC2034
            LATENCY_PROXY_TIMEOUT=7200
            ;;
    esac
}

# ── 模块加载：本地缓存 → 脚本同级目录 → 远程下载并缓存 ─────
load_module() {
    local module="$1"
    local cached_path="${LOCAL_MODULES_DIR}/${module}.sh"
    local local_path="${MODULES_DIR}/${module}.sh"
    local remote_url="${BASE_URL}/modules/${module}.sh?t=$(date +%s)"
    local first_line

    # curl 模式（bash <(curl ...)）：MODULES_DIR 不是真实目录，强制从远程拉取最新模块
    # 避免旧缓存掩盖修复；本地 git 开发模式不受影响
    if [[ ! -d "${MODULES_DIR}" ]]; then
        log_info "更新模块 ${module}.sh ..."
        mkdir -p "$LOCAL_MODULES_DIR"
        chmod 700 "$LOCAL_MODULES_DIR"
        if curl -fsSL "$remote_url" -o "$cached_path" 2>/dev/null; then
            chmod 600 "$cached_path"
            first_line=$(head -n 1 "$cached_path" 2>/dev/null || true)
            if [[ -z "$first_line" ]] || { [[ "$first_line" != '#!'* ]] && [[ "$first_line" != '#' ]]; }; then
                log_error "远程模块 ${module}.sh 首行安全检查失败"
                rm -f "$cached_path"; exit 1
            fi
            source "$cached_path"
        else
            if [[ -f "$cached_path" ]]; then
                log_warn "下载 ${module}.sh 失败，使用缓存（可能过期；若随后出错请重跑并选择「维护 → 同步模块」）"
                source "$cached_path"
            else
                log_error "下载 ${module}.sh 失败且无缓存可用，无法继续"
                exit 1
            fi
        fi
        return
    fi

    # 本地 git 仓库模块始终优先于缓存（git pull 后立即生效，不做 mtime 猜测）
    if [[ -f "$local_path" ]]; then
        mkdir -p "$LOCAL_MODULES_DIR"
        chmod 700 "$LOCAL_MODULES_DIR"
        cp "$local_path" "$cached_path"
        chmod 600 "$cached_path"
    fi

    if [[ -f "$cached_path" ]]; then
        first_line=$(head -n 1 "$cached_path" 2>/dev/null || true)
        if [[ -z "$first_line" ]] || { [[ "$first_line" != '#!'* ]] && [[ "$first_line" != '#' ]]; }; then
            log_error "模块 ${module}.sh 首行安全检查失败: ${first_line:-<空>}"
            rm -f "$cached_path"
            exit 1
        fi
        # shellcheck source=/dev/null
        source "$cached_path"
    elif [[ -f "$local_path" ]]; then
        first_line=$(head -n 1 "$local_path" 2>/dev/null || true)
        if [[ -z "$first_line" ]] || { [[ "$first_line" != '#!'* ]] && [[ "$first_line" != '#' ]]; }; then
            log_error "模块 ${module}.sh 首行安全检查失败: ${first_line:-<空>}"
            rm -f "$local_path"
            exit 1
        fi
        # shellcheck source=/dev/null
        source "$local_path"
    else
        log_info "下载模块 ${module}.sh ..."
        mkdir -p "$LOCAL_MODULES_DIR"
        chmod 700 "$LOCAL_MODULES_DIR"
        if curl -fsSL "$remote_url" -o "$cached_path" 2>/dev/null; then
            chmod 600 "$cached_path"
            log_info "模块 ${module}.sh 已缓存至 ${cached_path}"
            first_line=$(head -n 1 "$cached_path" 2>/dev/null || true)
            if [[ -z "$first_line" ]] || { [[ "$first_line" != '#!'* ]] && [[ "$first_line" != '#' ]]; }; then
                log_error "远程模块 ${module}.sh 首行安全检查失败: ${first_line:-<空>}"
                rm -f "$cached_path"
                exit 1
            fi
            # shellcheck source=/dev/null
            source "$cached_path"
        else
            log_warn "下载失败，尝试直接执行远程模块..."
            # shellcheck source=/dev/null
            source <(curl -fsSL "$remote_url")
        fi
    fi
}

# ── 同步/更新所有模块到本地缓存 ─────────────────────────────
sync_modules() {
    log_step "同步模块到本地缓存 (${LOCAL_MODULES_DIR})..."
    mkdir -p "$LOCAL_MODULES_DIR"
    chmod 700 "$LOCAL_MODULES_DIR"

    if curl -fsSL "${BASE_URL}/modules/modules.list" -o "${LOCAL_MODULES_DIR}/modules.list" 2>/dev/null; then
        chmod 600 "${LOCAL_MODULES_DIR}/modules.list"
        init_module_list
        log_info "模块清单已更新: ${LOCAL_MODULES_DIR}/modules.list"
    fi

    local ok=0 fail=0
    for module in "${ALL_MODULES[@]}"; do
        local cached_path="${LOCAL_MODULES_DIR}/${module}.sh"
        local local_path="${MODULES_DIR}/${module}.sh"
        local remote_url="${BASE_URL}/modules/${module}.sh?t=$(date +%s)"
        echo -n "  ${module}.sh ... "
        # 先删旧缓存：即便本次拉取失败也不残留过期模块文件
        rm -f "$cached_path"
        # 优先从本地 git clone 目录复制（更快且不依赖网络）
        if [[ -f "$local_path" ]]; then
            cp "$local_path" "$cached_path"
            chmod 600 "$cached_path"
            echo -e "${GREEN}OK (local)${NC}"
            (( ok++ )) || true
        elif curl -fsSL "$remote_url" -o "$cached_path" 2>/dev/null; then
            chmod 600 "$cached_path"
            echo -e "${GREEN}OK (remote)${NC}"
            (( ok++ )) || true
        else
            echo -e "${RED}失败${NC}"
            (( fail++ )) || true
        fi
    done

    echo ""
    log_info "同步完成：成功 ${ok} 个，失败 ${fail} 个"
    if [[ $fail -gt 0 ]]; then
        log_warn "失败的模块将在使用时实时从远程加载"
    fi
    log_info "本地缓存目录: ${LOCAL_MODULES_DIR}"
    log_info "如需强制更新，再次选择 s 即可覆盖所有缓存"
}

# ── 远程(curl bash <(curl ...))模式启动时清空模块缓存 ──────
# MODULES_DIR 非真实目录 → 说明脚本经管道/进程替换运行，模块只能来自远程。
# 启动即清空缓存：让任何回退路径都取不到历史旧模块（该模式下每次加载本就强拉最新）。
_clear_module_cache_if_remote() {
    [[ -d "$MODULES_DIR" ]] && return 0
    local cache_dir="$LOCAL_MODULES_DIR"
    case "$cache_dir" in
        */modules) ;;
        *)
            log_warn "缓存路径异常，跳过清理: ${cache_dir}"
            return 1
            ;;
    esac
    log_info "远程模式运行：清空本地模块缓存 ${cache_dir}"
    rm -rf -- "${cache_dir}"
}

# ── 根据实际服务状态自动补全 state ──────────────────────────
_sync_state_if_needed() {
    local key="$1"
    [[ "$(get_step "$key")" == "1" ]] && return 0
    save_state "$key" "1"
}

_sync_inst_state() {
    if command -v nginx &>/dev/null; then _sync_state_if_needed "INST_NGINX"; fi
    if command -v xray &>/dev/null; then _sync_state_if_needed "INST_XRAY"; fi
    if command -v sing-box &>/dev/null; then _sync_state_if_needed "INST_SINGBOX"; fi
    if command -v hysteria &>/dev/null; then _sync_state_if_needed "INST_HYSTERIA2"; fi
    if command -v caddy-naive &>/dev/null; then _sync_state_if_needed "INST_NAIVE"; fi
    if command -v wgcf &>/dev/null; then _sync_state_if_needed "INST_WARP"; fi
    if command -v unbound &>/dev/null; then _sync_state_if_needed "INST_UNBOUND"; fi

    if systemctl is-active --quiet nginx 2>/dev/null && [[ -f /etc/nginx/conf.d/servers.conf ]]; then
        _sync_state_if_needed "CONF_NGINX"
    fi
    if systemctl is-active --quiet xray 2>/dev/null && [[ -f /usr/local/etc/xray/config.json ]]; then
        _sync_state_if_needed "CONF_XRAY"
    fi
    if systemctl is-active --quiet sing-box 2>/dev/null && [[ -f /etc/sing-box/config.json ]]; then
        _sync_state_if_needed "CONF_SINGBOX"
    fi
    if systemctl is-active --quiet hysteria-server 2>/dev/null && [[ -f /etc/hysteria/config.yaml ]]; then
        _sync_state_if_needed "CONF_HYSTERIA2"
    fi
    if systemctl is-active --quiet caddy-naive 2>/dev/null && [[ -f /etc/caddy-naive/Caddyfile ]]; then
        _sync_state_if_needed "CONF_NAIVE"
    fi
    if [[ -f /etc/wgcf/wgcf-profile.conf ]] && [[ -n "$(get_state WGCF_PRIVATE_KEY)" ]]; then
        _sync_state_if_needed "CONF_WARP"
    fi
    _sync_cert_state
}

_sync_cert_state() {
    [[ "$(get_step INST_CERT)" == "1" ]] && return 0

    local CF_DOMAIN_MAP="/etc/cloudflare/domain_map.conf"
    [[ -f "$CF_DOMAIN_MAP" ]] || return 0

    local xhttp grpc reality anytls
    xhttp=$(   grep "^XHTTP_DOMAIN="   "$CF_DOMAIN_MAP" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true )
    grpc=$(    grep "^GRPC_DOMAIN="    "$CF_DOMAIN_MAP" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true )
    reality=$( grep "^REALITY_DOMAIN=" "$CF_DOMAIN_MAP" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true )
    anytls=$(  grep "^ANYTLS_DOMAIN="  "$CF_DOMAIN_MAP" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\"" || true )

    local cert_ok=false
    for d in "$xhttp" "$grpc" "$reality" "$anytls"; do
        [[ -z "$d" ]] && continue
        local root
        root=$(echo "$d" | awk -F. '{print $(NF-1)"."$NF}')
        if [[ -f "/etc/letsencrypt/live/${root}/fullchain.pem" ]]; then
            cert_ok=true
            break
        fi
    done

    $cert_ok || return 0

    # 规则 1（2026-10-02）：域名分配只能由「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」写。
    # 这里曾把 domain_map.conf 的四个值 + 三份域名清单写回 state（= 启动自愈）；
    # 现在只做**只读兜底**（函数末尾的赋内存），并提示去「域名与证书 → 申请证书/配置表 → 配置域名表」，不再写域名分配族。
    # ⚠️ INST_CERT=1 不属于域名分配族，保留写入（否则每次启动都会重复走证书流程）。
    if [[ -n "${xhttp}${grpc}${reality}${anytls}" ]]; then
        log_warn "state 缺域名分配（domain_map.conf 里有: ${xhttp:-}${grpc:+ $grpc}${reality:+ $reality}${anytls:+ $anytls}）"
        log_warn "  已只读兜底到内存，**未写 state**；请到「域名与证书 → 申请证书/配置表 → 配置域名表」（或「刷新/修复域名协议分配」）按配置表重建"
    fi
    log_info "已自动同步证书状态（检测到有效的 Let's Encrypt 证书）"

    [[ -n "$xhttp"   ]] && XHTTP_DOMAIN="$xhttp"
    [[ -n "$grpc"    ]] && GRPC_DOMAIN="$grpc"
    [[ -n "$reality" ]] && REALITY_DOMAIN="$reality"
    [[ -n "$anytls"  ]] && ANYTLS_DOMAIN="$anytls"
}

# 把 state 文件里的标量键加载成内存变量（init_state 启动时与每个菜单动作的
# 子 shell 开头各跑一次；save_state 只写文件不改变量，靠这里防内存过期）。
_load_state_vars() {
    OS_ID=$(get_state "OS_ID")
    OS_NAME=$(get_state "OS_NAME")
    PKG_MANAGER=$(get_state "PKG_MANAGER")
    # shellcheck disable=SC2034
    KERNEL_UPGRADED=$(get_state "KERNEL_UPGRADED")
    HW_CPU_CORES=$(get_state "HW_CPU_CORES")
    HW_MEM_GB=$(get_state "HW_MEM_GB")
    HW_BANDWIDTH=$(get_state "HW_BANDWIDTH")
    HW_DUAL_STACK=$(get_state "HW_DUAL_STACK")
    HW_DISK_TYPE=$(get_state "HW_DISK_TYPE")
    HW_REGION=$(get_state "HW_REGION")
    UNBOUND_SERVICE_NAME=$(get_state "UNBOUND_SERVICE_NAME")
    XHTTP_DOMAIN=$(get_state "XHTTP_DOMAIN")
    GRPC_DOMAIN=$(get_state "GRPC_DOMAIN")
    REALITY_DOMAIN=$(get_state "REALITY_DOMAIN")
    ANYTLS_DOMAIN=$(get_state "ANYTLS_DOMAIN")
    HYSTERIA2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")
    NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")
    XHTTP_PATH=$(get_state "XHTTP_PATH")
    GRPC_SERVICE_NAME=$(get_state "GRPC_SERVICE_NAME")
    XRAY_UUID=$(get_state "XRAY_UUID")
    XRAY_PUBLIC_KEY=$(get_state "XRAY_PUBLIC_KEY")
    SINGBOX_PASSWORD=$(get_state "SINGBOX_PASSWORD")
    XRAY_PADDING=$(get_state "XRAY_PADDING")
    XHTTP_REALITY_SNI=$(get_state "XHTTP_REALITY_SNI")
    XHTTP_REALITY_DOMAIN=$(get_state "XHTTP_REALITY_DOMAIN")

    # ── BUG FIX：恢复 REALITY_SERVER_NAMES 数组 ──────────────
    # 原代码只保存了 REALITY_SNI（第一个元素），导致 do_conf_nginx
    # 调用 generate_sni_map 时数组为空，stream map 缺失公共域名路由。
    local _reality_sn_str
    _reality_sn_str=$(get_state "REALITY_SERVER_NAMES")
    REALITY_SERVER_NAMES=()
    if [[ -n "$_reality_sn_str" ]]; then
        read -ra REALITY_SERVER_NAMES <<< "$_reality_sn_str"
    fi

    WGCF_PRIVATE_KEY=$(get_state "WGCF_PRIVATE_KEY")
    WGCF_PEER_PUBKEY=$(get_state "WGCF_PEER_PUBKEY")
    WGCF_ADDRESS=$(get_state "WGCF_ADDRESS")
    WGCF_ENDPOINT=$(get_state "WGCF_ENDPOINT")
    WGCF_ENDPOINT_HOST=$(get_state "WGCF_ENDPOINT_HOST")
    WGCF_ENDPOINT_PORT=$(get_state "WGCF_ENDPOINT_PORT")
}

init_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"

    if [[ ! -f "$STATE_FILE" ]]; then
        cat > "$STATE_FILE" << 'ENV'
# xray-nginx-deploy state file
OS_ID=''
OS_NAME=''
PKG_MANAGER=''
BBR_VERSION=''
KERNEL_UPGRADED='0'

HW_CPU_CORES=''
HW_MEM_GB=''
HW_BANDWIDTH=''
HW_DUAL_STACK=''
HW_DISK_TYPE=''
HW_REGION=''
UNBOUND_SERVICE_NAME=''

XRAY_PADDING=''

XHTTP_DOMAIN=''
GRPC_DOMAIN=''
REALITY_DOMAIN=''
ANYTLS_DOMAIN=''
NAIVE_DOMAIN=''
NAIVE_USER=''
NAIVE_PASS=''
ALL_DOMAINS=''
CDN_DOMAINS=''
DIRECT_DOMAINS=''
XHTTP_PATH=''
GRPC_SERVICE_NAME=''

XRAY_UUID=''
XRAY_PUBLIC_KEY=''
XRAY_PRIVATE_KEY=''
REALITY_DEST=''
REALITY_SNI=''
REALITY_SERVER_NAMES=''
REALITY_SHORT_ID=''
REALITY_SPIDER_X=''
XHTTP_REALITY_SNI=''
XHTTP_REALITY_DOMAIN=''

SINGBOX_PASSWORD=''

HYSTERIA2_DOMAIN=''
HYSTERIA2_PASSWORD=''

WGCF_PRIVATE_KEY=''
WGCF_PEER_PUBKEY=''
WGCF_ADDRESS=''
WGCF_ENDPOINT=''
WGCF_ENDPOINT_HOST=''
WGCF_ENDPOINT_PORT=''

INST_KERNEL='0'
INST_SYSTEM='0'
INST_UNBOUND='0'
INST_NGINX='0'
INST_CERT='0'
INST_XRAY='0'
INST_SINGBOX='0'
INST_HYSTERIA2='0'
INST_NAIVE='0'
INST_WARP='0'

CONF_NGINX='0'
CONF_XRAY='0'
CONF_SINGBOX='0'
CONF_HYSTERIA2='0'
CONF_NAIVE='0'
CONF_WARP='0'
ENV
        chmod 600 "$STATE_FILE"
        log_info "状态文件已创建: $STATE_FILE"
    fi

    _load_state_vars

    _sync_inst_state

    # ── 旧格式 state 检测（规则 1：本路径**只读** —— 不迁移、不写任何域名分配）──
    # 协议标签 v1→v2 迁移只随 rebuild_protocol_domains（「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」）跑；
    # 旧机器升级后手动进一次「域名与证书 → 申请证书/配置表 → 配置域名表」重建即可（表在磁盘上，不会丢）。
    # 守卫：仅当 DOMAIN_REGISTRY 为空 **且** 任一 *_DOMAIN 标量键非空时才告警 ——
    # 「维护 → 卸载/清理」全清之后标量键也为空，不得误报。
    if [[ -z "$(get_state "DOMAIN_REGISTRY")" ]]; then
        local _any_scalar=""
        for _k in XHTTP_DOMAIN GRPC_DOMAIN REALITY_DOMAIN XHTTP_REALITY_DOMAIN \
                  ANYTLS_DOMAIN HYSTERIA2_DOMAIN NAIVE_DOMAIN; do
            [[ -n "$(get_state "$_k" "")" ]] && { _any_scalar="$_k"; break; }
        done
        if [[ -n "$_any_scalar" ]]; then
            log_warn "检测到旧格式 state：无 DOMAIN_REGISTRY，但 ${_any_scalar} 非空"
            log_warn "  本流程**不迁移、不写任何域名分配**（规则 1）。请到「域名与证书 → 申请证书/配置表 → 配置域名表」重跑一次："
            log_warn "  表内容会被重新注册为注册表并派生各槽域名（表在磁盘上，不会丢）"
        fi
    fi

    # 恢复域名数组变量（供 show_status 等使用）
    load_domain_state
}

load_os_info() {
    if [[ -n "${OS_ID:-}" ]]; then
        case "$OS_ID" in
            ubuntu|debian)
                # shellcheck disable=SC2034
                PKG_UPDATE="apt-get update -y"
                # shellcheck disable=SC2034
                PKG_INSTALL="apt-get install -y"
                ;;
            centos|rhel|rocky|almalinux|fedora)
                # shellcheck disable=SC2034
                PKG_UPDATE="dnf makecache -y"
                # shellcheck disable=SC2034
                PKG_INSTALL="dnf install -y"
                ;;
            *)
                # OS_ID 在 state 里但不在显式白名单时，可能是 detect_os 经
                # ID_LIKE 认可的衍生系统（amzn/ol 等）。这里不能仅凭 OS_ID
                # 判断 apt/dnf，交由 detect_os 依 /etc/os-release 权威判定；
                # 真正陌生的系统会在 detect_os 内 exit 1。
                load_module system
                detect_os
                ;;
        esac
        return
    fi

    load_module system
    detect_os
}

restore_domain_arrays() {
    load_module sync
    sync_restore_domain_arrays
}


show_status() {
    local s_kernel s_system s_unbound s_nginx s_cert s_xray s_singbox s_hysteria2 s_naive s_warp
    local c_nginx c_xray c_singbox c_hysteria2 c_naive c_warp
    restore_domain_arrays 2>/dev/null || true
    # shellcheck disable=SC2034
    local cf_ini_for_domain=""

    { [[ "$(get_step INST_KERNEL)"  == "1" ]] || \
      rpm -q kernel-ml >/dev/null 2>&1; } \
      && s_kernel="OK"  || s_kernel="--"

    { [[ "$(get_step INST_SYSTEM)"  == "1" ]] || \
      sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q 'bbr'; } \
      && s_system="OK"  || s_system="--"

    { [[ "$(get_step INST_UNBOUND)" == "1" ]] || \
      command -v unbound &>/dev/null; } \
      && s_unbound="OK" || s_unbound="--"

    { [[ "$(get_step INST_NGINX)"   == "1" ]] || \
      command -v nginx &>/dev/null; } \
      && s_nginx="OK"   || s_nginx="--"

    { [[ "$(get_step INST_CERT)" == "1" ]] || \
      find /etc/letsencrypt/live -name 'fullchain.pem' -quit 2>/dev/null | grep -q .; } \
      && s_cert="OK" || s_cert="--"

    { [[ "$(get_step INST_XRAY)"    == "1" ]] || \
      command -v xray &>/dev/null; } \
      && s_xray="OK"    || s_xray="--"

    { [[ "$(get_step INST_SINGBOX)" == "1" ]] || \
      command -v sing-box &>/dev/null; } \
      && s_singbox="OK" || s_singbox="--"

    { [[ "$(get_step INST_HYSTERIA2)" == "1" ]] || \
      command -v hysteria &>/dev/null; } \
      && s_hysteria2="OK" || s_hysteria2="--"

    { [[ "$(get_step INST_NAIVE)" == "1" ]] || \
      command -v caddy-naive &>/dev/null; } \
      && s_naive="OK" || s_naive="--"

    { [[ "$(get_step INST_WARP)"    == "1" ]] || \
      command -v wgcf &>/dev/null; } \
      && s_warp="OK"    || s_warp="--"

    { [[ "$(get_step CONF_NGINX)"   == "1" ]] || \
      ( systemctl is-active --quiet nginx 2>/dev/null && [[ -f /etc/nginx/conf.d/servers.conf ]] ); } \
      && c_nginx="OK"   || c_nginx="--"

    { [[ "$(get_step CONF_XRAY)"    == "1" ]] || \
      ( systemctl is-active --quiet xray 2>/dev/null && [[ -f /usr/local/etc/xray/config.json ]] ); } \
      && c_xray="OK"    || c_xray="--"

    { [[ "$(get_step CONF_SINGBOX)" == "1" ]] || \
      ( systemctl is-active --quiet sing-box 2>/dev/null && [[ -f /etc/sing-box/config.json ]] ); } \
      && c_singbox="OK" || c_singbox="--"

    { [[ "$(get_step CONF_HYSTERIA2)" == "1" ]] || \
      ( systemctl is-active --quiet hysteria-server 2>/dev/null && [[ -f /etc/hysteria/config.yaml ]] ); } \
      && c_hysteria2="OK" || c_hysteria2="--"

    { [[ "$(get_step CONF_NAIVE)" == "1" ]] || \
      ( systemctl is-active --quiet caddy-naive 2>/dev/null && [[ -f /etc/caddy-naive/Caddyfile ]] ); } \
      && c_naive="OK" || c_naive="--"

    { [[ "$(get_step CONF_WARP)"    == "1" ]] || \
      [[ -f /etc/wgcf/wgcf-profile.conf ]]; } \
      && c_warp="OK"    || c_warp="--"

    local cached_count=0
    for m in "${ALL_MODULES[@]}"; do
        if [[ -f "${LOCAL_MODULES_DIR}/${m}.sh" ]]; then
            cached_count=$((cached_count + 1))
        fi
    done
    local total_modules=${#ALL_MODULES[@]}

    if [[ "${1:-}" == "summary" ]]; then
        local _inst_ok=0 _conf_ok=0 _bad="" _pair _name _val
        for _pair in "Kernel:${s_kernel}" "System:${s_system}" "Unbound:${s_unbound}" \
                     "Nginx:${s_nginx}" "Cert:${s_cert}" "Xray:${s_xray}" \
                     "Sing-Box:${s_singbox}" "Hysteria2:${s_hysteria2}" \
                     "NaiveProxy:${s_naive}" "WARP:${s_warp}"; do
            _name="${_pair%%:*}"; _val="${_pair##*:}"
            if [[ "$_val" == "OK" ]]; then _inst_ok=$((_inst_ok+1));
            else _bad+=" ${_name} ✗"; fi
        done
        for _pair in "Nginx配置:${c_nginx}" "Xray配置:${c_xray}" "Sing-Box配置:${c_singbox}" \
                     "Hysteria2配置:${c_hysteria2}" "NaiveProxy配置:${c_naive}" "WARP配置:${c_warp}"; do
            _name="${_pair%%:*}"; _val="${_pair##*:}"
            if [[ "$_val" == "OK" ]]; then _conf_ok=$((_conf_ok+1));
            else _bad+=" ${_name} ✗"; fi
        done
        if [[ "$(get_state "CREDENTIAL_RESET_INCOMPLETE" "0")" == "1" ]]; then
            echo -e "  ${RED}⚠ 凭据重置未完成：请先重新执行「客户端订阅 → 重置全部凭据」${NC}"
        fi
        echo -e "  ${WHITE}组件 ${_inst_ok}/10 OK · 配置 ${_conf_ok}/6 OK · 模块缓存 ${cached_count}/${total_modules} · REGION ${HW_REGION:-eu}${NC}${RED}${_bad}${NC}"
        return 0
    fi

    echo ""
    echo -e "${BLUE}================ 当前状态 ================${NC}"
    if [[ "$(get_state "CREDENTIAL_RESET_INCOMPLETE" "0")" == "1" ]]; then
        echo -e "  ${RED}⚠ 凭据重置未完成：请先重新执行「客户端订阅 → 重置全部凭据」${NC}"
        echo ""
    fi
    echo "  [安装]"
    printf "    %-20s %s\n" "Kernel"   "${s_kernel}"
    printf "    %-20s %s\n" "System"   "${s_system}"
    printf "    %-20s %s\n" "Unbound"  "${s_unbound}"
    printf "    %-20s %s\n" "Nginx"    "${s_nginx}"
    printf "    %-20s %s\n" "Cert"     "${s_cert}"
    printf "    %-20s %s\n" "Xray"     "${s_xray}"
    printf "    %-20s %s\n" "Sing-Box"  "${s_singbox}"
    printf "    %-20s %s\n" "Hysteria2" "${s_hysteria2}"
    printf "    %-20s %s\n" "NaiveProxy" "${s_naive}"
    printf "    %-20s %s\n" "WARP"      "${s_warp}"

    echo ""
    echo "  [配置]"
    printf "    %-20s %s\n" "Nginx"    "${c_nginx}"
    printf "    %-20s %s\n" "Xray"     "${c_xray}"
    printf "    %-20s %s\n" "Sing-Box"  "${c_singbox}"
    printf "    %-20s %s\n" "Hysteria2" "${c_hysteria2}"
    printf "    %-20s %s\n" "NaiveProxy" "${c_naive}"
    printf "    %-20s %s\n" "WARP"      "${c_warp}"

    echo ""
    echo "  [域名]"
    {
        local registry
        registry=$(get_state "DOMAIN_REGISTRY")
        if [[ -n "$registry" ]]; then
            for d in $registry; do
                local suffix mode protos tag
                suffix=$(echo "$d" | tr '.' '_')
                mode=$(get_state "DOMAIN_MODE_${suffix}")
                protos=$(get_state "DOMAIN_PROTO_${suffix}")
                [[ "$mode" == "cdn" ]] && tag="CDN" || tag="直连"
                printf "  %-10s : %-30s %s\n" "$protos" "$d" "$tag"
            done
        else
            echo "  暂无"
        fi
    }

    if [[ -n "${HW_CPU_CORES:-}" ]]; then
        echo ""
        echo "  [硬件]"
        echo "    CPU: ${HW_CPU_CORES} | MEM: ${HW_MEM_GB}GB | BW: ${HW_BANDWIDTH} | STACK: ${HW_DUAL_STACK} | DISK: ${HW_DISK_TYPE} | REGION: ${HW_REGION:-eu}"
    fi

    echo ""
    echo "  [模块缓存]  ${cached_count}/${total_modules} 个已缓存到本地（「维护 → 同步模块」可同步更新）"

    echo -e "${BLUE}==========================================${NC}"
    echo ""
}

# ── 查看域名分配与证书到期 ─────────────────────────────────
# 分配以 DOMAIN_PRIMARY_* 主槽位为权威来源（与“刷新域名协议分配”写出的一致），
show_domain_allocation() {
    restore_domain_arrays 2>/dev/null || true
    local registry
    registry=$(get_state "DOMAIN_REGISTRY")

    # 协议主槽位：(展示名, DOMAIN_PRIMARY_* 键, state 回落 *_DOMAIN 键)
    local entries=(
        "Reality:DOMAIN_PRIMARY_XRAY_REALITY:REALITY_DOMAIN"
        "xhttp:DOMAIN_PRIMARY_XRAY_XHTTP:XHTTP_DOMAIN"
        "gRPC:DOMAIN_PRIMARY_XRAY_GRPC:GRPC_DOMAIN"
        "AnyTLS:DOMAIN_PRIMARY_SINGBOX:ANYTLS_DOMAIN"
        "Hysteria2:DOMAIN_PRIMARY_HYSTERIA2:HYSTERIA2_DOMAIN"
        "NaiveProxy:DOMAIN_PRIMARY_NAIVEPROXY:NAIVE_DOMAIN"
        "xhttp-Reality:DOMAIN_PRIMARY_XHTTP_REALITY:XHTTP_REALITY_DOMAIN"
    )
    declare -A role=() mode=()
    local entry name rest key fb dom
    for entry in "${entries[@]}"; do
        name=${entry%%:*}; rest=${entry#*:}
        key=${rest%%:*};  fb=${rest#*:}
        dom=$(get_state "$key")
        [[ -z "$dom" ]] && dom="${!fb:-}"
        [[ -z "$dom" ]] && continue
        role["$dom"]+="${role["$dom"]:+" + "}$name"
        if [[ " ${CDN_DOMAINS[*]:-} " == *" $dom "* ]]; then
            mode["$dom"]="CDN"
        else
            mode["$dom"]="直连"
        fi
    done

    # xhttp-reality 公共 SNI 场景不消耗自有域名（self-domain 态由 entries 表承载）
    local xr_sni xr_dom
    xr_sni=$(get_state "XHTTP_REALITY_SNI")
    xr_dom=$(get_state "XHTTP_REALITY_DOMAIN")

    # 注册表兜底：未承载协议的域名 → 备用
    local sub
    for d in $registry; do
        [[ -n "${role[$d]:-}" ]] && continue
        role["$d"]="备用（未承载协议）"
        sub=${d//./_}
        [[ "$(get_state "DOMAIN_MODE_${sub}")" == "cdn" ]] && mode["$d"]="CDN" || mode["$d"]="直连"
    done

    # 展示顺序：注册表在前，额外自有域（如 xhttp-reality 专用域）追加在后
    local -a doms=()
    local used d x
    for d in $registry; do
        [[ -n "${role[$d]:-}" ]] && doms+=("$d")
    done
    for d in "${!role[@]}"; do
        used=false
        for x in "${doms[@]}"; do [[ "$x" == "$d" ]] && used=true && break; done
        $used || doms+=("$d")
    done

    echo ""
    if (( ${#doms[@]} == 0 )); then
        log_warn "暂无已注册域名"
        return 0
    fi

    echo -e "${BLUE}==========================================${NC}"
    echo "  [域名分配]  CDN=走 Cloudflare / 直连=指向服务器 IP"
    # 走 render_table 而非 printf %-24s：模式列 [CDN] 与 [直连] 宽度不同（3 vs 4 显示列），
    # printf 会让「承载协议」列错开一格（同 cert.sh 的协议一览，见 render_table 注释）。
    local -a _dbody=()
    _dbody+=("$(printf '%s\x01%s\x01%s' "域名" "模式" "承载协议")")
    _dbody+=("__RT_SEP__")
    for d in "${doms[@]}"; do
        _dbody+=("$(printf '%s\x01%s\x01%s' "$d" "[${mode[$d]}]" "${role[$d]}")")
    done
    printf '%s\n' "${_dbody[@]}" | render_table "26,8,22"

    # 公共 SNI 的 xhttp-Reality 不占自有域名，单列说明避免误以为漏配置
    if [[ -n "${xr_sni:-}" && -z "${xr_dom:-}" ]]; then
        echo "  ※ xhttp-Reality: SNI=${xr_sni}（公共 SNI 导流到 8325，不占用自有域名）"
    fi

    echo ""
    echo "  [证书到期]  （wildcard，/etc/letsencrypt/live/<根域名>）"
    declare -A root_done=()
    local root cert expiry exp_ep exp_d days color state
    # 同一张屏上的两张表用同一种画法（都走 render_table，带 + - | 边框）——
    # 一张带框一张不带框，看着像两个来源、不像一套东西。第三列带 ANSI 颜色，
    # render_table 计宽时跳过 `\x1b[..m` 序列，故颜色不会把列撑歪。
    local -a _cbody=()
    _cbody+=("$(printf '%s\x01%s\x01%s' "证书（*.根域名）" "到期日" "剩余")")
    _cbody+=("__RT_SEP__")
    for d in "${doms[@]}"; do
        root=$(printf '%s' "$d" | awk -F. '{print $(NF-1)"."$NF}')
        [[ -n "${root_done[$root]:-}" ]] && continue
        root_done["$root"]=1
        cert="/etc/letsencrypt/live/${root}/fullchain.pem"
        if [[ ! -f "$cert" ]]; then
            _cbody+=("$(printf '%s\x01%s\x01%s' "*.${root}" "-" "未申请")")
            continue
        fi
        expiry=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)
        if [[ -z "$expiry" ]]; then
            _cbody+=("$(printf '%s\x01%s\x01%s' "*.${root}" "-" "读取失败")")
            continue
        fi
        exp_ep=$(date -d "$expiry" +%s 2>/dev/null || echo 0)
        exp_d=$(date -d "$expiry" +%F 2>/dev/null || printf '%s' "$expiry")
        days=$(( (exp_ep - $(date +%s)) / 86400 ))
        if (( days < 0 )); then
            color=$RED;   state="已到期 $((-days)) 天"
        elif (( days <= 7 )); then
            color=$RED;   state="仅剩 ${days} 天"
        elif (( days < 30 )); then
            color=$YELLOW; state="剩 ${days} 天"
        else
            color=$GREEN; state="剩 ${days} 天"
        fi
        _cbody+=("$(printf '%s\x01%s\x01%b%s%b' "*.${root}" "$exp_d" "$color" "$state" "$NC")")
    done
    printf '%s\n' "${_cbody[@]}" | render_table "16,11,22"
    echo -e "${BLUE}==========================================${NC}"
    echo ""
}

do_sync_modules() {
    echo ""
    log_info "从 GitHub 下载所有模块覆盖本地缓存..."
    sync_modules

    # ⚠️ 本项【只更新 modules/】，而主菜单与各流程的文字都在 install.sh 里 ——
    # 它是启动时读一次的，本项动不了它。于是会出现「模块缓存 18/18 全绿，菜单里
    # 却看不到新增那一项」的错觉（2026-09-30 实际发生：mosdns-x 的菜单项已进
    # 仓库，用户同步完模块后菜单里没有 15，看起来像模块没下发）。
    # 这里把话说透，省得再去猜「是模块没下来还是菜单没更新」。
    echo ""
    if [[ -d "$MODULES_DIR" ]]; then
        log_warn "模块已同步。但主菜单/流程在 install.sh 里（本项不动它）——"
        log_warn "  若刚 git pull 到新提交，请退出后用仓库里的 ./install.sh 重新启动。"
    else
        log_warn "模块已同步。但主菜单/流程在 install.sh 里（本项不动它）——"
        log_warn "  当前是 curl 模式，退出后用下面这条重新启动才会看到新菜单项："
        log_warn "    bash <(curl -fsSL ${BASE_URL}/install.sh)"
    fi
    done_return
}

_ensure_wgcf() {
    [[ -z "${WGCF_PRIVATE_KEY:-}"   ]] && WGCF_PRIVATE_KEY=$(get_state "WGCF_PRIVATE_KEY")
    [[ -z "${WGCF_PEER_PUBKEY:-}"   ]] && WGCF_PEER_PUBKEY=$(get_state "WGCF_PEER_PUBKEY")
    [[ -z "${WGCF_ADDRESS:-}"       ]] && WGCF_ADDRESS=$(get_state "WGCF_ADDRESS")
    [[ -z "${WGCF_ENDPOINT:-}"      ]] && WGCF_ENDPOINT=$(get_state "WGCF_ENDPOINT")
    [[ -z "${WGCF_ENDPOINT_HOST:-}" ]] && WGCF_ENDPOINT_HOST=$(get_state "WGCF_ENDPOINT_HOST")
    [[ -z "${WGCF_ENDPOINT_PORT:-}" ]] && WGCF_ENDPOINT_PORT=$(get_state "WGCF_ENDPOINT_PORT")

    if [[ -z "${WGCF_PRIVATE_KEY:-}" ]]; then
        log_warn "未找到 WARP WireGuard 凭证，自动执行 WARP 配置（菜单选项 w）..."
        load_os_info
        load_module warp
        run_warp
        save_state "WGCF_PRIVATE_KEY"   "${WGCF_PRIVATE_KEY:-}"
        save_state "WGCF_PEER_PUBKEY"   "${WGCF_PEER_PUBKEY:-}"
        save_state "WGCF_ADDRESS"       "${WGCF_ADDRESS:-}"
        save_state "WGCF_ENDPOINT"      "${WGCF_ENDPOINT:-}"
        save_state "WGCF_ENDPOINT_HOST" "${WGCF_ENDPOINT_HOST:-}"
        save_state "WGCF_ENDPOINT_PORT" "${WGCF_ENDPOINT_PORT:-}"
        save_state "INST_WARP"          "1"
        save_state "CONF_WARP"          "1"
    fi
}

done_return() {
    echo ""
    read -rp "按回车继续..." _ || true
}


do_chain_menu() { load_module chain; do_chain_menu_impl; }

# 协议重生成后自动重放链式（幂等，配置无变化不重启）
_chain_replay_hook() {
    [[ "$(get_state CHAIN_ENABLED 0)" == "1" ]] || return 0
    load_module chain
    apply_chain_if_enabled restart || log_warn "链式重放失败，请检查链式设置"
}

run_menu_action() {
    local name="$1"
    shift
    # 子 shell 隔离：模块内 exit 1 只结束本动作、菜单存活（失败传播不靠
    # 调用方逐处 || return）。子 shell 开头重载 state 变量，因为 save_state
    # 只写文件，父进程内存变量可能是上一个动作之前的旧值。
    # 父进程先跑一次 load_domain_state：不一致告警靠 _DOMAIN_STATE_WARNED
    # 进程级去重，子 shell 继承该标记后不会每个动作重复告警。
    load_domain_state || true
    ( _load_state_vars; load_domain_state; "$@"; _rc=$?; [[ "$name" != "链式代理" ]] && _chain_replay_hook; exit $_rc ) || {
        log_warn "${name} 执行失败或中断（上方为错误输出）"
        read -rp "按回车返回菜单..." _pause || true
    }
}

save_system_optimization_state() {
    local mem_mb
    mem_mb=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
    HW_MEM_GB=${HW_MEM_GB:-$(awk -v m="$mem_mb" 'BEGIN{printf "%.1f", m/1024}')}
    HW_BANDWIDTH=${HW_BANDWIDTH:-unknown}
    HW_DUAL_STACK=${HW_DUAL_STACK:-unknown}
    HW_DISK_TYPE=${HW_DISK_TYPE:-unknown}

    BBR_VERSION=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "bbr")

    save_state "OS_ID"         "$OS_ID"
    save_state "OS_NAME"       "$OS_NAME"
    save_state "PKG_MANAGER"   "$PKG_MANAGER"
    save_state "BBR_VERSION"   "${BBR_VERSION}"
    save_state "HW_CPU_CORES"  "${HW_CPU_CORES:-$(nproc)}"
    save_state "HW_MEM_GB"     "${HW_MEM_GB}"
    save_state "HW_BANDWIDTH"  "${HW_BANDWIDTH}"
    save_state "HW_DUAL_STACK" "${HW_DUAL_STACK}"
    save_state "HW_DISK_TYPE"  "${HW_DISK_TYPE}"
    save_state "HW_REGION"     "${HW_REGION:-}"
    save_state "XRAY_PADDING"  "${XRAY_PADDING:-128-2048}"
    save_state "INST_SYSTEM"   "1"
}

do_upgrade_kernel() {
    load_module system
    run_kernel_upgrade
    save_state "INST_KERNEL" "1"

    done_return
}

do_optimize_system() {
    load_module system
    run_system_optimize
    save_system_optimization_state

    done_return
}

do_inst_unbound() {
    load_os_info
    load_module unbound
    restore_domain_arrays
    UNBOUND_SERVICE_NAME=$(get_state "UNBOUND_SERVICE_NAME")

    if [[ -z "$(get_state "ALL_DOMAINS")" ]]; then
        log_info "提示：尚未申请证书，域名解析配置将在「域名与证书 → 申请证书/配置表」完成后自动更新"
    fi

    run_unbound

    save_state "HW_DUAL_STACK"        "${HW_DUAL_STACK:-}"
    save_state "UNBOUND_SERVICE_NAME" "${UNBOUND_SERVICE_NAME:-}"
    save_state "INST_UNBOUND"         "1"
    done_return
}

do_inst_nginx() {
    load_os_info
    load_module nginx

    if command -v nginx &>/dev/null; then
        local ver reinstall
        ver=$(nginx -v 2>&1 | grep -oP '[\d.]+' | head -1 || true)
        log_info "Nginx 已安装: v${ver}"
        read -rp "是否重新安装？[y/N]: " reinstall
        if [[ "${reinstall,,}" != "y" ]]; then
            save_state "INST_NGINX" "1"
            log_info "跳过安装"
            done_return
            return
        fi
    fi

    install_nginx
    create_nginx_dirs
    generate_fake_site "/var/www/trap" "trap" "trap"
    generate_cf_realip_conf
    generate_ssl_conf
    generate_upstreams_conf

    save_state "INST_NGINX" "1"
    done_return
}

do_inst_cert() {
    load_os_info
    load_module cert
    if ! run_cert; then
        log_warn "证书/配置表流程未完成，未记为已完成（INST_CERT 未写入）"
        return 1
    fi

    # 规则 1（2026-10-02）：原 4 行把 *_DOMAIN 原样写回 —— 派生值只能由「域名与证书 → 申请证书/配置表」
    # 的「配置域名表」/「刷新/修复域名协议分配」写（run_cert 内部步骤 7/8 已写过，这里纯冗余）。
    save_state "ALL_DOMAINS"    "${ALL_DOMAINS[*]:-}"
    save_state "CDN_DOMAINS"    "${CDN_DOMAINS[*]:-}"
    save_state "DIRECT_DOMAINS" "${DIRECT_DOMAINS[*]:-}"
    save_state "XHTTP_PATH"          "${XHTTP_PATH:-}"
    save_state "GRPC_SERVICE_NAME"   "${GRPC_SERVICE_NAME:-}"
    save_state "INST_CERT"           "1"

    XHTTP_DOMAIN="${XHTTP_DOMAIN:-}"
    GRPC_DOMAIN="${GRPC_DOMAIN:-}"
    REALITY_DOMAIN="${REALITY_DOMAIN:-}"
    ANYTLS_DOMAIN="${ANYTLS_DOMAIN:-}"



    done_return
}

do_inst_xray() {
    load_os_info
    load_module xray

    if command -v xray &>/dev/null; then
        local ver reinstall
        ver=$(xray version 2>&1 | grep -oP '[\d.]+' | head -1 || true)
        log_info "Xray 已安装: v${ver}"
        read -rp "是否重新安装？[y/N]: " reinstall
        if [[ "${reinstall,,}" != "y" ]]; then
            save_state "INST_XRAY" "1"
            log_info "跳过安装"
            done_return
            return
        fi
    fi

    install_xray
    save_state "INST_XRAY" "1"

    log_info "Xray 安装完成，请继续执行「协议服务 → Xray → 配置」"
    done_return
}

do_inst_singbox() {
    load_os_info
    load_module singbox

    if command -v sing-box &>/dev/null; then
        local ver reinstall
        ver=$(sing-box version 2>&1 | grep -oP '[\d.]+' | head -1 || true)
        log_info "Sing-Box 已安装: v${ver}"
        read -rp "是否重新安装？[y/N]: " reinstall
        if [[ "${reinstall,,}" != "y" ]]; then
            save_state "INST_SINGBOX" "1"
            log_info "跳过安装"
            done_return
            return
        fi
    fi

    install_singbox
    save_state "INST_SINGBOX" "1"

    log_info "Sing-Box 安装完成，请继续执行「协议服务 → Sing-Box → 配置」"
    done_return
}

do_inst_hysteria2() {
    load_os_info
    load_module hysteria2

    if command -v hysteria &>/dev/null; then
        local ver reinstall
        ver=$(hysteria version 2>&1 | grep -oP '[\d.]+' | head -1 || true)
        log_info "Hysteria2 已安装: v${ver}"
        read -rp "是否重新安装？[y/N]: " reinstall
        if [[ "${reinstall,,}" != "y" ]]; then
            save_state "INST_HYSTERIA2" "1"
            log_info "跳过安装"
            done_return
            return
        fi
    fi

    install_hysteria2
    save_state "INST_HYSTERIA2" "1"

    log_info "Hysteria2 安装完成"
    done_return
}

do_inst_naive() {
    load_os_info
    load_module naive

    if command -v caddy-naive &>/dev/null; then
        local ver reinstall
        ver=$(caddy-naive version 2>&1 | head -1 || true)
        log_info "NaiveProxy 已安装: ${ver}"
        read -rp "是否重新安装？[y/N]: " reinstall
        if [[ "${reinstall,,}" != "y" ]]; then
            save_state "INST_NAIVE" "1"
            log_info "跳过安装"
            done_return
            return
        fi
    fi

    install_naive
    save_state "INST_NAIVE" "1"

    log_info "NaiveProxy 安装完成"
    done_return
}

# ── y. 安装 mosdns-x（DoH 入口）──────────────────────────
# 一键：装后端 → 写配置/unit → 起服务 → 自检 → 配 DoH 入口（域名/路径）。
# DoH 入口的域名/路径问答从「配置 Nginx」搬到这里 —— 入口的后端就是 mosdns-x，
# 配它属于装 mosdns-x 的一部分。
do_inst_mosdns() {
    load_os_info
    load_module mosdns

    # 入口要写进 nginx.conf 的 SNI map，没有 Nginx 配了也白配。
    if ! command -v nginx &>/dev/null; then
        log_warn "未检测到 Nginx，DoH 入口无法生效（mosdns-x 本体仍会安装并启动）"
        log_warn "  先完成「协议服务 → Nginx → 安装」与「域名与证书 → 申请证书/配置表」再回来配入口"
    fi
    if [[ -z "$(get_state 'DOMAIN_REGISTRY' '')" ]]; then
        log_warn "配置表里还没有已注册域名，DoH 入口需要证书 + 一个 443 SNI 空闲的域"
    fi

    if run_mosdns; then
        save_state "INST_MOSDNS" "1"
    elif mosdns_installed; then
        save_state "INST_MOSDNS" "1"
        log_warn "mosdns-x 已安装，但自检或 DoH 入口未完成，可再进本项补配"
    else
        log_error "mosdns-x 安装失败（未记为已安装）"
        return 1
    fi
    done_return
}

do_conf_nginx() {
    if [[ "$(get_step INST_NGINX)" != "1" ]] && ! command -v nginx &>/dev/null; then
        log_warn "请先完成「协议服务 → Nginx → 安装」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi
    if command -v nginx &>/dev/null && [[ "$(get_step INST_NGINX)" != "1" ]]; then
        save_state "INST_NGINX" "1"
    fi

    local cert_ready=false
    [[ "$(get_step INST_CERT)" == "1" ]] && cert_ready=true
    find /etc/letsencrypt/live -name 'fullchain.pem' -quit 2>/dev/null | grep -q . && cert_ready=true

    if ! $cert_ready; then
        log_warn "未检测到有效 SSL 证书，请先完成「域名与证书 → 申请证书/配置表」"
        done_return
        return
    fi

    load_os_info
    restore_domain_arrays   # 内含 REALITY_SERVER_NAMES 恢复

    # ── state 健全性检查 ────────────────────────────────────────
    # restore_domain_arrays 只读 state，不重建；若 state 陈旧会导致
    # XHTTP_DOMAIN / GRPC_DOMAIN 为空，使 generate_servers_conf 静默
    # 跳过 gRPC merged-location，令 gRPC 节点在 :8380 上无 location 匹配。
    #
    # rebuild_protocol_domains 才是"从注册表重建并写回 state"的函数，
    # 只在 collect_domains(b/c) 和 add_domain_and_cert 里被调用；
    # 直接调 do_conf_nginx 时不会触发，state 可能持有旧值。
    _cdn_state_stale=false
    if [[ ${#CDN_DOMAINS[@]} -gt 0 && -z "${XHTTP_DOMAIN:-}" ]]; then
        _cdn_state_stale=true
    fi
    if [[ "$_cdn_state_stale" == false && -z "${GRPC_DOMAIN:-}" ]]; then
        local _sreg _sd _ss _sp
        _sreg=$(get_state "DOMAIN_REGISTRY" "")
        for _sd in $_sreg; do
            _ss=$(echo "$_sd" | tr '.' '_')
            _sp=$(get_state "DOMAIN_PROTO_${_ss}" "")
            case ",${_sp}," in
                *,xray-grpc,*) _cdn_state_stale=true; break ;;
            esac
        done
    fi
    if [[ "$_cdn_state_stale" == true ]]; then
        log_warn "CDN 协议域名 state 陈旧，自动修复中..."
        [[ -z "${XHTTP_DOMAIN:-}" ]] && log_warn "  XHTTP_DOMAIN 为空"
        [[ -z "${GRPC_DOMAIN:-}"  ]] && log_warn "  GRPC_DOMAIN  为空"
        # 规则 1：本路径**只读派生**（算到内存、只告警一次、不写 state）。
        # 持久化/修复派生只能由「域名与证书 → 申请证书/配置表」的「配置域名表」/「刷新/修复域名协议分配」做。
        _domain_state_readonly_refresh
        # 修复后复查：若仍为空说明 DOMAIN_REGISTRY 本身未初始化
        if [[ ${#CDN_DOMAINS[@]} -gt 0 && -z "${XHTTP_DOMAIN:-}" ]]; then
            log_error "自动修复失败：CDN_DOMAINS 非空但 XHTTP_DOMAIN 仍为空。"
            log_warn  "请到「域名与证书 → 申请证书/配置表 → 配置域名表」重跑一次以按表重建派生"
            done_return
            return
        fi
        log_info "state 修复完成：XHTTP_DOMAIN=${XHTTP_DOMAIN:-<空>}  GRPC_DOMAIN=${GRPC_DOMAIN:-<空>}"
    fi

    XHTTP_PATH=$(get_state "XHTTP_PATH")
    if [[ -z "${XHTTP_PATH}" ]]; then
        XHTTP_PATH="/$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        save_state "XHTTP_PATH" "${XHTTP_PATH}"
        log_info "生成 XHTTP_PATH: ${XHTTP_PATH}"
    else
        log_info "复用已有 XHTTP_PATH: ${XHTTP_PATH}"
    fi

    GRPC_SERVICE_NAME=$(get_state "GRPC_SERVICE_NAME")
    if [[ -z "${GRPC_SERVICE_NAME}" ]]; then
        GRPC_SERVICE_NAME="$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        save_state "GRPC_SERVICE_NAME" "${GRPC_SERVICE_NAME}"
        log_info "生成 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    else
        log_info "复用已有 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    fi

    if ! preflight_config_check "do_conf_nginx"; then
        done_return
        return
    fi

    load_module nginx
    create_nginx_dirs
    generate_fake_site "/var/www/trap" "trap" "trap"
    generate_cf_realip_conf
    generate_ssl_conf
    generate_upstreams_conf
    generate_trap_cert
    rm -f /etc/nginx/conf.d/fallback.conf  # 旧版残留清理：fallbacks 已删，8350 不再生成
    generate_servers_conf
    # 须在 generate_nginx_conf 之前：SNI map 由后者生成。
    # declare -F 门控：install.sh 与 modules/nginx.sh 版本错位时（如 bash <(curl ...)
    # 拉到了新 install.sh 但缓存里仍是旧 nginx.sh），旧模块没这个函数，裸调会
    # "command not found" —— 结果只是静默少了个 DoH 入口，排查时毫无线索。
    if declare -F ensure_doh_conf >/dev/null; then
        ensure_doh_conf
    else
        log_warn "modules/nginx.sh 版本过旧（无 ensure_doh_conf），本次已跳过 DoH 入口"
        log_warn "  模块与 install.sh 需同版本；用仓库里的 ./install.sh 或等模块同步后再重配"
    fi
    generate_nginx_conf
    reload_nginx
    install_cf_ip_updater
    setup_cf_ip_updater
    run_cf_ip_updater

    save_state "CONF_NGINX" "1"
    done_return
}

refresh_nginx_after_xray() {
    load_module sync
    sync_refresh_nginx_routes "Xray"
}

do_conf_xray() {
    if [[ "$(get_step INST_XRAY)" != "1" ]] && ! command -v xray &>/dev/null; then
        log_warn "请先完成「协议服务 → Xray → 安装」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi
    if command -v xray &>/dev/null && [[ "$(get_step INST_XRAY)" != "1" ]]; then
        save_state "INST_XRAY" "1"
    fi

    if [[ "$(get_step CONF_NGINX)" != "1" ]] && ! command -v nginx &>/dev/null; then
        log_warn "建议先完成「协议服务 → Nginx → 配置」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi

    load_os_info
    restore_domain_arrays
    XRAY_PADDING=$(get_state "XRAY_PADDING" "128-2048")

    _ensure_wgcf

    load_module xray
    local saved_path
    saved_path=$(get_state "XHTTP_PATH")
    if [[ -n "${saved_path}" ]]; then
        XHTTP_PATH="${saved_path}"
        log_info "复用已有 XHTTP_PATH: ${XHTTP_PATH}"
    fi

    GRPC_SERVICE_NAME=$(get_state "GRPC_SERVICE_NAME")
    if [[ -z "${GRPC_SERVICE_NAME}" ]]; then
        GRPC_SERVICE_NAME="$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        save_state "GRPC_SERVICE_NAME" "${GRPC_SERVICE_NAME}"
        log_info "生成 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    else
        log_info "复用已有 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    fi

    if ! preflight_config_check "do_conf_xray"; then
        done_return
        return
    fi

    generate_xray_params
    # collect 仅在规则 3 冲突（两 Reality 槽同域名）时返回 1：不写 config.json，
    # 保持现状回主菜单，而不是带着半个 state 继续生成。
    if ! collect_reality_params; then
        log_error "Reality 伪装参数未就绪（见上方冲突说明），已中止本次配置"
        done_return
        return
    fi
    generate_xray_config || {
        log_error "生成 Xray 配置失败（借公共 SNI 但公共参数为空），中止配置，未写 config.json"
        done_return
        return
    }
    start_xray

    save_state "XRAY_UUID"             "${XRAY_UUID:-}"
    save_state "XRAY_PUBLIC_KEY"       "${XRAY_PUBLIC_KEY:-}"
    save_state "XRAY_PRIVATE_KEY"      "${XRAY_PRIVATE_KEY:-}"
    save_state "XHTTP_REALITY_PUBLIC_KEY"  "${XHTTP_REALITY_PUBLIC_KEY:-}"
    save_state "XHTTP_REALITY_PRIVATE_KEY" "${XHTTP_REALITY_PRIVATE_KEY:-}"
    save_state "XHTTP_PATH"            "${XHTTP_PATH:-}"
    save_state "GRPC_SERVICE_NAME"     "${GRPC_SERVICE_NAME:-}"
    save_state "REALITY_DEST"          "${REALITY_DEST:-}"
    save_state "REALITY_SNI"           "${REALITY_SERVER_NAMES[0]:-}"
    save_state "XHTTP_REALITY_SNI"     "${XHTTP_REALITY_SNI:-}"
    # 规则 1：此处原有 save_state "XHTTP_REALITY_DOMAIN" —— *_DOMAIN 是配置表派生值，只有配置表流程能写
    # ── BUG FIX：保存完整 serverNames 数组供 nginx 生成 SNI map 使用 ──
    save_state "REALITY_SERVER_NAMES"  "${REALITY_SERVER_NAMES[*]:-}"
    save_state "REALITY_SHORT_ID"      "${REALITY_SHORT_IDS[0]:-}"
    save_state "REALITY_SHORT_IDS" "${REALITY_SHORT_IDS[*]:-}"
    save_state "REALITY_SPIDER_X"      "${REALITY_SPIDER_X:-}"
    save_state "CONF_XRAY"             "1"

    refresh_nginx_after_xray

    done_return
}

do_conf_singbox() {
    if [[ "$(get_step INST_SINGBOX)" != "1" ]] && ! command -v sing-box &>/dev/null; then
        log_warn "请先完成「协议服务 → Sing-Box → 安装」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi
    if command -v sing-box &>/dev/null && [[ "$(get_step INST_SINGBOX)" != "1" ]]; then
        save_state "INST_SINGBOX" "1"
    fi

    if [[ "$(get_step INST_CERT)" != "1" ]]; then
        log_warn "建议先完成「域名与证书 → 申请证书/配置表」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi

    if [[ "$(get_step CONF_NGINX)" != "1" ]]; then
        log_info "提示：Nginx 尚未配置（「协议服务 → Nginx → 配置」），443 SNI 分流暂不可用；"
        log_info "      Sing-Box 本身可正常启动，待 Nginx 配置完成后流量即自动接通。"
    fi

    load_os_info
    restore_domain_arrays
    ANYTLS_DOMAIN=$(get_state "ANYTLS_DOMAIN")
    # shellcheck disable=SC2034
    HYSTERIA2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")
    NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")

    if ! preflight_config_check "do_conf_singbox"; then
        done_return
        return
    fi

    _ensure_wgcf

    load_module singbox
    generate_singbox_params
    collect_singbox_params
    generate_singbox_config
    start_singbox

    save_state "SINGBOX_PASSWORD" "${SINGBOX_PASSWORD:-}"
    # 规则 1：此处原有 save_state "ANYTLS_DOMAIN" —— 原样写回派生值，删除
    save_state "CONF_SINGBOX"     "1"

    sync_refresh_nginx_routes "Sing-Box"

    done_return
}


# 协议参数变更后同步订阅: 订阅文件是静态生成的, 不重建则客户端拿到旧参数
# (如 obfs 密码改了订阅里还是旧的)。仅在订阅已存在时重建。
_rebuild_subscription_if_exists() {
    [[ -n "$(get_state "SUBSCRIPTION_PATH" "")" ]] || return 0
    load_module sync
    sync_before_client_links
    load_module client
    if run_client; then
        log_info "客户端订阅已同步重建"
    else
        log_warn "订阅重建失败，请手动运行「客户端订阅 → 生成客户端链接」"
    fi
}

do_conf_hysteria2() {
    if [[ "$(get_step INST_HYSTERIA2)" != "1" ]] && ! command -v hysteria &>/dev/null; then
        log_warn "请先完成「协议服务 → Hysteria2 → 安装」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi
    if command -v hysteria &>/dev/null && [[ "$(get_step INST_HYSTERIA2)" != "1" ]]; then
        save_state "INST_HYSTERIA2" "1"
    fi

    if [[ "$(get_step INST_CERT)" != "1" ]]; then
        log_warn "建议先完成「域名与证书 → 申请证书/配置表」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi

    load_os_info
    restore_domain_arrays

    if ! preflight_config_check "do_conf_hysteria2"; then
        done_return
        return
    fi

    load_module hysteria2
    if ! configure_hysteria2; then
        log_error "Hysteria2 配置失败"
        done_return
        return
    fi

    save_state "CONF_HYSTERIA2" "1"

    # 伪装类型可能变了，nginx 的 Hy2 域站点要跟着变（同一份设置），重建 nginx。
    sync_refresh_nginx_routes "Hysteria2"
    _rebuild_subscription_if_exists

    done_return
}

do_set_hysteria2_limits() {
    if [[ "$(get_step INST_HYSTERIA2)" != "1" ]] && ! command -v hysteria &>/dev/null; then
        log_warn "请先完成「协议服务 → Hysteria2 → 安装」"
        return
    fi
    load_module hysteria2
    set_hysteria2_limits
}

do_reconf_hysteria2() {
    echo "重新配置 Hysteria2："
    echo "  1. 全部重新配置（先清理再生成）"
    echo "  2. 只更换伪装代理（其它配置不变）"
    read -rp "输入序号 [1-2，默认 1]: " _rc
    _rc="${_rc:-1}"
    if [[ "${_rc}" == "2" ]]; then
        load_module hysteria2
        if ! change_hysteria2_proxy; then
            log_warn "更换伪装代理未完成"
        fi
        # 伪装目标变了，nginx 的 Hy2 域站点反代同一目标，重建 nginx。
        sync_refresh_nginx_routes "Hysteria2"
        done_return
        return
    fi
    read -rp "将清理 Hysteria2 配置并重新生成，确认继续吗？[y/N]: " c
    [[ "${c,,}" != "y" ]] && return

    load_module uninstall

    log_step "清理 Hysteria2 配置文件..."
    rm -f /etc/hysteria/config.yaml
    save_state "CONF_HYSTERIA2" "0"
    log_info "Hysteria2 配置清理完成，开始重新生成..."

    do_conf_hysteria2
}

do_conf_naive() {
    if [[ "$(get_step INST_NAIVE)" != "1" ]] && ! command -v caddy-naive &>/dev/null; then
        log_warn "请先完成「协议服务 → NaiveProxy → 安装」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi
    if command -v caddy-naive &>/dev/null && [[ "$(get_step INST_NAIVE)" != "1" ]]; then
        save_state "INST_NAIVE" "1"
    fi

    if [[ "$(get_step INST_CERT)" != "1" ]]; then
        log_warn "建议先完成「域名与证书 → 申请证书/配置表」"
        read -rp "是否继续？[y/N]: " c
        [[ "${c,,}" != "y" ]] && return
    fi

    load_os_info
    restore_domain_arrays

    if ! preflight_config_check "do_conf_naive"; then
        done_return
        return
    fi

    load_module naive
    configure_naive || return

    save_state "CONF_NAIVE" "1"

    if systemctl is-active --quiet nginx; then
        sync_refresh_nginx_routes "NaiveProxy"
    fi

    done_return
}

do_reconf_naive() {
    read -rp "将清理 NaiveProxy 配置并重新生成，确认继续吗？[y/N]: " c
    [[ "${c,,}" != "y" ]] && return

    load_module uninstall

    log_step "清理 NaiveProxy 配置文件..."
    rm -f /etc/caddy-naive/Caddyfile
    save_state "CONF_NAIVE" "0"
    log_info "NaiveProxy 配置清理完成，开始重新生成..."

    do_conf_naive
}

do_preflight_report() {
    load_os_info
    restore_domain_arrays 2>/dev/null || true
    echo ""
    log_step "配置健康检查（preflight）"
    if preflight_config_check "manual_report"; then
        echo ""
        log_info "结果：通过"
    else
        echo ""
        log_warn "结果：有硬失败项，请按上述提示修复后再运行 do_conf_*"
    fi
    done_return
}

do_client() {
    load_module sync
    sync_before_client_links
    load_module client
    run_client || { done_return; return 1; }
    done_return
}

_new_uuid() {
    if command -v xray &>/dev/null; then
        xray uuid
    else
        cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen
    fi
}

_new_xray_short_ids() {
    printf '%s %s %s %s %s' \
        "$(openssl rand -hex 4)" \
        "$(openssl rand -hex 4)" \
        "$(openssl rand -hex 4)" \
        "$(openssl rand -hex 6)" \
        "$(openssl rand -hex 8)"
}

_new_xhttp_path() {
    printf '/%s' "$(tr -d '-' < /proc/sys/kernel/random/uuid)"
}

_new_subscription_path() {
    local old_path machine_name sub_name new_path
    old_path=$(get_state "SUBSCRIPTION_PATH" "")
    if [[ "${old_path}" =~ ^/[A-Za-z0-9._-]+$ ]]; then
        rm -f "/var/www/html${old_path}"
    fi

    machine_name=$(hostname -s 2>/dev/null || echo "server")
    sub_name=$(printf '%s' "${machine_name:-server}" | tr -c 'A-Za-z0-9._-' '-')
    sub_name="${sub_name:-server}"
    new_path="/sub-${sub_name}-$(tr -d '-' < /proc/sys/kernel/random/uuid)"
    save_state "SUBSCRIPTION_PATH" "${new_path}" || return 1
    log_info "已生成新订阅路径: ${new_path}"
}

_is_conf_step_enabled() {
    local step="$1"
    [[ "$(get_step "$step")" == "1" ]]
}

_restart_rotated_service() {
    local service="$1" backup="$2" config="$3" keep_backup="${4:-0}"

    if ! systemctl cat "$service" >/dev/null 2>&1; then
        log_warn "${service} 单元不存在，跳过重启（配置已更新）"
        [[ "$keep_backup" == "1" ]] || rm -f "$backup"
        return 0
    fi

    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl restart "$service"; then
        [[ "$keep_backup" == "1" ]] || rm -f "$backup"
        return 0
    fi

    log_error "${service} 重启失败，恢复旧配置"
    mv -f "$backup" "$config" 2>/dev/null || true
    systemctl restart "$service" 2>/dev/null || true
    return 1
}

_sync_nginx_after_credential_reset() {
    _is_conf_step_enabled "CONF_NGINX" || return 0

    log_step "同步 Nginx 协议入口配置..."
    load_os_info
    restore_domain_arrays

    if ! preflight_config_check "credential_reset_nginx_sync"; then
        log_error "Nginx 同步前检查失败，已停止安全重置"
        return 1
    fi

    load_module nginx
    generate_upstreams_conf
    rm -f /etc/nginx/conf.d/fallback.conf  # 旧版残留清理：fallbacks 已删，8350 不再生成
    generate_servers_conf || return 1
    # 静默同步：已配 DoH 时补回 SNI 路由；未配置则完全不打扰（不弹菜单）。
    # declare -F 门控同上：模块版本错位时旧模块没这个函数，不能裸调，但也不能
    # 安静跳过 —— 那样 nginx.conf 会丢掉 DoH 的 SNI 路由，入口静默失效。
    if [[ -n "$(get_state 'DOH_DOMAIN' '')" ]]; then
        if declare -F ensure_doh_conf >/dev/null; then
            ensure_doh_conf
        else
            log_warn "modules/nginx.sh 版本过旧（无 ensure_doh_conf），DoH 的 SNI 路由未补回"
            log_warn "  用仓库里的 ./install.sh 重跑「配置 Nginx」可修复"
        fi
    fi
    generate_nginx_conf
    if ! nginx -t; then
        log_error "Nginx 配置验证失败，已停止安全重置"
        return 1
    fi
    if ! systemctl restart nginx; then
        log_error "Nginx 重启失败，已停止安全重置"
        return 1
    fi
    log_info "Nginx 已同步新 XHTTP 路径"
}

_restore_xray_after_nginx_sync_failure() {
    local config="/usr/local/etc/xray/config.json"
    [[ -n "${RESET_XRAY_BACKUP:-}" && -f "${RESET_XRAY_BACKUP}" ]] || return 0

    log_error "Nginx 同步失败，恢复 Xray 旧配置和旧 XHTTP 路径"
    mv -f "${RESET_XRAY_BACKUP}" "$config" 2>/dev/null || true
    save_state "XRAY_UUID" "${RESET_OLD_XRAY_UUID:-}"
    save_state "XRAY_PRIVATE_KEY" "${RESET_OLD_XRAY_PRIVATE_KEY:-}"
    save_state "XRAY_PUBLIC_KEY" "${RESET_OLD_XRAY_PUBLIC_KEY:-}"
    [[ -n "${RESET_OLD_XHTTP_REALITY_PRIVATE_KEY:-}" ]] && save_state "XHTTP_REALITY_PRIVATE_KEY" "${RESET_OLD_XHTTP_REALITY_PRIVATE_KEY}"
    [[ -n "${RESET_OLD_XHTTP_REALITY_PUBLIC_KEY:-}" ]] && save_state "XHTTP_REALITY_PUBLIC_KEY" "${RESET_OLD_XHTTP_REALITY_PUBLIC_KEY}"
    save_state "REALITY_SHORT_IDS" "${RESET_OLD_REALITY_SHORT_IDS:-}"
    save_state "REALITY_SHORT_ID" "${RESET_OLD_REALITY_SHORT_ID:-}"
    [[ -n "${RESET_OLD_XHTTP_PATH:-}" ]] && save_state "XHTTP_PATH" "${RESET_OLD_XHTTP_PATH}"
    systemctl restart xray.service 2>/dev/null || true
}

# 凭据重置中途失败：标记 state 并醒目警告。子 shell 隔离后菜单不再退出，
# 靠标记在状态栏持续提示，直到一次完整重置成功才清除。
_credential_reset_incomplete_warn() {
    save_state "CREDENTIAL_RESET_INCOMPLETE" "1" || true
    log_error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log_error "凭据已部分轮换，重置未完成！"
    log_error "请先重新执行「客户端订阅 → 重置全部凭据」，成功后再生成订阅；"
    log_error "在此之前不要分发新链接，旧订阅与服务端可能不一致。"
    log_error "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

_rotate_xray_credentials() {
    local config="/usr/local/etc/xray/config.json"
    _is_conf_step_enabled "CONF_XRAY" || return 0
    [[ -f "${config}" ]] || { log_warn "跳过 Xray：未找到 ${config}"; return 0; }

    if ! command -v xray &>/dev/null; then
        log_warn "跳过 Xray：未找到 xray 命令"
        return 0
    fi

    log_step "轮换 Xray UUID / Reality 密钥 / shortIds..."
    local new_uuid keypair keypair_xhr new_private new_public new_xhr_private new_xhr_public new_short_ids new_xhttp_path tmp backup
    new_uuid=$(_new_uuid)
    keypair=$(xray x25519)
    new_private=$(echo "$keypair" | grep -i "private" | awk '{print $NF}')
    new_public=$(echo "$keypair" | grep -i "public\|password" | awk '{print $NF}')
    keypair_xhr=$(xray x25519)
    new_xhr_private=$(echo "$keypair_xhr" | grep -i "private" | awk '{print $NF}')
    new_xhr_public=$(echo "$keypair_xhr" | grep -i "public\|password" | awk '{print $NF}')
    new_short_ids=$(_new_xray_short_ids)
    new_xhttp_path=$(_new_xhttp_path)
    tmp="${config}.tmp.$$.json"
    backup="${config}.bak.$$"

    if ! NEW_XRAY_UUID="${new_uuid}" \
        NEW_XRAY_PRIVATE_KEY="${new_private}" \
        NEW_XHTTP_REALITY_PRIVATE_KEY="${new_xhr_private}" \
        NEW_XRAY_SHORT_IDS="${new_short_ids}" \
        NEW_XHTTP_PATH="${new_xhttp_path}" \
        python3 - "$config" "$tmp" << 'PY'
import json
import os
import sys
from pathlib import Path

path = Path(sys.argv[1])
tmp = Path(sys.argv[2])
with path.open() as f:
    config = json.load(f)

new_uuid = os.environ["NEW_XRAY_UUID"]
new_private_key = os.environ["NEW_XRAY_PRIVATE_KEY"]
new_xhr_private_key = os.environ["NEW_XHTTP_REALITY_PRIVATE_KEY"]
new_short_ids = os.environ["NEW_XRAY_SHORT_IDS"].split()
new_xhttp_path = os.environ["NEW_XHTTP_PATH"]

changed = 0
for inbound in config.get("inbounds", []):
    for client in inbound.get("settings", {}).get("clients", []):
        if "id" in client:
            client["id"] = new_uuid
            changed += 1

    reality = inbound.get("streamSettings", {}).get("realitySettings")
    if reality:
        if inbound.get("tag") == "vless-xhttp-reality":
            reality["privateKey"] = new_xhr_private_key
        else:
            reality["privateKey"] = new_private_key
        reality["shortIds"] = new_short_ids
        changed += 1

    xhttp = inbound.get("streamSettings", {}).get("xhttpSettings")
    if xhttp and "path" in xhttp:
        xhttp["path"] = new_xhttp_path
        changed += 1

    # 兼容旧配置：2026-12-08 前生成的 config 可能还有 reality-direct 的
    # XHTTP fallback（dest=8325），轮换时也要同步其 path；新生成的配置已无
    # fallbacks，这段循环直接为空，不影响任何东西。
    for fb in inbound.get("settings", {}).get("fallbacks", []):
        if fb.get("dest") == "127.0.0.1:8325" and "path" in fb:
            fb["path"] = new_xhttp_path
            changed += 1

# wireguard 出站用 gVisor（noKernelTun=true），避免内核 TUN 占 IPv6 路由表 10230：
# 否则带 IPv6 地址的 warp 出站在第二个实例（run -test）下报
# "failed to find available ipv6 table index"。没有 wireguard 出站则跳过（不报错）。
for outbound in config.get("outbounds", []):
    if outbound.get("protocol") == "wireguard":
        outbound.setdefault("settings", {})["noKernelTun"] = True
        break

if changed == 0:
    sys.exit("no Xray client or Reality credential fields matched")

with tmp.open("w") as f:
    json.dump(config, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY
    then
        rm -f "$tmp"
        log_error "Xray 配置字段匹配失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi

    if ! xray run -test -config "$tmp"; then
        rm -f "$tmp"
        log_error "Xray 配置验证失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi
    cp -p "$config" "$backup"
    mv -f "$tmp" "$config"

    RESET_OLD_XRAY_UUID=$(get_state "XRAY_UUID" "")
    RESET_OLD_XRAY_PRIVATE_KEY=$(get_state "XRAY_PRIVATE_KEY" "")
    RESET_OLD_XRAY_PUBLIC_KEY=$(get_state "XRAY_PUBLIC_KEY" "")
    RESET_OLD_XHTTP_REALITY_PRIVATE_KEY=$(get_state "XHTTP_REALITY_PRIVATE_KEY" "")
    RESET_OLD_XHTTP_REALITY_PUBLIC_KEY=$(get_state "XHTTP_REALITY_PUBLIC_KEY" "")
    RESET_OLD_REALITY_SHORT_IDS=$(get_state "REALITY_SHORT_IDS" "")
    RESET_OLD_REALITY_SHORT_ID=$(get_state "REALITY_SHORT_ID" "")
    RESET_OLD_XHTTP_PATH=$(get_state "XHTTP_PATH" "")
    RESET_XRAY_BACKUP="$backup"
    _restart_rotated_service "xray.service" "$backup" "$config" "1" || { _credential_reset_incomplete_warn; exit 1; }
    # 关键：必须同步回 shell 内存变量，不能只 save_state 写文件。
    # 后续同一次运行里的 _sync_nginx_after_credential_reset → generate_servers_conf
    # 直接内插 ${XHTTP_PATH}（nginx.sh 不重读 state）；若内存变量仍是旧值，
    # nginx 的 xhttp location 会停留在旧 path，与已轮换的 config/订阅错位 → xhttp 节点全挂。
    XRAY_UUID="${new_uuid}"
    XRAY_PRIVATE_KEY="${new_private}"
    XRAY_PUBLIC_KEY="${new_public}"
    XHTTP_REALITY_PRIVATE_KEY="${new_xhr_private}"
    XHTTP_REALITY_PUBLIC_KEY="${new_xhr_public}"
    XHTTP_PATH="${new_xhttp_path}"
    REALITY_SHORT_IDS="${new_short_ids}"
    REALITY_SHORT_ID="$(awk '{print $1}' <<< "${new_short_ids}")"
    save_state "XRAY_UUID" "${new_uuid}"
    save_state "XRAY_PRIVATE_KEY" "${new_private}"
    save_state "XRAY_PUBLIC_KEY" "${new_public}"
    save_state "XHTTP_REALITY_PRIVATE_KEY" "${new_xhr_private}"
    save_state "XHTTP_REALITY_PUBLIC_KEY" "${new_xhr_public}"
    save_state "XHTTP_PATH" "${new_xhttp_path}"
    save_state "REALITY_SHORT_IDS" "${new_short_ids}"
    save_state "REALITY_SHORT_ID" "$(awk '{print $1}' <<< "${new_short_ids}")"
    log_info "Xray 凭据已轮换"

}

_rotate_singbox_credentials() {
    local config="/etc/sing-box/config.json"
    _is_conf_step_enabled "CONF_SINGBOX" || return 0
    [[ -f "${config}" ]] || { log_warn "跳过 Sing-Box：未找到 ${config}"; return 0; }

    log_step "轮换 Sing-Box AnyTLS 密码..."
    local new_password tmp backup
    new_password=$(openssl rand -base64 24 | tr -d '=+/' | cut -c1-20)
    new_password="${new_password}-$(openssl rand -hex 4)"
    tmp="${config}.tmp.$$"
    backup="${config}.bak.$$"

    if ! NEW_SINGBOX_PASSWORD="${new_password}" python3 - "$config" "$tmp" << 'PY'
import json
import os
import sys
from pathlib import Path

path = Path(sys.argv[1])
tmp = Path(sys.argv[2])
with path.open() as f:
    config = json.load(f)

new_password = os.environ["NEW_SINGBOX_PASSWORD"]
changed = 0
for inbound in config.get("inbounds", []):
    if inbound.get("type") == "anytls":
        for user in inbound.get("users", []):
            user["password"] = new_password
            changed += 1

if changed == 0:
    sys.exit("no Sing-Box AnyTLS users matched")

with tmp.open("w") as f:
    json.dump(config, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY
    then
        rm -f "$tmp"
        log_error "Sing-Box 配置字段匹配失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi

    if command -v sing-box &>/dev/null && ! sing-box check -c "$tmp"; then
        rm -f "$tmp"
        log_error "Sing-Box 配置验证失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi
    cp -p "$config" "$backup"
    mv -f "$tmp" "$config"

    _restart_rotated_service "sing-box.service" "$backup" "$config" || { _credential_reset_incomplete_warn; exit 1; }
    save_state "SINGBOX_PASSWORD" "${new_password}"
    log_info "Sing-Box AnyTLS 密码已轮换"
}

_rotate_hysteria2_credentials() {
    local config="/etc/hysteria/config.yaml"
    _is_conf_step_enabled "CONF_HYSTERIA2" || return 0
    [[ -f "${config}" ]] || { log_warn "跳过 Hysteria2：未找到 ${config}"; return 0; }

    log_step "轮换 Hysteria2 密码..."
    local new_password tmp backup
    new_password=$(openssl rand -base64 18)
    tmp="${config}.tmp.$$"
    backup="${config}.bak.$$"

    if ! NEW_HYSTERIA2_PASSWORD="${new_password}" python3 - "$config" "$tmp" << 'PY'
import os
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
tmp = Path(sys.argv[2])
new_password = os.environ["NEW_HYSTERIA2_PASSWORD"]
text = path.read_text()
text, password_count = re.subn(r"^(\s+password:\s*).*$", rf"\g<1>{new_password}", text, flags=re.MULTILINE)
text, secret_count = re.subn(r"^(\s+secret:\s*).*$", rf"\g<1>{new_password}", text, flags=re.MULTILINE)
if password_count + secret_count == 0:
    sys.exit("no Hysteria2 password or secret fields matched")
tmp.write_text(text)
PY
    then
        rm -f "$tmp"
        log_error "Hysteria2 配置字段匹配失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi
    cp -p "$config" "$backup"
    mv -f "$tmp" "$config"

    _restart_rotated_service "hysteria-server.service" "$backup" "$config" || { _credential_reset_incomplete_warn; exit 1; }
    save_state "HYSTERIA2_PASSWORD" "${new_password}"
    # 上面的正则替换了 config.yaml 里全部 password: 行（认证 + obfs），
    # 所以混淆密码也被轮换成新密码，state 必须跟上，否则订阅仍用旧混淆密码。
    save_state "HYSTERIA2_OBFS_PASSWORD" "${new_password}"
    log_info "Hysteria2 密码已轮换"
}

_rotate_naive_credentials() {
    local config="/etc/caddy-naive/Caddyfile"
    _is_conf_step_enabled "CONF_NAIVE" || return 0
    [[ -f "${config}" ]] || { log_warn "跳过 NaiveProxy：未找到 ${config}"; return 0; }

    log_step "轮换 NaiveProxy 用户名 / 密码 / probe_resistance..."
    local new_user new_password new_probe tmp backup
    new_user="u$(openssl rand -hex 6)"
    new_password="$(openssl rand -hex 10)"
    new_probe=$(openssl rand -hex 8)
    tmp="${config}.tmp.$$"
    backup="${config}.bak.$$"

    if ! NEW_NAIVE_USER="${new_user}" \
        NEW_NAIVE_PASS="${new_password}" \
        NEW_NAIVE_PROBE="${new_probe}" \
        python3 - "$config" "$tmp" << 'PY'
import os
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
tmp = Path(sys.argv[2])
text = path.read_text()
text, auth_count = re.subn(
    r"^(\s*basic_auth\s+)\S+\s+\S+\s*$",
    rf"\g<1>{os.environ['NEW_NAIVE_USER']} {os.environ['NEW_NAIVE_PASS']}",
    text,
    flags=re.MULTILINE,
)
text, probe_count = re.subn(
    r"^(\s*probe_resistance\s+)[^.]+(\..*)$",
    rf"\g<1>{os.environ['NEW_NAIVE_PROBE']}\2",
    text,
    flags=re.MULTILINE,
)
if auth_count == 0 or probe_count == 0:
    sys.exit("no NaiveProxy basic_auth or probe_resistance fields matched")
tmp.write_text(text)
PY
    then
        rm -f "$tmp"
        log_error "NaiveProxy 配置字段匹配失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi

    if command -v caddy-naive &>/dev/null && ! caddy-naive validate --config "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        log_error "NaiveProxy 配置验证失败，已停止安全重置"
        _credential_reset_incomplete_warn; exit 1
    fi
    cp -p "$config" "$backup"
    mv -f "$tmp" "$config"

    _restart_rotated_service "caddy-naive.service" "$backup" "$config" || { _credential_reset_incomplete_warn; exit 1; }
    save_state "NAIVE_USER" "${new_user}"
    save_state "NAIVE_PASS" "${new_password}"
    save_state "NAIVE_PROBE_LINK" "${new_probe}"
    log_info "NaiveProxy 凭据已轮换"
}

do_reset_client_credentials() {
    log_warn "这会重置所有已配置节点的客户端凭据，旧订阅和旧节点链接将失效。"
    read -rp "确认继续？[y/N]: " c
    [[ "${c,,}" != "y" ]] && return

    save_state "CREDENTIAL_RESET_INCOMPLETE" "1"
    _rotate_xray_credentials
    _sync_nginx_after_credential_reset || {
        _restore_xray_after_nginx_sync_failure
        _credential_reset_incomplete_warn; exit 1
    }
    rm -f "${RESET_XRAY_BACKUP:-}"
    RESET_XRAY_BACKUP=""
    _rotate_singbox_credentials
    _rotate_hysteria2_credentials
    _rotate_naive_credentials
    _new_subscription_path || { _credential_reset_incomplete_warn; return 1; }

    do_client || { _credential_reset_incomplete_warn; return 1; }
    save_state "CREDENTIAL_RESET_INCOMPLETE" "0"
}

do_warp() {
    load_os_info
    load_module warp
    run_warp

    save_state "WGCF_PRIVATE_KEY"   "${WGCF_PRIVATE_KEY:-}"
    save_state "WGCF_PEER_PUBKEY"   "${WGCF_PEER_PUBKEY:-}"
    save_state "WGCF_ADDRESS"       "${WGCF_ADDRESS:-}"
    save_state "WGCF_ENDPOINT"      "${WGCF_ENDPOINT:-}"
    save_state "WGCF_ENDPOINT_HOST" "${WGCF_ENDPOINT_HOST:-}"
    save_state "WGCF_ENDPOINT_PORT" "${WGCF_ENDPOINT_PORT:-}"
    save_state "INST_WARP"          "1"
    save_state "CONF_WARP"          "1"

    done_return
}

do_security_ssh() {
    load_module security
    run_security_ssh
    done_return
}

do_security_keys() {
    load_module security
    run_security_keys
    done_return
}

do_firewall_nftables() {
    load_module firewall
    run_firewall_nftables
    done_return
}

do_crowdsec_install_config() {
    load_module crowdsec
    run_crowdsec_install_config
    done_return
}

do_crowdsec_update() {
    load_module crowdsec
    run_crowdsec_update
    done_return
}

upgrade_component_method() {
    case "$1" in
        nginx)
            if command -v nginx &>/dev/null && [[ "$(nginx_install_method)" == "compiled" ]]; then
                echo "编译安装"
            else
                echo "系统仓库安装"
            fi
            ;;
        singbox) echo "系统仓库安装" ;;
        xray|hysteria2) echo "脚本安装" ;;
        naive) echo "编译安装" ;;
        mosdns) echo "GitHub 二进制" ;;
        *) echo "未知" ;;
    esac
}

upgrade_component_label() {
    case "$1" in
        nginx) echo "Nginx" ;;
        xray) echo "Xray" ;;
        singbox) echo "Sing-Box" ;;
        hysteria2) echo "Hysteria2" ;;
        naive) echo "NaiveProxy(Caddy)" ;;
        mosdns) echo "mosdns-x" ;;
        all) echo "全部组件" ;;
        *) echo "$1" ;;
    esac
}

upgrade_command_version() {
    case "$1" in
        nginx) nginx -v 2>&1 | grep -oP '[0-9]+(\.[0-9]+)+' | head -1 || true ;;
        xray) xray version 2>&1 | grep -oP '[0-9]+(\.[0-9]+)+' | head -1 || true ;;
        singbox) sing-box version 2>&1 | grep -oP '[0-9]+(\.[0-9]+)+' | head -1 || true ;;
        hysteria2) hysteria version 2>&1 | grep -oP '[0-9]+(\.[0-9]+)+' | head -1 || true ;;
        naive) caddy-naive version 2>&1 | grep -oP 'v?[0-9]+(\.[0-9]+)+' | head -1 | sed 's/^v//' || true ;;
        # ⚠️ 必须取 build time，不能取 mosdns 自报的版本号：
        # `mosdns version` 输出 "version: v4.6.0, build time: 26.05.25"，其中
        # v4.6.0 是 mosdns-x 自己的版本，发布 tag 才是 v26.05.25。用 4.6.0 去比
        # tag 会永远判「可升级」，升级动作却什么也升不动（同 nginx mainline/stable 那类坑）。
        mosdns) mosdns version 2>&1 | grep -oP 'build time:\s*\K[0-9]+(\.[0-9]+)+' | head -1 || true ;;
    esac
}

upgrade_github_latest() {
    local repo="$1"
    curl -fsSL --max-time 5 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep -oP '"tag_name"\s*:\s*"\K[^"]+' \
        | head -1 \
        | grep -oP '[0-9]+(\.[0-9]+)+'
}

upgrade_apt_candidate() {
    local pkg="$1"
    timeout 5 apt-cache policy "$pkg" 2>/dev/null \
        | awk '/Candidate:/ {print $2}' \
        | grep -oP '[0-9]+(\.[0-9]+)+' \
        | head -1
}

upgrade_dnf_candidate() {
    local pkg="$1"
    # --cacheonly：只读本地元数据、不触发网络刷新；返回仓库当前可装最高版（不含已装包）
    timeout 8 dnf -q --cacheonly repoquery --latest-limit 1 "$pkg" 2>/dev/null \
        | grep -oP '[0-9]+(\.[0-9]+)+' \
        | head -1
}

# 按本机包管理器取"实际能装到的最高版本"
upgrade_repo_candidate() {
    local pkg="$1"
    if command -v dnf >/dev/null 2>&1; then
        upgrade_dnf_candidate "$pkg"
    elif command -v apt-get >/dev/null 2>&1; then
        upgrade_apt_candidate "$pkg"
    fi
}

# 官方下载页 Stable 段版本（RHEL/dnf、Debian/apt 的 nginx.org 仓库都只发布 stable 线）
upgrade_nginx_stable() {
    curl -fsSL --max-time 8 "https://nginx.org/en/download.html" 2>/dev/null \
        | tr '\n' ' ' \
        | grep -oP '<h4>Stable version</h4></center>.*?/download/nginx-\K[0-9]+\.[0-9]+\.[0-9]+(?=\.tar\.gz)' \
        | head -1
}

upgrade_remote_version() {
    case "$1" in
        nginx)
            # nginx 有 mainline（开发线，奇号段）与 stable（稳定线，偶号段）两条版本线。
            # 本脚本安装/升级一律走官方 stable 仓库（modules/nginx.sh，mainline 仓库禁用），
            # 故"最新"只认 stable：
            #   · 仓库安装 → 读本机仓库真实候选（apt/dnf），避开官方公布→仓库打包的滞后窗口；
            #   · 读不到候选（未安装 / 编译安装）→ 退回官方下载页 Stable 段。
            # 若像旧逻辑那样取 CHANGES 顶部的 mainline，会与 stable 已装版本恒不相等，
            # 造成常年误报"可升级"而升级动作实际升不动。
            if [[ "$(nginx_install_method)" == "pkg" ]]; then
                local cand
                cand=$(upgrade_repo_candidate nginx)
                [[ -n "$cand" ]] && { echo "$cand"; return; }
            fi
            upgrade_nginx_stable
            ;;
        singbox)
            # sing-box 由官方 sagernet 仓库安装（modules/singbox.sh，apt/dnf），
            # 与 nginx 同理："最新"认本机仓库候选，避开 GitHub release→仓库打包的滞后窗口；
            # 读不到候选（仓库未加/未装）→ 退回 GitHub latest。
            local cand
            cand=$(upgrade_repo_candidate sing-box)
            [[ -n "$cand" ]] && { echo "$cand"; return; }
            upgrade_github_latest SagerNet/sing-box
            ;;
        xray)      upgrade_github_latest XTLS/Xray-core ;;
        hysteria2) upgrade_github_latest apernet/hysteria ;;
        naive)     # “最新”认 klzgrad 预编译 release：有新版就一定有对应的
                   # 预编译包，不用本地编译。Caddy 官方版总比预编译先发，
                   # 拿它当标准会导致每次 Caddy 一发版就判定“需升级”，
                   # 预编译又滞后，只能去编译。
                   naive_base_version "$(upgrade_github_latest klzgrad/forwardproxy)" ;;
        mosdns)    upgrade_github_latest pmkol/mosdns-x ;;
    esac
}

upgrade_collect_remote_versions() {
    local tmp_dir comp pids=()
    tmp_dir=$(mktemp -d)
    declare -gA UPGRADE_REMOTE_VERSIONS=()
    for comp in nginx xray singbox hysteria2 naive mosdns; do
        ( upgrade_remote_version "$comp" > "${tmp_dir}/${comp}" ) &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    for comp in nginx xray singbox hysteria2 naive mosdns; do
        UPGRADE_REMOTE_VERSIONS[$comp]=$(cat "${tmp_dir}/${comp}" 2>/dev/null || true)
    done
    rm -rf "$tmp_dir"
    UPGRADE_REMOTE_VERSIONS_TS=$(date +%s)
}

restart_service_if_configured() {
    local service="$1"
    local test_cmd="${2:-}"

    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ -n "$test_cmd" ]] && ! bash -c "$test_cmd"; then
        log_warn "${service} 配置检查未通过，跳过重启"
        return 0
    fi

    if systemctl cat "$service" >/dev/null 2>&1; then
        systemctl restart "$service" || {
            log_warn "${service} 重启失败，请查看: journalctl -u ${service} --no-pager -n 50"
            return 0
        }
        log_info "${service} 已重启"
    else
        log_warn "未找到 ${service} systemd 单元，跳过重启"
    fi
}

upgrade_repo_component() {
    local component="$1"

    load_os_info
    case "$component" in
        nginx)
            if [[ "$(nginx_install_method)" == "compiled" ]]; then
                upgrade_nginx_compiled
            else
                load_module nginx
                install_nginx
            fi
            restart_service_if_configured "nginx.service" "nginx -t >/dev/null 2>&1"
            save_state "INST_NGINX" "1"
            ;;
        singbox)
            load_module singbox
            install_singbox
            restart_service_if_configured "sing-box.service" \
                '[[ ! -f /etc/sing-box/config.json ]] || sing-box check -c /etc/sing-box/config.json >/dev/null 2>&1'
            save_state "INST_SINGBOX" "1"
            ;;
    esac
}

upgrade_script_component() {
    local component="$1"

    load_os_info
    case "$component" in
        xray)
            load_module xray
            install_xray
            configure_xray_service_limits
            restart_service_if_configured "xray.service" \
                '[[ ! -f /usr/local/etc/xray/config.json ]] || xray run -test -config /usr/local/etc/xray/config.json >/dev/null 2>&1'
            save_state "INST_XRAY" "1"
            ;;
        hysteria2)
            load_module hysteria2
            install_hysteria2
            restart_service_if_configured "hysteria-server.service"
            save_state "INST_HYSTERIA2" "1"
            ;;
        mosdns)
            # ⚠️ 升级路径只能重装【二进制】，绝不能重跑 generate_mosdns_config：
            # 那份 config.yaml 是用户按自家网络手工调过的（活机就如此），
            # 覆盖 = 他的 ECS 分流行为当场变化（modules/mosdns.sh 同一禁忌）。
            if mosdns_upgrade_up_to_date; then
                log_info "mosdns-x 已是最新，跳过下载"
                save_state "INST_MOSDNS" "1"
                return 0
            fi
            load_module mosdns
            install_mosdns_binary --force
            restart_service_if_configured "mosdns.service"
            save_state "INST_MOSDNS" "1"
            ;;
    esac
}

# ── Nginx 安装方式检测 ─────────────────────────────────────────
# 返回 "pkg"（包管理器）/ "compiled"（编译安装）/ "none"（未安装）
nginx_install_method() {
    if dpkg -l nginx 2>/dev/null | grep -q '^ii'; then echo "pkg"; return; fi
    if rpm -q nginx 2>/dev/null | grep -qv 'is not installed'; then echo "pkg"; return; fi
    if command -v nginx &>/dev/null; then echo "compiled"; return; fi
    echo "none"
}

# ── Nginx 编译依赖 ─────────────────────────────────────────────
nginx_install_build_deps() {
    log_step "安装 Nginx 编译依赖..."
    case "$OS_ID" in
        ubuntu|debian)
            apt-get install -y build-essential libpcre2-dev libssl-dev zlib1g-dev >/dev/null 2>&1 ;;
        centos|rhel|rocky|almalinux|fedora)
            dnf install -y gcc make pcre2-devel openssl-devel zlib-devel >/dev/null 2>&1 ;;
    esac
}

# ── Nginx 编译升级 ─────────────────────────────────────────────
upgrade_nginx_compiled() {
    local target_ver current_ver configure_args tmp_dir src_dir
    local openssl_ver openssl_major openssl_minor
    local sbin_path pid_path old_pid waited

    # ── 版本检测，已是最新则跳过 ─────────────────────────────────
    target_ver=$(upgrade_remote_version nginx)
    [[ -z "$target_ver" ]] && { log_error "无法获取 Nginx 最新版本"; exit 1; }
    current_ver=$(upgrade_command_version nginx)
    if [[ -n "$current_ver" && "$current_ver" == "$target_ver" ]]; then
        log_info "Nginx 已是最新版本 ${current_ver}，跳过"
        return 0
    fi
    log_info "当前: ${current_ver:-未知}  →  目标: ${target_ver}"

    # ── 提取原始 configure 参数（路径全部保留）────────────────────
    configure_args=$(nginx -V 2>&1 | grep -oP '(?<=configure arguments:).*' | sed 's/^ //')
    [[ -z "$configure_args" ]] && { log_error "无法提取 Nginx 编译参数（nginx -V 输出异常）"; exit 1; }
    log_info "原编译参数: ${configure_args}"

    # --with-http_v3_module 需要 OpenSSL 3.5+ 的 QUIC API；Debian 12 /
    # Ubuntu 24.04 / Alma 9 的 OpenSSL 3.0/3.2 没有，复用原参数
    # configure 会直接报错。本脚本配置不用 HTTP/3，低版本时剔除该参数。
    openssl_ver=$(openssl version 2>/dev/null | grep -oP 'OpenSSL \K[0-9]+\.[0-9]+' | head -1)
    openssl_major=$(echo "$openssl_ver" | cut -d. -f1)
    openssl_minor=$(echo "$openssl_ver" | cut -d. -f2)
    if [[ "$openssl_major" =~ ^[0-9]+$ && "$openssl_minor" =~ ^[0-9]+$ ]] \
        && (( openssl_major < 3 || (openssl_major == 3 && openssl_minor < 5) )) \
        && [[ "$configure_args" == *"--with-http_v3_module"* ]]; then
        configure_args=$(echo "$configure_args" | sed 's/--with-http_v3_module//')
        log_warn "系统 OpenSSL ${openssl_ver} 无 QUIC API，已剔除 --with-http_v3_module（脚本配置不用 HTTP/3）"
    fi

    # 从 configure 参数中提取关键路径
    sbin_path=$(echo "$configure_args" | grep -oP '(?<=--sbin-path=)\S+')
    [[ -z "$sbin_path" ]] && sbin_path=$(command -v nginx)
    pid_path=$(echo "$configure_args" | grep -oP '(?<=--pid-path=)\S+')
    [[ -z "$pid_path" ]] && pid_path="/var/run/nginx.pid"
    log_info "二进制: ${sbin_path}  PID: ${pid_path}"

    # 检查外部 --add-module= 路径是否存在
    while IFS= read -r mod; do
        [[ -n "$mod" && ! -d "$mod" ]] && log_warn "外部模块目录不存在: $mod（configure 可能失败）"
    done < <(echo "$configure_args" | grep -oP '(?<=--add-module=)[^ ]+')

    nginx_install_build_deps

    tmp_dir=$(mktemp -d)
    trap 'rm -rf "$tmp_dir"' RETURN

    # ── 下载源码 ──────────────────────────────────────────────────
    log_step "下载 nginx-${target_ver} 源码..."
    curl -fsSL --max-time 120 \
        "https://nginx.org/download/nginx-${target_ver}.tar.gz" \
        -o "${tmp_dir}/nginx.tar.gz" \
        || { log_error "下载 Nginx 源码失败"; exit 1; }

    tar -xzf "${tmp_dir}/nginx.tar.gz" -C "$tmp_dir"
    src_dir=$(find "$tmp_dir" -maxdepth 1 -name 'nginx-*' -type d | head -1)
    [[ -z "$src_dir" ]] && { log_error "源码解压失败"; exit 1; }

    # ── 编译（复用原始 configure 参数，路径与原安装完全一致）──────
    pushd "$src_dir" >/dev/null
    log_step "configure..."
    # shellcheck disable=SC2086
    ./configure $configure_args 2>&1 || { popd >/dev/null; log_error "Nginx configure 失败"; exit 1; }

    log_step "make（$(nproc) 线程）..."
    make -j"$(nproc)" 2>&1 || { popd >/dev/null; log_error "Nginx make 失败"; exit 1; }

    # ── 热升级：只替换二进制，不覆盖配置 ────────────────────────
    log_step "替换二进制文件..."
    cp -f "$sbin_path" "${sbin_path}.old"   # 备份，供回滚
    cp -f objs/nginx "$sbin_path"
    chmod 755 "$sbin_path"
    popd >/dev/null

    # nginx 未在运行时直接启动，跳过热重启流程
    if [[ ! -f "$pid_path" ]] || ! kill -0 "$(cat "$pid_path" 2>/dev/null)" 2>/dev/null; then
        log_warn "Nginx 未在运行，直接启动新版本"
        systemctl start nginx 2>/dev/null || nginx 2>/dev/null || true
        rm -f "${sbin_path}.old"
        log_info "Nginx 编译升级完成: $(nginx -v 2>&1 | grep -oP '[0-9.]+' | head -1)"
        return 0
    fi

    # ── USR2：让 nginx 以新二进制启动新 master，保持旧 master 在线
    old_pid=$(cat "$pid_path")
    log_step "发送 USR2 启动新 master（旧 PID: ${old_pid}）..."
    kill -USR2 "$old_pid" || { log_error "USR2 发送失败"; cp -f "${sbin_path}.old" "$sbin_path"; exit 1; }

    # 等待新 master 生成 .oldbin PID 文件（最多 15 秒）
    waited=0
    while [[ ! -f "${pid_path}.oldbin" && $waited -lt 15 ]]; do
        sleep 1; (( waited++ ))
    done

    if [[ ! -f "${pid_path}.oldbin" ]]; then
        log_warn "新 master 启动超时，回滚二进制"
        cp -f "${sbin_path}.old" "$sbin_path"
        log_error "Nginx 热升级失败"
        exit 1
    fi

    # ── WINCH：旧 worker 停止接受新连接，优雅排干
    log_step "WINCH 旧 worker，等待连接排干..."
    kill -WINCH "$old_pid" 2>/dev/null || true
    sleep 3

    # ── QUIT：旧 master 退出，完成升级
    kill -QUIT "$old_pid" 2>/dev/null || true

    rm -f "${sbin_path}.old"
    log_info "Nginx 编译升级完成: $(nginx -v 2>&1 | grep -oP '[0-9.]+' | head -1)"
}

upgrade_compiled_component() {
    local component="$1"

    load_os_info
    case "$component" in
        naive)
            if naive_upgrade_up_to_date; then
                log_info "Caddy 与 forwardproxy@naive 均为最新，跳过重新编译"
                save_state "INST_NAIVE" "1"
                return 0
            fi
            load_module naive
            # 先试预编译包：klzgrad 官方 release 自带编译好的二进制，
            # 能下就不用本地编译（1 核机器编译一次十几分钟还占满 CPU）。
            if naive_try_prebuilt_upgrade; then
                log_info "已用预编译包升级 caddy-naive，跳过本地编译"
            elif [[ "$(nproc 2>/dev/null || echo 99)" -le 1 ]]; then
                # 1 核机器不在后台自动编译：这里跑在 screen/nohup 后台任务里，
                # read 拿不到输入（screen 里看不见、nohup 下直接失败，set -e
                # 还会让整个任务 FAILED）。直接跳过，如确需编译请在前台
                # 用「协议服务 → NaiveProxy → 安装」重新安装。
                log_warn "预编译包不可用，1 核机器不在后台自动编译 Caddy+forwardproxy"
                log_warn "如确需编译，请在前台运行「协议服务 → NaiveProxy → 安装」"
                log_info "已跳过 NaiveProxy 升级（当前版本保持不变）"
                save_state "INST_NAIVE" "1"
                return 0
            else
                install_naive
            fi
            restart_service_if_configured "caddy-naive.service" \
                '[[ ! -f /etc/caddy-naive/Caddyfile ]] || /usr/local/bin/caddy-naive validate --config /etc/caddy-naive/Caddyfile >/dev/null 2>&1'
            save_state "INST_NAIVE" "1"
            ;;
    esac
}

# ── mosdns-x 升级辅助：判定是否真的需要重新下载 ──
# 比较的是【发布号（build time）】：mosdns 自报的 v4.6.0 与 GitHub tag
# v26.05.25 不同源，拿它比会永远判「可升级」。任一读不到即返回 1（保守重装）。
mosdns_upgrade_up_to_date() {
    local current latest
    current=$(upgrade_command_version mosdns 2>/dev/null || true)
    latest=$(upgrade_remote_version mosdns 2>/dev/null || true)
    log_info "mosdns-x: 当前=${current:-未知} 最新=${latest:-未知}"
    [[ -z "$current" || -z "$latest" ]] && return 1
    [[ "$current" != "$latest" ]] && return 1
    return 0
}

# 把版本号归一化成 Caddy 基础版本：v2.11.7-naive2、v2.11.8-0.2026…、
# v2.11.7 都取 2.11.7 / 2.11.8，方便比较。
naive_base_version() {
    local v="${1:-}"
    v="${v#v}"
    v="${v%%-*}"
    echo "$v"
}

# ── NaiveProxy(Caddy) 升级辅助：判定是否真的需要升级 ──
# 标准是 klzgrad 预编译 release（upgrade_remote_version naive）：
# 只要有新版本，就一定有对应的预编译包。不再看 Caddy 官方版（预编译
# 总比它晚，拿它当标准等于每次发版都逼着编译），也不看 forwardproxy
# 提交（README/CI 改动也会触发编译）。查不到版本就跳过（return 0），
# 绝不因为网络问题去编译。
naive_upgrade_up_to_date() {
    local current latest
    current=$(upgrade_command_version naive 2>/dev/null || true)
    latest=$(upgrade_remote_version naive 2>/dev/null || true)
    current=$(naive_base_version "$current")
    latest=$(naive_base_version "$latest")
    log_info "caddy-naive: 当前=${current:-未知} 最新预编译=${latest:-未知}"
    if [[ -z "$current" || -z "$latest" ]]; then
        log_warn "无法获取版本信息，本次跳过 NaiveProxy 升级"
        return 0
    fi
    ver_ge "$current" "$latest"
}

run_upgrade_component() {
    local component="$1"
    local label method before after

    case "$component" in
        nginx|xray|singbox|hysteria2|naive|mosdns|all) ;;
        *)
            log_error "不支持的升级组件: ${component:-<空>}"
            exit 1
            ;;
    esac

    if [[ "$component" == "all" ]]; then
        # 先并行刷新各组件远程版本（后台子 shell），再按顺序逐个比对；
        # 只有“当前与远程都已知且当前 < 远程”才升级，其余直接跳过
        # （已是最新、或查不到版本时不重装），保证一个升完再升下一个。
        upgrade_collect_remote_versions
        local c cur rem
        for c in nginx xray singbox hysteria2 naive mosdns; do
            cur=$(upgrade_command_version "$c" 2>/dev/null || true)
            rem="${UPGRADE_REMOTE_VERSIONS[$c]:-}"
            if [[ -n "$cur" && -n "$rem" ]] && ! ver_ge "$cur" "$rem"; then
                run_upgrade_component "$c"
            else
                log_info "$(upgrade_component_label "$c") 已是最新 (${cur:-未知})，跳过"
            fi
        done
        return 0
    fi

    label=$(upgrade_component_label "$component")
    method=$(upgrade_component_method "$component")
    before=$(upgrade_command_version "$component")

    log_step "升级 ${label}（${method}）..."
    [[ -n "$before" ]] && log_info "当前版本: ${before}"

    case "$component" in
        nginx|singbox) upgrade_repo_component "$component" ;;
        xray|hysteria2|mosdns) upgrade_script_component "$component" ;;
        naive) upgrade_compiled_component "$component" ;;
    esac

    after=$(upgrade_command_version "$component")
    [[ -n "$after" ]] && log_info "升级后版本: ${after}"
    log_info "${label} 升级任务完成"
}

start_upgrade_job() {
    local component="$1"
    local label session log_file status_file pid_file runner script_path runner_script

    label=$(upgrade_component_label "$component")
    session="xray-upgrade-${component}"
    log_file="/var/log/xray-deploy/upgrade-${component}-$(date +%Y%m%d%H%M%S).log"
    status_file="/var/log/xray-deploy/upgrade-${component}.status"
    pid_file="/var/log/xray-deploy/upgrade-${component}.pid"
    runner="/tmp/xray-deploy-upgrade-${component}-$$.sh"
    script_path="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"

    mkdir -p /var/log/xray-deploy

    if [[ -n "$script_path" && -f "$script_path" ]]; then
        runner_script="bash '$script_path' --upgrade-component '$component'"
    else
        runner_script="bash <(curl -fsSL '${BASE_URL}/install.sh') --upgrade-component '$component'"
    fi

    cat > "$runner" << RUNNER
#!/usr/bin/env bash
# 此 set -euo pipefail 属于独立的后台 runner 子脚本（写入 \$runner），
# 与本文件顶部第 2 行的 set -euo pipefail 是两个进程，互不影响。
set -euo pipefail
echo \$\$ > "$pid_file"
exec >>"$log_file" 2>&1
finish() {
    local code="\$?"
    if [[ "\$code" -eq 0 ]]; then
        echo "SUCCESS $label \$(date '+%F %T') log=$log_file" > "$status_file"
        echo "[INFO] 升级任务成功: $label"
    else
        echo "FAILED $label \$(date '+%F %T') code=\$code log=$log_file" > "$status_file"
        echo "[ERROR] 升级任务失败: $label (exit=\$code)"
    fi
    rm -f "$pid_file" "$runner"
}
trap finish EXIT
echo "[INFO] 升级任务启动: $label (PID=\$\$)"
echo "[INFO] 日志文件: $log_file"
echo "RUNNING $label \$(date '+%F %T') log=$log_file pid=\$\$" > "$status_file"
$runner_script
echo "[INFO] 升级任务结束: $label"
RUNNER
    chmod 700 "$runner"

    if command -v screen >/dev/null 2>&1; then
        screen -dmS "$session" bash "$runner"
        log_info "已通过 screen 后台启动 ${label} 升级"
        log_info "查看会话: screen -r ${session}"
    else
        nohup bash "$runner" >/dev/null 2>&1 &
        log_info "未检测到 screen，已通过 nohup 后台启动 ${label} 升级"
    fi
    log_info "升级日志: ${log_file}"
    log_info "状态文件: ${status_file}"

    upgrade_job_initial_feedback "$component" "$label" "$log_file" "$status_file" "$pid_file"
}

# ---------------- 自动升级 ----------------
# 定时任务每天凌晨 3 点调 --auto-upgrade；这里只做“够间隔才升”的判断，
# 真正升级走 run_upgrade_component all（先刷新远程版本、按顺序逐个升、
# 已是最新就跳过）。失败时日志文件保留，状态记为 FAILED。
AUTO_UPGRADE_CRON_MARKER="xray-deploy-auto-upgrade"

auto_upgrade_cron_cmd() {
    local script_path
    script_path="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
    if [[ -n "$script_path" && -f "$script_path" ]]; then
        echo "bash '$script_path' --auto-upgrade"
    else
        echo "bash <(curl -fsSL '${BASE_URL}/install.sh') --auto-upgrade"
    fi
}

auto_upgrade_install_cron() {
    local cmd
    cmd="$(auto_upgrade_cron_cmd)"
    (crontab -l 2>/dev/null | grep -v "$AUTO_UPGRADE_CRON_MARKER"; \
     echo "0 3 * * * ${cmd} >>/var/log/xray-deploy/auto-upgrade-cron.log 2>&1 # ${AUTO_UPGRADE_CRON_MARKER}") | crontab -
}

auto_upgrade_remove_cron() {
    (crontab -l 2>/dev/null | grep -v "$AUTO_UPGRADE_CRON_MARKER") | crontab - 2>/dev/null || true
}

auto_upgrade_run() {
    local enabled interval last_run now log_file status
    enabled=$(get_state "AUTO_UPGRADE_ENABLED" "0")
    if [[ "$enabled" != "1" ]]; then
        echo "[INFO] 自动升级未开启，退出"
        return 0
    fi
    interval=$(get_state "AUTO_UPGRADE_INTERVAL_DAYS" "20")
    [[ "$interval" =~ ^[0-9]+$ ]] && [[ "$interval" -ge 1 ]] || interval=20
    last_run=$(get_state "AUTO_UPGRADE_LAST_RUN" "0")
    now=$(date +%s)
    if [[ "$last_run" -gt 0 ]] && [[ $(( now - last_run )) -lt $(( interval * 86400 )) ]]; then
        echo "[INFO] 自动升级：未到检查时间（间隔 ${interval} 天），跳过"
        return 0
    fi
    mkdir -p /var/log/xray-deploy
    log_file="/var/log/xray-deploy/auto-upgrade-$(date +%Y%m%d%H%M%S).log"
    echo "[INFO] 自动升级开始：$(date '+%F %T')，间隔 ${interval} 天，日志: ${log_file}" | tee -a "$log_file"
    # 拿升级锁；被占用时直接退出（上次运行时间不更新，明天再试）
    acquire_upgrade_lock >>"$log_file" 2>&1
    # 子 shell 里跑 all：里面某个组件失败导致 set -e 退出时，
    # 只结束子 shell，父进程仍能记下 FAILED 状态和日志路径
    status=0
    ( run_upgrade_component all ) >>"$log_file" 2>&1 || status=$?
    save_state "AUTO_UPGRADE_LAST_RUN" "$now"
    save_state "AUTO_UPGRADE_LAST_LOG" "$log_file"
    if [[ "$status" -eq 0 ]]; then
        save_state "AUTO_UPGRADE_LAST_STATUS" "SUCCESS"
        echo "[INFO] 自动升级完成，日志: ${log_file}" | tee -a "$log_file"
    else
        save_state "AUTO_UPGRADE_LAST_STATUS" "FAILED"
        echo "[ERROR] 自动升级失败（exit=${status}），日志保留在: ${log_file}" | tee -a "$log_file"
        echo "--- 日志末尾 50 行 ---"
        tail -n 50 "$log_file"
    fi
    return "$status"
}

manage_auto_upgrade_menu() {
    while true; do
        clear
        echo ""
        echo -e "${BLUE}================ 自动升级 ================${NC}"
        local enabled interval last_run last_status last_log
        enabled=$(get_state "AUTO_UPGRADE_ENABLED" "0")
        interval=$(get_state "AUTO_UPGRADE_INTERVAL_DAYS" "20")
        last_run=$(get_state "AUTO_UPGRADE_LAST_RUN" "0")
        last_status=$(get_state "AUTO_UPGRADE_LAST_STATUS" "无")
        last_log=$(get_state "AUTO_UPGRADE_LAST_LOG" "无")
        if [[ "$enabled" == "1" ]]; then
            echo "  状态: 已开启"
        else
            echo "  状态: 未开启"
        fi
        echo "  检查间隔: ${interval} 天（每天凌晨 3 点检查，够间隔才升）"
        if [[ "$last_run" -gt 0 ]]; then
            echo "  上次运行: $(date -d "@$last_run" '+%F %T' 2>/dev/null || echo "$last_run")"
        else
            echo "  上次运行: 从未运行"
        fi
        echo "  上次结果: ${last_status}"
        echo "  上次日志: ${last_log}"
        echo ""
        echo "  1. 开启自动升级"
        echo "  2. 关闭自动升级"
        echo "  3. 修改检查间隔"
        echo "  4. 查看最近一次自动升级日志"
        echo -e "  ${WHITE}q. 返回${NC}"
        echo ""
        local choice
        read -rp "  请选择: " choice || return
        echo ""
        case "$choice" in
            1)
                local days
                read -rp "  检查间隔（天，默认 20）: " days
                [[ -z "$days" ]] && days=20
                if ! [[ "$days" =~ ^[0-9]+$ ]] || [[ "$days" -lt 1 ]]; then
                    log_error "间隔必须是大于 0 的天数"
                    sleep 1
                    continue
                fi
                save_state "AUTO_UPGRADE_ENABLED" "1"
                save_state "AUTO_UPGRADE_INTERVAL_DAYS" "$days"
                # 从开启时起算，第一次检查在 N 天后，而不是明天凌晨就升
                save_state "AUTO_UPGRADE_LAST_RUN" "$(date +%s)"
                auto_upgrade_install_cron
                log_info "自动升级已开启：每 ${days} 天检查一次（每天凌晨 3 点）"
                read -rp "按回车继续..." _
                ;;
            2)
                save_state "AUTO_UPGRADE_ENABLED" "0"
                auto_upgrade_remove_cron
                log_info "自动升级已关闭（定时任务已移除）"
                read -rp "按回车继续..." _
                ;;
            3)
                local days
                read -rp "  新的检查间隔（天，当前 ${interval}）: " days
                if ! [[ "$days" =~ ^[0-9]+$ ]] || [[ "$days" -lt 1 ]]; then
                    log_error "间隔必须是大于 0 的天数"
                    sleep 1
                    continue
                fi
                save_state "AUTO_UPGRADE_INTERVAL_DAYS" "$days"
                log_info "检查间隔已改为 ${days} 天"
                read -rp "按回车继续..." _
                ;;
            4)
                if [[ "$last_log" != "无" && -f "$last_log" ]]; then
                    less "$last_log" 2>/dev/null || cat "$last_log"
                else
                    log_info "还没有自动升级日志"
                    read -rp "按回车继续..." _
                fi
                ;;
            q|Q) return ;;
            *)
                log_error "无效选择"
                sleep 1
                ;;
        esac
    done
}

upgrade_job_is_alive() {
    local pid_file="$1"
    [[ -f "$pid_file" ]] || return 1
    local pid
    pid=$(cat "$pid_file" 2>/dev/null || true)
    [[ -n "$pid" ]] || return 1
    kill -0 "$pid" 2>/dev/null
}

upgrade_job_initial_feedback() {
    local component="$1" label="$2" log_file="$3" status_file="$4" pid_file="$5"
    local i=0
    # 等待 runner 写入 PID 与首行日志（最多 5 秒）
    while [[ $i -lt 10 ]]; do
        [[ -f "$pid_file" && -f "$log_file" ]] && break
        sleep 0.5
        i=$((i+1))
    done

    echo ""
    echo -e "${BLUE}================ ${label} 任务启动反馈 ================${NC}"
    if upgrade_job_is_alive "$pid_file"; then
        local pid
        pid=$(cat "$pid_file" 2>/dev/null || echo "?")
        echo -e "  运行状态: ${GREEN}RUNNING${NC} (PID=${pid})"
    elif [[ -f "$status_file" ]]; then
        echo "  运行状态: $(cat "$status_file")"
    else
        echo -e "  运行状态: ${YELLOW}尚未写入 PID/状态，可能仍在初始化${NC}"
    fi
    echo ""
    echo "  实时跟踪: tail -f ${log_file}"
    echo "  快速查询: cat ${status_file}"
    echo "  菜单跟踪: 「升级组件 → t 实时跟踪」（实时跟踪，Ctrl+C 仅退出查看）"
    echo ""
    echo -e "${BLUE}---------------- 当前日志（最后 20 行）----------------${NC}"
    if [[ -f "$log_file" ]]; then
        tail -n 20 "$log_file" 2>/dev/null || true
    else
        echo "  （日志尚未生成，稍候片刻可用上面的 tail 命令查看）"
    fi
    echo -e "${BLUE}-------------------------------------------------------${NC}"
}

tail_upgrade_log() {
    local status_dir="/var/log/xray-deploy"
    local latest_log component status_file pid_file

    if ! compgen -G "${status_dir}/upgrade-*.log" >/dev/null; then
        log_warn "暂无升级日志"
        return
    fi

    latest_log=$(find "$status_dir" -maxdepth 1 -type f -name 'upgrade-*.log' -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn \
        | awk 'NR == 1 { $1=""; sub(/^ /, ""); print }')
    component=$(basename "$latest_log" | sed -E 's/^upgrade-([^-]+)-.*\.log$/\1/')
    status_file="${status_dir}/upgrade-${component}.status"
    pid_file="${status_dir}/upgrade-${component}.pid"

    echo ""
    echo -e "${BLUE}================ 实时跟踪升级日志 ================${NC}"
    echo "  组件: ${component}"
    echo "  日志: ${latest_log}"
    [[ -f "$status_file" ]] && echo "  状态: $(cat "$status_file")"
    echo ""

    if upgrade_job_is_alive "$pid_file"; then
        local job_pid
        job_pid=$(cat "$pid_file" 2>/dev/null || true)
        echo -e "  ${GREEN}任务运行中${NC}，任务结束时自动返回（也可按 ${YELLOW}Ctrl+C${NC} 提前退出，不会终止后台任务）"
        echo ""
        sleep 1
        trap : INT
        # --pid 让 tail 在后台任务进程退出时自动结束，不用一直 Ctrl+C 等
        if [[ -n "$job_pid" ]] && kill -0 "$job_pid" 2>/dev/null; then
            tail --pid="$job_pid" -n 50 -f "$latest_log" || true
        else
            tail -n 50 -f "$latest_log" || true
        fi
        trap - INT
        echo ""
        if [[ -f "$status_file" ]]; then
            echo "  最新状态: $(cat "$status_file")"
        fi
    else
        echo -e "  ${YELLOW}任务已结束${NC}，显示最终日志（最后 80 行）"
        echo ""
        tail -n 80 "$latest_log" 2>/dev/null || true
    fi
    echo ""
}

show_upgrade_status() {
    local status_dir="/var/log/xray-deploy"
    local status_file latest_log

    echo ""
    echo -e "${BLUE}================ 最近升级状态 ================${NC}"

    if compgen -G "${status_dir}/upgrade-*.status" >/dev/null; then
        for status_file in "${status_dir}"/upgrade-*.status; do
            [[ -f "$status_file" ]] || continue
            echo "  $(basename "$status_file" .status): $(cat "$status_file")"
        done
    else
        echo "  暂无升级状态文件"
    fi

    latest_log=$(find "$status_dir" -maxdepth 1 -type f -name 'upgrade-*.log' -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn \
        | awk 'NR == 1 { $1=""; sub(/^ /, ""); print }')
    if [[ -n "$latest_log" ]]; then
        echo ""
        echo "  最新日志: ${latest_log}"
        echo "  查看命令: tail -n 80 ${latest_log}"
        echo ""
        tail -n 30 "$latest_log" 2>/dev/null || true
    fi
}

# 点分版本数值比较：$1 >= $2 返回 0（sort -V 语义）
# 例如 mainline 已装 1.31.1 与 stable 目标 1.30.4 比较 → 1.31.1 >= 1.30.4 为真
ver_ge() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n1)" == "$1" ]]
}

upgrade_status_label() {
    local current="$1" remote="$2"
    if [[ -z "$remote" ]]; then
        echo "远程未知"
    elif [[ -z "$current" ]]; then
        echo "未安装"
    elif ver_ge "$current" "$remote"; then
        if [[ "$current" == "$remote" ]]; then
            echo "已最新"
        else
            echo "无需升级"   # 已装版本高于通道目标（如 mainline 高于 stable），无可升级对象
        fi
    else
        echo "可升级"
    fi
}

upgrade_menu_line() {
    local idx="$1" label="$2" component="$3"
    local current remote status
    current=$(upgrade_command_version "$component")
    remote="${UPGRADE_REMOTE_VERSIONS[$component]:-}"
    status=$(upgrade_status_label "$current" "$remote")
    printf "  %s. %-11s 当前: %-10s 最新: %-10s [%s]\n" \
        "$idx" "$label" "${current:-未安装}" "${remote:-未知}" "$status"
}

do_upgrade_menu() {
    local _preset="${1:-}"
    while true; do
        clear
        echo ""
        echo -e "${BLUE}================ 升级组件 ================${NC}"
        # “最新”超过 2 分钟就重新查一次，否则升完回来还显示旧的最新
        # （当前版本每次都现读，只有最新是缓存的）
        if [[ $(( $(date +%s) - ${UPGRADE_REMOTE_VERSIONS_TS:-0} )) -ge 120 ]]; then
            echo "  正在查询远程版本（5s 超时）..."
            upgrade_collect_remote_versions
        fi
        upgrade_menu_line 1 "Nginx"      nginx
        upgrade_menu_line 2 "Xray"       xray
        upgrade_menu_line 3 "Sing-Box"   singbox
        upgrade_menu_line 4 "Hysteria2"  hysteria2
        upgrade_menu_line 5 "NaiveProxy" naive
        upgrade_menu_line 6 "mosdns-x"   mosdns
        _menu_print_row 2 "7. 全部升级（仅升级有更新的组件）" "l. 查看最近升级状态/日志" \
            "t. 实时跟踪最近一次升级（tail -f）" "a. 自动升级设置（每 N 天检查一次）" \
            "q. 返回上一级"
        echo ""
        echo "  升级会在 screen 或 nohup 后台运行，SSH 断开不影响任务。"
        echo ""

        local upgrade_choice component
        if [[ -n "$_preset" ]]; then
            upgrade_choice="$_preset"; _preset=""
        else
            read -rp "  请选择: " upgrade_choice || return
        fi
        echo ""

        case "$upgrade_choice" in
            1) component="nginx" ;;
            2) component="xray" ;;
            3) component="singbox" ;;
            4) component="hysteria2" ;;
            5) component="naive" ;;
            6) component="mosdns" ;;
            7) component="all" ;;
            l|L)
                show_upgrade_status
                read -rp "按回车继续..." _
                continue
                ;;
            t|T)
                tail_upgrade_log
                read -rp "按回车继续..." _
                continue
                ;;
            a|A)
                manage_auto_upgrade_menu
                continue
                ;;
            q|Q) return ;;
            *)
                log_error "无效选择"
                sleep 1
                continue
                ;;
        esac

        if [[ "$component" == "all" ]]; then
            local pending=() c cur rem
            for c in nginx xray singbox hysteria2 naive mosdns; do
                cur=$(upgrade_command_version "$c")
                rem="${UPGRADE_REMOTE_VERSIONS[$c]:-}"
                if [[ -n "$rem" && -n "$cur" ]] && ! ver_ge "$cur" "$rem"; then
                    pending+=("$c")
                fi
            done
            if [[ ${#pending[@]} -eq 0 ]]; then
                log_info "所有组件均已是最新版本"
                read -rp "按回车继续..." _
                continue
            fi
            # 按 7 本身就是确认，不再二次询问；只起一个后台任务跑 all，
            # all 内部会重新比对版本、按顺序逐个升、已是最新就跳过，
            # 与自动升级同一逻辑。
            log_info "开始升级: ${pending[*]}（后台运行）"
            start_upgrade_job all
            read -rp "按回车继续..." _
            continue
        fi

        local current remote
        current=$(upgrade_command_version "$component")
        remote="${UPGRADE_REMOTE_VERSIONS[$component]:-}"
        if [[ -n "$remote" && -n "$current" ]] && ver_ge "$current" "$remote"; then
            local force
            read -rp "  ${component} 已是可用的最新（当前 ${current} ≥ 最新 ${remote}），强制重装？[y/N]: " force
            if [[ "${force,,}" != "y" ]]; then
                read -rp "按回车继续..." _
                continue
            fi
        fi

        start_upgrade_job "$component"
        read -rp "按回车继续..." _
    done
}

# 单组件卸载：二次确认后复用 uninstall 模块的 cleanup_*（协议组件菜单与
# 维护→卸载子菜单共用同一入口，避免两处行为漂移）。
_cleanup_component_run() {
    load_module uninstall
    "$1"
}

do_cleanup_component() {
    local label="$1" func="$2" c
    read -rp "确认卸载/清理 ${label}？将删除其配置，确认继续吗？[y/N]: " c
    [[ "${c,,}" != "y" ]] && return 0
    run_menu_action "卸载 ${label}" _cleanup_component_run "$func"
    done_return
}

do_uninstall_menu() {
    while true; do
        clear
        echo ""
        echo -e "${BLUE}================ 清理 / 卸载 ================${NC}"
        _menu_print_row 2 "1. 清理 System 优化" "2. 清理 Unbound" "3. 清理 Nginx" \
            "4. 清理证书 / Cloudflare 配置" "5. 清理 Xray" "6. 清理 Sing-Box" \
            "7. 清理 Hysteria2" "8. 清理 NaiveProxy" "9. 清理 Cloudflare WARP" \
            "10. 清理全部" "11. 清理 CrowdSec" "12. 清理 nftables 防火墙" \
            "13. 清理 mosdns-x（DoH 后端，含 DoH 入口）" "q. 返回上一级"
        echo ""
        local cleanup_choice
        read -rp "  请选择: " cleanup_choice || return
        echo ""

        case "$cleanup_choice" in
            1) do_cleanup_component "System 优化" cleanup_system_module ;;
            2) do_cleanup_component "Unbound" cleanup_unbound_module ;;
            3) do_cleanup_component "Nginx" cleanup_nginx_module ;;
            4) do_cleanup_component "证书 / Cloudflare 配置" cleanup_cert_module ;;
            5) do_cleanup_component "Xray" cleanup_xray_module ;;
            6) do_cleanup_component "Sing-Box" cleanup_singbox_module ;;
            7) do_cleanup_component "Hysteria2" cleanup_hysteria2_module ;;
            8) do_cleanup_component "NaiveProxy" cleanup_naive_module ;;
            9) do_cleanup_component "Cloudflare WARP" cleanup_warp_module ;;
           10)
                local confirm_cleanup
                read -rp "这会删除本脚本生成的大部分服务、配置和证书，确认继续吗？[y/N]: " confirm_cleanup
                if [[ "${confirm_cleanup,,}" == "y" ]]; then
                    load_module uninstall
                    cleanup_all_modules
                    rm -f "$STATE_FILE"
                    init_state
                    done_return
                fi
                ;;
           11) do_cleanup_component "CrowdSec" cleanup_crowdsec_module ;;
           12) do_cleanup_component "nftables 防火墙" cleanup_firewall_module ;;
           13) do_cleanup_component "mosdns-x" cleanup_mosdns_module ;;
            q|Q) return ;;
            *)
                log_error "无效选择"
                sleep 1
                ;;
        esac
    done
}

do_cleanup() {
    load_module cleanup
    run_cleanup
    done_return
}

_full_install_abort() {
    log_error "$1，全流程中止（已完成的步骤保持原样，修好后可重跑一键安装或单项菜单）"
    if [[ "${KERNEL_UPGRADED:-0}" == "1" ]]; then
        log_warn "本次已安装新内核，尚未重启；请稍后手动 reboot 使新内核生效"
    fi
    return 1
}

run_full_install_flow() {
    log_step "开始全流程安装..."
    echo ""

    load_module system
    run_kernel_upgrade
    save_state "INST_KERNEL" "1"
    run_system_optimize
    save_system_optimization_state

    load_module unbound
    restore_domain_arrays
    UNBOUND_SERVICE_NAME=$(get_state "UNBOUND_SERVICE_NAME")
    run_unbound
    save_state "HW_DUAL_STACK"        "${HW_DUAL_STACK:-}"
    save_state "UNBOUND_SERVICE_NAME" "${UNBOUND_SERVICE_NAME:-}"
    save_state "INST_UNBOUND"         "1"

    load_os_info
    load_module nginx
    install_nginx
    create_nginx_dirs
    generate_fake_site "/var/www/trap" "trap" "trap"
    generate_cf_realip_conf
    generate_ssl_conf
    generate_upstreams_conf
    save_state "INST_NGINX" "1"

    load_module cert
    if ! run_cert; then
        _full_install_abort "证书/配置表流程未完成（INST_CERT 未写入）"
        return 1
    fi
    # 规则 1（2026-10-02）：原 4 行把 *_DOMAIN 原样写回 —— 派生值只能由「域名与证书 → 申请证书/配置表」
    # 的「配置域名表」/「刷新/修复域名协议分配」写（run_cert 内部步骤 7/8 已写过，这里纯冗余）。
    save_state "ALL_DOMAINS"    "${ALL_DOMAINS[*]:-}"
    save_state "CDN_DOMAINS"    "${CDN_DOMAINS[*]:-}"
    save_state "DIRECT_DOMAINS" "${DIRECT_DOMAINS[*]:-}"
    save_state "XHTTP_PATH"          "${XHTTP_PATH:-}"
    save_state "GRPC_SERVICE_NAME"   "${GRPC_SERVICE_NAME:-}"
    save_state "INST_CERT"           "1"



    restore_domain_arrays
    XHTTP_PATH=$(get_state "XHTTP_PATH")
    if [[ -z "${XHTTP_PATH}" ]]; then
        XHTTP_PATH="/$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        save_state "XHTTP_PATH" "${XHTTP_PATH}"
        log_info "生成 XHTTP_PATH: ${XHTTP_PATH}"
    else
        log_info "复用已有 XHTTP_PATH: ${XHTTP_PATH}"
    fi

    GRPC_SERVICE_NAME=$(get_state "GRPC_SERVICE_NAME")
    if [[ -z "${GRPC_SERVICE_NAME}" ]]; then
        GRPC_SERVICE_NAME="$(tr -d '-' < /proc/sys/kernel/random/uuid)"
        save_state "GRPC_SERVICE_NAME" "${GRPC_SERVICE_NAME}"
        log_info "生成 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    else
        log_info "复用已有 GRPC_SERVICE_NAME: ${GRPC_SERVICE_NAME}"
    fi

    load_module warp
    run_warp
    save_state "WGCF_PRIVATE_KEY"   "${WGCF_PRIVATE_KEY:-}"
    save_state "WGCF_PEER_PUBKEY"   "${WGCF_PEER_PUBKEY:-}"
    save_state "WGCF_ADDRESS"       "${WGCF_ADDRESS:-}"
    save_state "WGCF_ENDPOINT"      "${WGCF_ENDPOINT:-}"
    save_state "WGCF_ENDPOINT_HOST" "${WGCF_ENDPOINT_HOST:-}"
    save_state "WGCF_ENDPOINT_PORT" "${WGCF_ENDPOINT_PORT:-}"
    save_state "INST_WARP"          "1"
    save_state "CONF_WARP"          "1"

    load_module xray
    install_xray
    save_state "INST_XRAY" "1"

    XRAY_PADDING=$(get_state "XRAY_PADDING" "128-2048")
    XHTTP_PATH=$(get_state "XHTTP_PATH")
    if [[ -n "${XHTTP_PATH}" ]]; then
        log_info "复用已有 XHTTP_PATH: ${XHTTP_PATH}"
    fi
    generate_xray_params
    # 规则 3 冲突（两 Reality 槽同域名）→ 中止全流程，不写 config.json
    if ! collect_reality_params; then
        _full_install_abort "Reality 伪装参数未就绪（见上方冲突说明）"
        return 1
    fi
    generate_xray_config
    start_xray
    save_state "XRAY_UUID"            "${XRAY_UUID:-}"
    save_state "XRAY_PUBLIC_KEY"      "${XRAY_PUBLIC_KEY:-}"
    save_state "XRAY_PRIVATE_KEY"     "${XRAY_PRIVATE_KEY:-}"
    save_state "XHTTP_REALITY_PUBLIC_KEY"  "${XHTTP_REALITY_PUBLIC_KEY:-}"
    save_state "XHTTP_REALITY_PRIVATE_KEY" "${XHTTP_REALITY_PRIVATE_KEY:-}"
    save_state "XHTTP_PATH"           "${XHTTP_PATH:-}"
    save_state "GRPC_SERVICE_NAME"    "${GRPC_SERVICE_NAME:-}"
    save_state "REALITY_DEST"         "${REALITY_DEST:-}"
    save_state "REALITY_SNI"          "${REALITY_SERVER_NAMES[0]:-}"
    save_state "XHTTP_REALITY_SNI"    "${XHTTP_REALITY_SNI:-}"
    # 规则 1：XHTTP_REALITY_DOMAIN 冗余写已删
    save_state "REALITY_SERVER_NAMES" "${REALITY_SERVER_NAMES[*]:-}"
    save_state "REALITY_SHORT_IDS" "${REALITY_SHORT_IDS[*]:-}"
    save_state "REALITY_SHORT_ID"     "${REALITY_SHORT_IDS[0]:-}"
    save_state "REALITY_SPIDER_X"     "${REALITY_SPIDER_X:-}"
    save_state "CONF_XRAY"            "1"

    # nginx 在 xray 之后生成，确保 REALITY_SERVER_NAMES 已保存
    load_module nginx
    create_nginx_dirs
    generate_fake_site "/var/www/trap" "trap" "trap"
    generate_cf_realip_conf
    generate_ssl_conf
    generate_upstreams_conf
    generate_trap_cert
    rm -f /etc/nginx/conf.d/fallback.conf  # 旧版残留清理：fallbacks 已删，8350 不再生成
    generate_servers_conf
    # 须在 generate_nginx_conf 之前：SNI map 由后者生成。
    # declare -F 门控：install.sh 与 modules/nginx.sh 版本错位时（如 bash <(curl ...)
    # 拉到了新 install.sh 但缓存里仍是旧 nginx.sh），旧模块没这个函数，裸调会
    # "command not found" —— 结果只是静默少了个 DoH 入口，排查时毫无线索。
    if declare -F ensure_doh_conf >/dev/null; then
        ensure_doh_conf
    else
        log_warn "modules/nginx.sh 版本过旧（无 ensure_doh_conf），本次已跳过 DoH 入口"
        log_warn "  模块与 install.sh 需同版本；用仓库里的 ./install.sh 或等模块同步后再重配"
    fi
    generate_nginx_conf
    reload_nginx
    install_cf_ip_updater
    setup_cf_ip_updater
    run_cf_ip_updater
    save_state "CONF_NGINX" "1"

    load_module singbox
    install_singbox
    save_state "INST_SINGBOX" "1"

    restore_domain_arrays
    ANYTLS_DOMAIN=$(get_state "ANYTLS_DOMAIN")
    # shellcheck disable=SC2034
    HYSTERIA2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")
    NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")
    generate_singbox_params
    collect_singbox_params
    generate_singbox_config
    start_singbox
    save_state "SINGBOX_PASSWORD" "${SINGBOX_PASSWORD:-}"
    # 规则 1：此处原有 save_state "ANYTLS_DOMAIN" —— 原样写回派生值，删除
    save_state "CONF_SINGBOX"     "1"

    sync_refresh_nginx_routes "Sing-Box"

    load_module hysteria2
    if run_hysteria2; then
        save_state "INST_HYSTERIA2" "1"
        save_state "CONF_HYSTERIA2" "1"
    else
        log_error "Hysteria2 安装/配置失败，全流程继续其余步骤"
    fi

    load_module mosdns
    if mosdns_installed; then
        log_info "mosdns-x 已安装，跳过（配置保持原样）"
        save_state "INST_MOSDNS" "1"
    elif run_mosdns; then
        save_state "INST_MOSDNS" "1"
    elif mosdns_installed; then
        save_state "INST_MOSDNS" "1"
        log_warn "mosdns-x 已安装，但自检或 DoH 入口未完成，请到「协议服务 → mosdns-x」补配"
    else
        log_error "mosdns-x 安装失败，全流程继续其余步骤（未记为已安装）"
    fi

    local _naive_dom
    _naive_dom=$(get_state "NAIVE_DOMAIN" "")
    if [[ -n "$_naive_dom" ]]; then
        log_warn "NaiveProxy 已分配域名 ${_naive_dom}，但需编译 Caddy，未纳入一键安装；该域的 Naive 暂不可用，需要时走「协议服务 → NaiveProxy → 安装」"
    else
        log_info "NaiveProxy 需编译 Caddy，未纳入一键安装；需要时走「协议服务 → NaiveProxy → 安装」"
    fi

    # SELinux 策略收尾：nginx 及全部服务配置已完成，重新发现 nginx 端口并补全标签。
    # 只做策略准备，不切换 Enforcing（Enforcing 只能在全部配置完成后由用户通过「系统准备 → SELinux 管理」手动开）。
    load_module system >/dev/null 2>&1 || true
    declare -F setup_selinux_policy >/dev/null 2>&1 && setup_selinux_policy || true

    log_info "全流程安装完成"

    if [[ "${KERNEL_UPGRADED:-0}" == "1" ]]; then
        local _ans=""
        read -rp "新内核已安装，是否现在重启以启用新内核？[y/N]: " _ans || _ans=""
        if [[ "${_ans,,}" == "y" ]]; then
            log_warn "正在重启系统..."
            reboot
        else
            log_info "已跳过重启，请稍后手动执行 reboot 使新内核生效"
        fi
    fi
}

do_full_install() {
    local FULL_INSTALL=1
    run_full_install_flow
    done_return
}

# ── 重新配置（先清理配置再重新生成）─────────────────────
do_reconf_nginx() {
	read -rp "将清理 Nginx 配置并重新生成，确认继续吗？[y/N]: " c
	[[ "${c,,}" != "y" ]] && return

	load_module uninstall

	log_step "清理 Nginx 配置文件..."
	rm -f /etc/nginx/cloudflare_real_ip.conf
	rm -f /etc/nginx/conf.d/00-upstreams.conf
	rm -f /etc/nginx/conf.d/fallback.conf
	rm -f /etc/nginx/conf.d/servers.conf
	rm -f /etc/nginx/nginx.conf

	save_state "CONF_NGINX" "0"
	log_info "Nginx 配置清理完成，开始重新生成..."

	do_conf_nginx

	# ── 端口一致性检查：nginx 期望的内部端口 vs xray/singbox 实际配置 ──
	local mismatch=0
	# xray xhttp 应监听 8300
	if [[ -f /usr/local/etc/xray/config.json ]]; then
		if ! grep -q '"port":\s*8300' /usr/local/etc/xray/config.json && \
		   ! grep -q '"port": 8300'   /usr/local/etc/xray/config.json; then
			log_warn "检测到端口不一致：Xray config.json 中未找到 xhttp inbound 端口 8300"
			mismatch=1
		fi
		if ! grep -q '"port":\s*8310' /usr/local/etc/xray/config.json && \
		   ! grep -q '"port": 8310'   /usr/local/etc/xray/config.json; then
			log_warn "检测到端口不一致：Xray config.json 中未找到 gRPC inbound 端口 8310"
			mismatch=1
		fi
		if ! grep -q '"port":\s*8320' /usr/local/etc/xray/config.json && \
		   ! grep -q '"port": 8320'   /usr/local/etc/xray/config.json; then
			log_warn "检测到端口不一致：Xray config.json 中未找到 Reality inbound 端口 8320"
			mismatch=1
		fi
		if ! grep -q '"port":\s*8325' /usr/local/etc/xray/config.json && \
		   ! grep -q '"port": 8325'   /usr/local/etc/xray/config.json; then
			log_warn "检测到端口不一致：Xray config.json 中未找到 XHTTP-Reality inbound 端口 8325"
			mismatch=1
		fi
	fi
	# singbox anytls 应监听 8330
	if [[ -f /etc/sing-box/config.json ]]; then
		if ! grep -q '"listen_port":\s*8330' /etc/sing-box/config.json && \
		   ! grep -q '"listen_port": 8330'   /etc/sing-box/config.json; then
			log_warn "检测到端口不一致：sing-box config.json 中未找到 AnyTLS inbound 端口 8330"
			mismatch=1
		fi
	fi
	if [[ "$mismatch" -eq 1 ]]; then
		log_warn "━━━ 内部端口不一致，Nginx 无法正确转发请求 ━━━"
		log_warn "需要重新配置 Xray / Sing-Box 以对齐端口，否则相关协议无法工作"
		log_warn "请依次执行："
		log_warn "  「协议服务 → Xray → 重新配置」"
		log_warn "  「协议服务 → Sing-Box → 重新配置」（如已安装）"
		done_return
	fi
}

do_reconf_xray() {
	read -rp "将清理 Xray 配置并重新生成，确认继续吗？[y/N]: " c
	[[ "${c,,}" != "y" ]] && return

	load_module uninstall

	log_step "清理 Xray 配置文件..."
	rm -f /usr/local/etc/xray/config.json

	save_state "XRAY_UUID"            ""
	save_state "XRAY_PUBLIC_KEY"      ""
	save_state "XRAY_PRIVATE_KEY"     ""
	save_state "XHTTP_REALITY_PUBLIC_KEY"  ""
	save_state "XHTTP_REALITY_PRIVATE_KEY" ""
	save_state "REALITY_DEST"         ""
	save_state "REALITY_SNI"          ""
	save_state "XHTTP_REALITY_SNI"    ""
	# 规则 1：此处原有 save_state "XHTTP_REALITY_DOMAIN" "" —— Xray 重新配置不得清空表里分配的域名
	save_state "REALITY_SERVER_NAMES" ""
	save_state "REALITY_SHORT_ID"     ""
	save_state "REALITY_SHORT_IDS"    ""
	save_state "REALITY_SPIDER_X"     ""
	save_state "CONF_XRAY" "0"
	log_info "Xray 配置清理完成，开始重新生成..."

	rm -f "${LOCAL_MODULES_DIR}/xray.sh"
	rm -f "${LOCAL_MODULES_DIR}/uninstall.sh"

	do_conf_xray
}

do_reconf_singbox() {
	read -rp "将清理 Sing-Box 配置并重新生成，确认继续吗？[y/N]: " c
	[[ "${c,,}" != "y" ]] && return

	load_module uninstall

	log_step "清理 Sing-Box 配置文件..."
	rm -f /etc/sing-box/config.json
	save_state "SINGBOX_PASSWORD" ""

	save_state "CONF_SINGBOX" "0"
	log_info "Sing-Box 配置清理完成，开始重新生成..."

	do_conf_singbox
}

do_selinux_mgmt() {
    clear
    echo ""
    echo -e "${BLUE}================ SELinux 管理 ================${NC}"
    echo ""

    if ! command -v getenforce >/dev/null 2>&1; then
        log_info "当前系统未安装 SELinux，无需管理"
        echo ""
        read -rp "按回车返回主菜单..." _
        return
    fi

    local status
    status=$(getenforce 2>/dev/null || echo "Unknown")
    echo "  当前 SELinux 状态: ${status}"

    local ports_ok=true
    if command -v semanage >/dev/null 2>&1; then
        local existing
        existing=$(semanage port -l 2>/dev/null | grep '^http_port_t' || true)
        # 端口来自自动发现（与 setup_selinux_policy 同源），不再写死
        load_module system >/dev/null 2>&1 || true
        local ports=()
        if declare -F get_nginx_listen_ports >/dev/null 2>&1; then
            while IFS= read -r _mgmt_port; do
                [[ -n "$_mgmt_port" ]] && ports+=("$_mgmt_port")
            done < <(get_nginx_listen_ports)
        fi
        if [[ ${#ports[@]} -eq 0 ]]; then
            ports=(8380 8390 8400 8360 8320 8330)
        fi
        for port in "${ports[@]}"; do
            if ! echo "$existing" | grep -qw "\\b${port}\\b"; then
                echo "  ! 端口 ${port}/tcp 缺少 http_port_t 标签"
                ports_ok=false
            fi
        done
        $ports_ok && echo "  端口标签: 已全部配置"
    else
        echo "  ! semanage 不可用，无法检查端口标签"
        ports_ok=false
    fi

    local bool_ok=true
    if command -v getsebool >/dev/null 2>&1; then
        local hcc
        hcc=$(getsebool httpd_can_network_connect 2>/dev/null | awk '{print $NF}')
        if [[ "$hcc" != "on" ]]; then
            echo "  ! httpd_can_network_connect = ${hcc:-unknown}"
            bool_ok=false
        else
            echo "  httpd_can_network_connect: on"
        fi
    fi

    echo ""

    case "$status" in
        Enforcing)
            echo "  1. 切换到 Permissive 模式"
            echo -e "  ${WHITE}q. 返回上一级${NC}"
            echo ""
            read -rp "  请选择 [1/q]: " mgmt_choice || return
            case "${mgmt_choice:-}" in
                1)
                    if setenforce 0 2>/dev/null; then
                        log_info "已切换到 Permissive 模式"
                    else
                        log_error "切换失败"
                    fi
                    ;;
            esac
            ;;
        Permissive)
            if $ports_ok && $bool_ok; then
                echo "  1. 切换到 Enforcing 模式（策略已就绪）"
                echo -e "  ${WHITE}q. 返回上一级${NC}"
                echo ""
                read -rp "  请选择 [1/q]: " mgmt_choice || return
                case "${mgmt_choice:-}" in
                    1)
                        if setenforce 1 2>/dev/null; then
                            log_info "已切换到 Enforcing 模式"
                        else
                            log_error "切换失败"
                        fi
                        ;;
                esac
            else
                echo "  1. 切换到 Enforcing 模式（策略不完整，不建议）"
                echo "  2. 先修复缺失的 SELinux 策略再切换"
                echo -e "  ${WHITE}q. 返回上一级${NC}"
                echo ""
                read -rp "  请选择: " mgmt_choice || return
                case "${mgmt_choice:-}" in
                    1)
                        log_warn "端口标签或布尔值不完整，强制切换 Enforcing 可能导致服务异常"
                        read -rp "确认切换？[y/N]: " c
                        if [[ "${c,,}" == "y" ]]; then
                            if setenforce 1 2>/dev/null; then
                                log_info "已切换到 Enforcing 模式"
                            else
                                log_error "切换失败"
                            fi
                        fi
                        ;;
                    2)
                        load_module system
                        setup_selinux_policy
                        log_info "策略修复完成，请重新选择切换"
                        sleep 1
                        do_selinux_mgmt
                        return
                        ;;
                esac
            fi
            ;;
        Disabled)
            log_info "SELinux 已完全禁用，无需管理"
            ;;
    esac

    echo ""
    read -rp "按回车继续..." _
    return
}

do_reinstall_all() {
    read -rp "这会先清理全部，再重新执行完整安装流程，确认继续吗？[y/N]: " reinstall_all
    if [[ "${reinstall_all,,}" != "y" ]]; then
        return
    fi

    load_module uninstall
    cleanup_all_modules
    rm -f "$STATE_FILE"
    init_state
    local FULL_INSTALL=1
    run_full_install_flow
    done_return
}

# ── 菜单（分类子菜单）──────────────────────────────────────
# 动作函数均为既有 do_*，本段只做显示与分发；动作完成后回到所在子菜单，
# q 返回上一级。旧平铺菜单的编号/字母快捷键已一次性切换、不保留别名。

_menu_header() {
    clear
    echo ""
    echo -e "${BLUE}================ $1 ================${NC}"
    echo ""
}

_menu_invalid() {
    log_error "无效选择"
    sleep 1
}

# ── 菜单定义（单一数据源）────────────────────────────────────
# 每项格式：显示名|动作名|函数|完成后暂停(1/空)
# 主菜单展开、子菜单展示、N.M 直达分发都读这份，避免名称/编号漂移。
MENU_CAT_1_TITLE="系统准备"
MENU_ITEMS_1=(
    "内核升级|内核升级|do_upgrade_kernel|"
    "系统优化|系统优化|do_optimize_system|"
    "Unbound|安装 Unbound|do_inst_unbound|"
    "WARP 凭证|配置 WARP|do_warp|"
    "SELinux 管理|SELinux 管理|do_selinux_mgmt|"
)
MENU_CAT_2_TITLE="域名与证书"
MENU_ITEMS_2=(
    "申请证书/配置表|申请证书|do_inst_cert|"
    "域名分配与到期|域名分配与证书到期|show_domain_allocation|1"
)
MENU_CAT_3_TITLE="协议服务"
MENU_ITEMS_3=(
    "Nginx|Nginx|menu_component_nginx|"
    "Xray|Xray|menu_component_xray|"
    "Sing-Box|Sing-Box|menu_component_singbox|"
    "Hysteria2|Hysteria2|menu_component_hysteria2|"
    "NaiveProxy|NaiveProxy|menu_component_naive|"
    "mosdns-x|mosdns-x|menu_component_mosdns|"
    "链式代理|链式代理|do_chain_menu|"
)
MENU_CAT_4_TITLE="升级组件"
MENU_ITEMS_4=(
    "单个组件升级|升级组件|do_upgrade_menu|"
    "全部升级|全部升级|do_upgrade_menu:7|"
    "升级日志|升级日志|do_upgrade_menu:l|"
    "实时跟踪|实时跟踪|do_upgrade_menu:t|"
    "自动升级设置|自动升级设置|do_upgrade_menu:a|"
)
MENU_CAT_5_TITLE="客户端订阅"
MENU_ITEMS_5=(
    "生成客户端链接|生成客户端链接|do_client|"
    "重置全部凭据|重置所有节点凭据并生成新订阅|do_reset_client_credentials|"
)
MENU_CAT_6_TITLE="安全加固"
MENU_ITEMS_6=(
    "SSH 检查/加固|SSH 登录安全检查/加固|do_security_ssh|"
    "SSH 公钥管理|SSH 公钥管理|do_security_keys|"
    "nftables 防火墙|nftables 防火墙安装/配置|do_firewall_nftables|"
    "CrowdSec 安装/配置|CrowdSec 安装/配置|do_crowdsec_install_config|"
    "CrowdSec 更新|CrowdSec 更新|do_crowdsec_update|"
)
MENU_CAT_7_TITLE="状态与诊断"
MENU_ITEMS_7=(
    "当前状态|查看状态|show_status|1"
    "配置健康检查|配置健康检查|do_preflight_report|"
)
MENU_CAT_8_TITLE="维护"
MENU_ITEMS_8=(
    "同步模块|同步模块|do_sync_modules|"
    "系统清理|系统清理|do_cleanup|"
    "卸载/清理|卸载/清理|do_uninstall_menu|"
    "全部重装|全部重装|do_reinstall_all|"
)

# 东亚宽度（中文按 2 计，与 render_table 同算法）
_menu_disp_width() {
    python3 -c 'import sys,unicodedata; print(sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in sys.argv[1]))' "$1"
}

# 执行一个菜单项：动作类经 run_menu_action；组件菜单/升级菜单直接进入
_menu_run_item() {
    local entry="$1" name label func pause
    IFS='|' read -r name label func pause <<< "$entry"
    case "$func" in
        menu_component_*) "$func" ;;
        do_upgrade_menu)
            run_menu_action "升级组件" do_upgrade_menu ;;
        do_upgrade_menu:*)
            run_menu_action "$label" do_upgrade_menu "${func#do_upgrade_menu:}" ;;
        *)
            run_menu_action "$label" "$func"
            if [[ -n "$pause" ]]; then read -rp "按回车继续..." _; fi
            ;;
    esac
    return 0
}

# 子菜单选项一行 3 个（与主菜单展开一致），参数为已带编号的标签
_menu_print_row() {
    local cols="$1"; shift
    local -a labels=("$@")
    local width=26; (( cols == 2 )) && width=38
    local i label w pad line="" col=0
    for i in "${!labels[@]}"; do
        label="${labels[$i]}"
        w=$(_menu_disp_width "$label")
        pad=$((width - w)); (( pad < 2 )) && pad=2
        if (( col == cols - 1 )); then
            line+="    ${WHITE}${label}${NC}"
            echo -e "$line"; echo ""; echo ""; line=""; col=0
        else
            line+="    ${WHITE}${label}${NC}$(printf '%*s' "$pad" '')"
            col=$((col+1))
        fi
    done
    if [[ -n "$line" ]]; then echo -e "$line"; echo ""; echo ""; fi
    return 0
}

# 通用分类子菜单
menu_category() {
    local cat="$1"
    local title_var="MENU_CAT_${cat}_TITLE" items_var="MENU_ITEMS_${cat}"
    local -n _items="$items_var"
    while true; do
        _menu_header "${!title_var}"
        local i entry name
        local -a _labels=()
        for i in "${!_items[@]}"; do
            entry="${_items[$i]}"; name="${entry%%|*}"
            _labels+=("$((i+1)). ${name}")
        done
        _labels+=("q. 返回主菜单")
        _menu_print_row 3 "${_labels[@]}"
        echo ""
        local choice
        read -rp "  请选择: " choice || return
        echo ""
        if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
            return
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#_items[@]} )); then
            _menu_run_item "${_items[$((choice-1))]}"
        else
            _menu_invalid
        fi
    done
}

menu_system()      { menu_category 1; }
menu_domain()      { menu_category 2; }
menu_protocol()    { menu_category 3; }
menu_client()      { menu_category 5; }
menu_security()    { menu_category 6; }
menu_status()      { menu_category 7; }
menu_maintenance() { menu_category 8; }

# 协议组件操作菜单：1 安装 / 2 配置 / 3 重新配置 / [额外项] / 卸载。
# mosdns-x 安装已含配置，无配置/重新配置，编号为 1 安装 / 2 卸载（不对齐占位）。
menu_component() {
    local title="$1" inst="$2" conf="$3" reconf="$4" cleanup="$5"
    local extra_label="${6:-}" extra_func="${7:-}"
    while true; do
        _menu_header "协议服务 → ${title}"
        local -a _labels=()
        if [[ -z "$conf" ]]; then
            _labels=("1. 安装 ${title}（已含配置）" "2. 卸载 ${title}")
        else
            _labels=("1. 安装 ${title}" "2. 配置 ${title}" "3. 重新配置 ${title}（先清理再生成）")
            if [[ -n "$extra_func" ]]; then
                _labels+=("4. ${extra_label}" "5. 卸载 ${title}")
            else
                _labels+=("4. 卸载 ${title}")
            fi
        fi
        _labels+=("q. 返回协议服务")
        _menu_print_row 3 "${_labels[@]}"
        echo ""
        local choice
        read -rp "  请选择: " choice || return
        echo ""
        case "$choice" in
            1) run_menu_action "安装 ${title}" "$inst" ;;
            2)
                if [[ -z "$conf" ]]; then
                    do_cleanup_component "$title" "$cleanup"
                else
                    run_menu_action "配置 ${title}" "$conf"
                fi
                ;;
            3)
                if [[ -n "$reconf" ]]; then
                    run_menu_action "重新配置 ${title}" "$reconf"
                else
                    _menu_invalid
                fi
                ;;
            4)
                if [[ -n "$extra_func" ]]; then
                    run_menu_action "$extra_label" "$extra_func"
                    done_return
                elif [[ -n "$conf" ]]; then
                    do_cleanup_component "$title" "$cleanup"
                else
                    _menu_invalid
                fi
                ;;
            5)
                if [[ -n "$extra_func" ]]; then
                    do_cleanup_component "$title" "$cleanup"
                else
                    _menu_invalid
                fi
                ;;
            q|Q) return ;;
            *) _menu_invalid ;;
        esac
    done
}

menu_component_nginx()     { menu_component "Nginx" do_inst_nginx do_conf_nginx do_reconf_nginx cleanup_nginx_module; }
menu_component_xray()      { menu_component "Xray" do_inst_xray do_conf_xray do_reconf_xray cleanup_xray_module; }
menu_component_singbox()   { menu_component "Sing-Box" do_inst_singbox do_conf_singbox do_reconf_singbox cleanup_singbox_module; }
menu_component_hysteria2() { menu_component "Hysteria2" do_inst_hysteria2 do_conf_hysteria2 do_reconf_hysteria2 cleanup_hysteria2_module "设置 Hysteria2 资源限制（CPU/内存）" do_set_hysteria2_limits; }
menu_component_naive()     { menu_component "NaiveProxy" do_inst_naive do_conf_naive do_reconf_naive cleanup_naive_module; }
menu_component_mosdns()    { menu_component "mosdns-x" do_inst_mosdns "" "" cleanup_mosdns_module; }

# 主菜单展开二级项：每行 3 个，列宽按东亚宽度对齐
_menu_print_expanded() {
    local cat entry name label i col=0 line="" w pad
    for cat in 1 2 3 4 5 6 7 8; do
        local title_var="MENU_CAT_${cat}_TITLE" items_var="MENU_ITEMS_${cat}"
        local -n _items="$items_var"
        if [[ "$cat" == "3" ]]; then
            echo -e "  ${YELLOW}3  ${!title_var}${NC} ${WHITE}（选组件后再选 安装/配置/重新配置/卸载）${NC}"
        else
            echo -e "  ${YELLOW}${cat}  ${!title_var}${NC}"
        fi
        line=""; col=0
        for i in "${!_items[@]}"; do
            entry="${_items[$i]}"; name="${entry%%|*}"
            label="$((i+1)) ${name}"  # 子项显示本分类内编号；输入仍支持 N.M 直达
            if (( col == 2 )); then
                line+="    ${WHITE}${label}${NC}"
                echo -e "$line"; line=""; col=0
            else
                w=$(_menu_disp_width "$label")
                pad=$(( 24 - w )); (( pad < 2 )) && pad=2
                line+="    ${WHITE}${label}${NC}$(printf '%*s' "$pad" '')"
                col=$((col+1))
            fi
        done
        if [[ -n "$line" ]]; then echo -e "$line"; fi
        echo ""
    done
    return 0
}

# N.M 直达：执行后进入该分类子菜单（3.M 进组件菜单、4.M 进升级菜单后回主菜单）
_menu_direct() {
    local cat="$1" idx="$2"
    local items_var="MENU_ITEMS_${cat}"
    local -n _items="$items_var"
    if (( idx < 1 || idx > ${#_items[@]} )); then
        _menu_invalid; return
    fi
    _menu_run_item "${_items[$((idx-1))]}"
    case "$cat" in
        3|4) ;;
        *) menu_category "$cat" ;;
    esac
}

# ── 主循环 ─────────────────────────────────────────────────
main_menu_loop() {
    while true; do
        clear
        echo ""
        echo -e "${BLUE}==========================================${NC}"
        echo -e "${BLUE}   Xray + Nginx + Sing-Box 部署工具${NC}"
        echo -e "${BLUE}   GitHub: cctvhd/xray-nginx-deploy${NC}"
        echo -e "${BLUE}==========================================${NC}"
        echo ""
        show_status summary
        echo ""
        echo -e "  ${YELLOW}0  一键安装（全流程）${NC}"
        _menu_print_expanded
        echo -e "  ${WHITE}s  刷新模块缓存${NC}"
        echo -e "  ${WHITE}q  退出${NC}"
        echo -e "  ${WHITE}再次运行: bash <(curl -fsSL ${BASE_URL}/install.sh)${NC}"
        echo ""
        local choice
        read -rp "  请选择（输入 1 进分类，输入 5.1 直达）: " choice || break
        echo ""

        case "$choice" in
            0) run_menu_action "一键安装" do_full_install ;;
            1) menu_system ;;
            2) menu_domain ;;
            3) menu_protocol ;;
            4) run_menu_action "升级组件" do_upgrade_menu ;;
            5) menu_client ;;
            6) menu_security ;;
            7) menu_status ;;
            8) menu_maintenance ;;
            s|S) run_menu_action "刷新模块缓存" do_sync_modules ;;
            q|Q) exit 0 ;;
            *)
                if [[ "$choice" =~ ^[1-8]\.[0-9]+$ ]]; then
                    _menu_direct "${choice%%.*}" "${choice##*.}"
                else
                    _menu_invalid
                fi
                ;;
        esac
    done
}

if [[ "${1:-}" == "--auto-upgrade" ]]; then
    check_root
    init_state
    _clear_module_cache_if_remote
    auto_upgrade_run
    exit $?
fi

if [[ "${1:-}" == "--upgrade-component" ]]; then
    check_root
    acquire_upgrade_lock
    init_state
    _clear_module_cache_if_remote
    run_upgrade_component "${2:-}"
    exit 0
fi

check_root
acquire_lock
init_state
_clear_module_cache_if_remote
main_menu_loop
