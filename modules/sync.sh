#!/usr/bin/env bash
# ============================================================
# modules/sync.sh
# 关联参数同步模块：二次配置时恢复 state，并按需刷新相关服务配置
# ============================================================

sync_restore_domain_arrays() {
    # 优先使用 install.sh 中更新的 load_domain_state
    if command -v load_domain_state &>/dev/null; then
        load_domain_state
    else
        local all_str cdn_str direct_str
        all_str=$(get_state "ALL_DOMAINS")
        cdn_str=$(get_state "CDN_DOMAINS")
        direct_str=$(get_state "DIRECT_DOMAINS")

        ALL_DOMAINS=()
        CDN_DOMAINS=()
        DIRECT_DOMAINS=()

        if [[ -n "$all_str" ]]; then
            read -ra ALL_DOMAINS <<< "$all_str"
        fi
        if [[ -n "$cdn_str" ]]; then
            read -ra CDN_DOMAINS <<< "$cdn_str"
        fi
        if [[ -n "$direct_str" ]]; then
            read -ra DIRECT_DOMAINS <<< "$direct_str"
        fi

        XHTTP_DOMAIN=$(get_state "XHTTP_DOMAIN")
        GRPC_DOMAIN=$(get_state "GRPC_DOMAIN")
        REALITY_DOMAIN=$(get_state "REALITY_DOMAIN")
        ANYTLS_DOMAIN=$(get_state "ANYTLS_DOMAIN")
        NAIVE_DOMAIN=$(get_state "NAIVE_DOMAIN")
        HYSTERIA2_DOMAIN=$(get_state "HYSTERIA2_DOMAIN")
        XHTTP_PATH=$(get_state "XHTTP_PATH")
        XHTTP_REALITY_SNI=$(get_state "XHTTP_REALITY_SNI")
        XHTTP_REALITY_DOMAIN=$(get_state "XHTTP_REALITY_DOMAIN")
    fi

    local sn_str
    sn_str=$(get_state "REALITY_SERVER_NAMES")
    REALITY_SERVER_NAMES=()
    if [[ -n "$sn_str" ]]; then
        read -ra REALITY_SERVER_NAMES <<< "$sn_str"
    fi
}

sync_hydrate_client_state() {
    local xray_config="/usr/local/etc/xray/config.json"
    local sb_config="/etc/sing-box/config.json"

    if [[ -f "$xray_config" ]]; then
        local xray_kv
        xray_kv=$(python3 - "$xray_config" <<'PY' 2>/dev/null || true
import json, sys
path = sys.argv[1]
with open(path) as f:
    c = json.load(f)

def emit(k, v):
    if v is not None and v != "":
        print(f"{k}={v}")

for inbound in c.get("inbounds", []):
    protocol = inbound.get("protocol")
    stream = inbound.get("streamSettings", {})
    network = stream.get("network")
    settings = inbound.get("settings", {})
    clients = settings.get("clients") or []
    if protocol == "vless" and clients:
        emit("XRAY_UUID", clients[0].get("id"))
        break

for inbound in c.get("inbounds", []):
    stream = inbound.get("streamSettings", {})
    if stream.get("network") == "xhttp":
        xs = stream.get("xhttpSettings", {})
        extra = xs.get("extra", {})
        emit("XHTTP_PATH", xs.get("path"))
        emit("XHTTP_PADDING", extra.get("xPaddingBytes"))
        break

for inbound in c.get("inbounds", []):
    stream = inbound.get("streamSettings", {})
    if inbound.get("tag") == "reality-direct" and stream.get("security") == "reality":
        rs = stream.get("realitySettings", {})
        names = rs.get("serverNames") or []
        short_ids = rs.get("shortIds") or []
        emit("REALITY_DEST", rs.get("dest"))
        emit("REALITY_SNI", names[0] if names else "")
        emit("REALITY_SERVER_NAMES", " ".join(names))
        emit("REALITY_SHORT_ID", next((sid for sid in short_ids if sid), short_ids[0] if short_ids else ""))
        emit("REALITY_SPIDER_X", rs.get("spiderX"))
        break
PY
)
        # 防护：vless 槽自建（REALITY_SNI_MODE=self）时，reality-direct 的
        # realitySettings 是自建态（dest=127.0.0.1:8321、serverNames=[自建域]），
        # 照常回填会把 REALITY_DEST / REALITY_SNI / REALITY_SERVER_NAMES 污染成
        # 自建值。这三个键是「借公共大站 SNI」的伪装参数，自建期间应**保留上次
        # 的公共值**作回滚态（apply_reality_sni_switch 切回公共时复用）；且自建
        # 生成器不读它们（自建分支固定 dest→8321、serverNames=[REALITY_DOMAIN]，
        # 见 generate_xray_config），跳过回填不影响自建产物。故 self 下这三个键
        # 一概不回填。REALITY_SHORT_ID / REALITY_SPIDER_X 与 SNI 来源无关，照常。
        # 防护二：借公共模式下 realitySettings.dest 是 dokodemo 自己的回环
        # 监听地址（127.0.0.1:4431），从来不表示「借用的站点」。照常回填会把
        # state 里选好的「站点:443」覆盖成回环值，下一轮复用判据判不可用、
        # 被迫重选借用站点。故回环 dest 一概不回填（与生成器兜底的回环定义
        # 一致：127.0.0.1 与 localhost 都算）。state 里若已是历史污染的回环
        # 值，修复后第一轮仍会重选一次，之后保留值才开始复用。
        # 注：回填的 REALITY_SERVER_NAMES 是 reality-direct 实际生效的列表，
        # 生成器已剔除 xhttp 槽占用的 SNI（8320 不该接管 8325 的 SNI），故它
        # 比选站时的原始池少那个名字；这是生效语义，不是累进损耗。
        local _snimode; _snimode=$(get_state "REALITY_SNI_MODE" "")
        while IFS='=' read -r key value; do
            [[ -n "${key:-}" ]] || continue
            if [[ "$_snimode" == "self" ]]; then
                case "$key" in REALITY_DEST|REALITY_SNI|REALITY_SERVER_NAMES) continue ;; esac
            fi
            if [[ "$key" == "REALITY_DEST" && ( "$value" == 127.0.0.1:* || "$value" == localhost:* ) ]]; then
                continue
            fi
            save_state "$key" "$value"
        done <<< "$xray_kv"
    fi

    if [[ -f "$sb_config" ]]; then
        local sb_kv
        sb_kv=$(python3 - "$sb_config" <<'PY' 2>/dev/null || true
import json, sys
path = sys.argv[1]
with open(path) as f:
    c = json.load(f)

for inbound in c.get("inbounds", []):
    if inbound.get("type") == "anytls":
        users = inbound.get("users") or []
        tls = inbound.get("tls") or {}
        if users:
            print(f"SINGBOX_PASSWORD={users[0].get('password', '')}")
        if tls.get("server_name"):
            print(f"ANYTLS_DOMAIN={tls.get('server_name')}")
        break
PY
)
        while IFS='=' read -r key value; do
            [[ -n "${key:-}" ]] || continue
            save_state "$key" "$value"
        done <<< "$sb_kv"
    fi
}

sync_refresh_nginx_routes() {
    local source="${1:-关联模块}"

    if [[ "$(get_step CONF_NGINX)" != "1" ]] && ! command -v nginx &>/dev/null; then
        log_warn "Nginx 未配置，跳过 ${source} 后置同步"
        return 0
    fi

    log_step "同步 Nginx 与 ${source} 关联路由参数..."
    sync_restore_domain_arrays

    if declare -F preflight_config_check &>/dev/null; then
        if ! preflight_config_check "sync_refresh_nginx_routes(${source})"; then
            log_error "Nginx 路由同步已阻止"
            return 1
        fi
    fi

    load_module nginx
    create_nginx_dirs
    generate_trap_cert
    generate_cf_realip_conf
    generate_ssl_conf
    generate_upstreams_conf
    rm -f /etc/nginx/conf.d/fallback.conf  # 旧版残留清理：fallbacks 已删，8350 不再生成
    generate_servers_conf
    generate_nginx_conf
    reload_nginx
    install_cf_ip_updater
    setup_cf_ip_updater
    run_cf_ip_updater
    save_state "CONF_NGINX" "1"
}

sync_before_client_links() {
    log_step "同步客户端链接参数..."
    sync_hydrate_client_state
    sync_restore_domain_arrays
}
