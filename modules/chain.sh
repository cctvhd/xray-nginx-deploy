#!/bin/bash
# 链式代理：状态表 + 关闭/开启/管理落地机。落地机链接与协议分配存 state，
# 配置重生成后自动重放。reality/naive 固定直连，不参与。
# state 键：CHAIN_ENABLED / CHAIN_COUNT / CHAIN_LINK_1..3 / CHAIN_ASSIGN
# CHAIN_ASSIGN 格式 "1:1,2:0,3:1,4:1,5:0"（协议编号:落地编号，0=直连）
# 协议：1 cdn-xhttp 2 cdn-grpc 3 xhttp-reality 4 hy2 5 anytls

_chain_proto_name() {
    case "$1" in
        1) echo "cdn-xhttp" ;; 2) echo "cdn-grpc" ;; 3) echo "xhttp-reality" ;;
        4) echo "hy2" ;; 5) echo "anytls" ;;
    esac
}

# render_table 兜底（install.sh 有同名实现时用它的；模块单独加载时不致报错）
if ! declare -F render_table >/dev/null 2>&1; then
    render_table() {
        local _spec="$1" _line
        while IFS= read -r _line; do
            [[ "$_line" == "__RT_SEP__" ]] && continue
            echo "  ${_line//$'\x01'/ | }"
        done
    }
fi

_chain_assign_get() {  # $1=assign $2=proto
    echo "$1" | tr ',' '\n' | awk -F: -v p="$2" '$1==p{print $2}'
}

_chain_assign_set() {  # $1=assign $2=proto $3=land -> 新 assign
    echo "$1" | tr ',' '\n' | awk -F: -v p="$2" -v l="$3" \
        '$1==p{$2=l} {printf "%s%s:%s", (NR>1?",":""), $1, $2}'
}

_chain_exit_text() {  # $1=land
    if [[ "${1:-0}" == "0" ]]; then echo "直连"; else echo "落地$1"; fi
}

# 读实际生效的出口分配（不读 state）：输出 "1:N,2:N,3:N,4:N,5:N"
_chain_read_actual() {
    python3 - <<'PYEOF'
import json, re
assign = {1: 0, 2: 0, 3: 0, 4: 0, 5: 0}
tags = {1: 'vless-xhttp-cdn', 2: 'vless-grpc-cdn', 3: 'vless-xhttp-reality'}
socks_land = {}
try:
    c = json.load(open('/usr/local/etc/xray/config.json'))
    rules = c.get('routing', {}).get('rules', [])
    def is_final(r):
        return not any(k in r for k in ('port', 'domain', 'ip'))
    def land_of(out):
        m = re.match(r'^chain-(\d+)$', str(out or ''))
        return int(m.group(1)) if m else 0
    for n, t in tags.items():
        for r in rules:
            if is_final(r) and t in (r.get('inboundTag') or []):
                assign[n] = land_of(r.get('outboundTag'))
                break
    for stag in ('socks-chain', 'socks-chain-anytls'):
        for r in rules:
            if is_final(r) and stag in (r.get('inboundTag') or []):
                socks_land[stag] = land_of(r.get('outboundTag'))
                break
except Exception:
    pass
try:
    s = open('/etc/hysteria/config.yaml').read()
    if 'chain(all)' in s:
        assign[4] = socks_land.get('socks-chain', 0) or 1
except Exception:
    pass
try:
    sb = json.load(open('/etc/sing-box/config.json'))
    if sb.get('route', {}).get('final') == 'chain':
        assign[5] = socks_land.get('socks-chain-anytls', 0) or 1
except Exception:
    pass
print(','.join('%d:%d' % (n, assign[n]) for n in range(1, 6)))
PYEOF
}

# 现有 chain-N 出站清单：每行 "N host port network security"（不含 UUID）
_chain_existing_landings() {
    python3 - <<'PYEOF' 2>/dev/null
import json, re
try:
    c = json.load(open('/usr/local/etc/xray/config.json'))
except Exception:
    raise SystemExit
for o in c.get('outbounds', []):
    m = re.match(r'^chain-(\d+)$', str(o.get('tag', '')))
    if not m:
        continue
    try:
        v = o['settings']['vnext'][0]
        ss = o.get('streamSettings', {})
        print(m.group(1), v.get('address', ''), v.get('port', ''),
              ss.get('network', ''), ss.get('security', ''))
    except Exception:
        print(m.group(1), '', '', '', '')
PYEOF
}

# 链接校验：vless:// + @ + 端口
_chain_validate_link() {
    [[ "$1" == vless://*@* ]] || return 1
    [[ "$1" =~ @[^:/?#]+:([0-9]+)([/?#]|$) ]] || return 1
    return 0
}

# 链接摘要：host:port network/security（不含 UUID）
_chain_link_info() {
    python3 -c '
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
q = dict(urllib.parse.parse_qsl(u.query))
print("%s:%s %s/%s" % (u.hostname or "?", u.port or "?",
                       q.get("type", "xhttp"), q.get("security", "tls")))
' "$1" 2>/dev/null
}

_chain_backup_configs() {
    local f
    for f in /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
             /etc/sing-box/config.json; do
        [[ -f "$f" ]] && cp -p "$f" "$f.bak.chain"
    done
}

_chain_restore_configs() {
    local f
    for f in /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
             /etc/sing-box/config.json; do
        [[ -f "$f.bak.chain" ]] && cp -p "$f.bak.chain" "$f"
    done
}

_chain_drop_backups() {
    rm -f /usr/local/etc/xray/config.json.bak.chain \
          /etc/hysteria/config.yaml.bak.chain \
          /etc/sing-box/config.json.bak.chain
}

# 应用链式到 live 配置（幂等，不检查 CHAIN_ENABLED）。
# 参数 $1=restart 时配置有变化才重启服务。失败恢复备份并 return 1。
_chain_apply() {
    local before after
    before=$(cat /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
        /etc/sing-box/config.json 2>/dev/null | md5sum)
    _chain_backup_configs
    CHAIN_COUNT="$(get_state CHAIN_COUNT 0)" \
    CHAIN_ASSIGN="$(get_state CHAIN_ASSIGN '1:0,2:0,3:0,4:0,5:0')" \
    CHAIN_LINK_1="$(get_state CHAIN_LINK_1 '')" \
    CHAIN_LINK_2="$(get_state CHAIN_LINK_2 '')" \
    CHAIN_LINK_3="$(get_state CHAIN_LINK_3 '')" \
    python3 - <<'PYEOF' 2>/dev/null
import json, os, re, urllib.parse

assign = {}
for part in os.environ.get('CHAIN_ASSIGN', '').split(','):
    if ':' in part:
        k, v = part.split(':', 1); assign[int(k)] = int(v)
tags = {1: 'vless-xhttp-cdn', 2: 'vless-grpc-cdn', 3: 'vless-xhttp-reality'}

def parse_link(link, tag):
    u = urllib.parse.urlparse(link)
    q = dict(urllib.parse.parse_qsl(u.query))
    ss = {'network': q.get('type', 'xhttp'), 'security': q.get('security', 'tls')}
    if ss['security'] == 'reality':
        ss['realitySettings'] = {'serverName': q.get('sni', ''),
                                 'fingerprint': q.get('fp', 'chrome'),
                                 'publicKey': q.get('pbk', ''),
                                 'shortId': q.get('sid', '')}
    else:
        ss['tlsSettings'] = {'serverName': q.get('sni', u.hostname or ''),
                             'fingerprint': q.get('fp', 'chrome')}
    if ss['network'] == 'xhttp':
        xs = {'path': q.get('path', '/'), 'mode': q.get('mode', 'packet-up')}
        if q.get('host'): xs['host'] = q['host']
        if q.get('extra'):
            try: xs['extra'] = json.loads(q['extra'])
            except Exception: pass
        ss['xhttpSettings'] = xs
    return {'tag': tag, 'protocol': 'vless',
            'settings': {'vnext': [{'address': u.hostname, 'port': u.port or 443,
                          'users': [{'id': u.username, 'encryption': 'none'}]}]},
            'streamSettings': ss,
            'sockopt': {'domainStrategy': 'UseIP',
                        'happyEyeballs': {'tryDelayMs': 250, 'prioritizeIPv6': True,
                                          'interleave': 1, 'maxConcurrentTry': 4}}}

# ── Xray ──
p = '/usr/local/etc/xray/config.json'
c = json.load(open(p))
count = int(os.environ.get('CHAIN_COUNT', '0') or 0)
# 只处理 chain-N 格式出站；链接为空时保留现有出站原样不重建
existing = {o['tag']: o for o in c.get('outbounds', [])
            if re.match(r'^chain-\d+$', str(o.get('tag', '')))}
chains = {}
kept = []
for i in range(1, count + 1):
    link = os.environ.get('CHAIN_LINK_%d' % i, '')
    tag = 'chain-%d' % i
    if link:
        chains[i] = tag
        kept.append(parse_link(link, tag))
    elif tag in existing:
        chains[i] = tag
        kept.append(existing[tag])
c['outbounds'] = [o for o in c.get('outbounds', [])
                  if not re.match(r'^chain-\d+$', str(o.get('tag', '')))] + kept
# socks 入站：hy2 用 10808，anytls 用 10809（可分配不同落地）
c['inbounds'] = [i for i in c.get('inbounds', [])
                 if i.get('tag') not in ('socks-chain', 'socks-chain-anytls')]
for tag, port in (('socks-chain', 10808), ('socks-chain-anytls', 10809)):
    c['inbounds'].append({'tag': tag, 'listen': '127.0.0.1', 'port': port,
                          'protocol': 'socks',
                          'settings': {'auth': 'noauth', 'udp': True},
                          'sniffing': {'enabled': True,
                                       'destOverride': ['http', 'tls'],
                                       'routeOnly': True}})
rules = c.setdefault('routing', {}).setdefault('rules', [])
def is_final(r):
    return not any(k in r for k in ('port', 'domain', 'ip'))
# 指向已不存在 chain 出站的规则（如旧 DNS 53 链式规则）改指现有落地或直连
valid_out = {o.get('tag') for o in c['outbounds']}
fallback = chains.get(1, 'direct')
for r in rules:
    out = str(r.get('outboundTag', ''))
    if out.startswith('chain') and out not in valid_out:
        r['outboundTag'] = fallback
# 移除旧 socks 最终规则与脚本追加的 chain-auto 规则，稍后按分配重加
rules[:] = [r for r in rules if not (
    is_final(r) and set(r.get('inboundTag') or []) <=
    {'socks-chain', 'socks-chain-anytls'} and r.get('inboundTag'))]
rules[:] = [r for r in rules
            if not str(r.get('ruleTag', '')).startswith('chain-auto-')]
# 改写已有协议最终规则的出站（拆分混合规则）；没有最终规则且分配了
# 落地的协议，在末尾追加带 chain-auto 标记的规则（直连时只删带标记的）
handled = set()
new_rules = []
for r in rules:
    inb = r.get('inboundTag') or []
    hit = [n for n, t in tags.items() if t in inb]
    if is_final(r) and hit:
        rest = [t for t in inb if t not in tags.values()]
        if rest:
            r2 = dict(r); r2['inboundTag'] = rest; new_rules.append(r2)
        for n in hit:
            if n in handled:
                continue
            handled.add(n)
            land = assign.get(n, 0)
            new_rules.append({'type': 'field', 'inboundTag': [tags[n]],
                              'outboundTag': chains.get(land, 'direct')})
    else:
        new_rules.append(r)
for n, t in tags.items():
    land = assign.get(n, 0)
    if n not in handled and land and land in chains:
        new_rules.append({'type': 'field', 'inboundTag': [t],
                          'outboundTag': chains[land],
                          'ruleTag': 'chain-auto-' + t})
for proto, stag in ((4, 'socks-chain'), (5, 'socks-chain-anytls')):
    land = assign.get(proto, 0)
    new_rules.append({'type': 'field', 'inboundTag': [stag],
                      'outboundTag': chains.get(land, 'direct')})
c['routing']['rules'] = new_rules
json.dump(c, open(p, 'w'), indent=2)

# ── Hy2 ACL ──
p = '/etc/hysteria/config.yaml'
try:
    s = open(p).read()
    out = 'chain' if assign.get(4, 0) else 'direct'
    s = re.sub(r'\b(chain|direct)\(all\)', out + '(all)', s)
    s = re.sub(r'\b(chain|direct)\(suffix:', out + '(suffix:', s)
    if out == 'chain' and 'name: chain' not in s:
        entry = ('  - name: chain\n    type: socks5\n'
                 '    socks5:\n      addr: 127.0.0.1:10808\n')
        if re.search(r'^outbounds:', s, re.M):
            s = re.sub(r'^outbounds:\n', 'outbounds:\n' + entry, s,
                       count=1, flags=re.M)
        else:
            s += '\noutbounds:\n' + entry
    open(p, 'w').write(s)
except FileNotFoundError:
    pass

# ── sing-box anytls ──
p = '/etc/sing-box/config.json'
try:
    c = json.load(open(p))
    if not any(o.get('tag') == 'chain' for o in c.get('outbounds', [])):
        c['outbounds'].append({'type': 'socks', 'tag': 'chain',
                               'server': '127.0.0.1', 'server_port': 10809,
                               'version': '5'})
    for o in c['outbounds']:
        if o.get('tag') == 'chain':
            o['server_port'] = 10809
    c.setdefault('route', {})['final'] = 'chain' if assign.get(5, 0) else 'direct'
    json.dump(c, open(p, 'w'), indent=2)
except FileNotFoundError:
    pass
PYEOF
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        _chain_restore_configs; _chain_drop_backups
        log_error "链式应用失败，已恢复原配置"; return 1
    fi
    if ! xray run -test -c /usr/local/etc/xray/config.json >/dev/null 2>&1; then
        _chain_restore_configs; _chain_drop_backups
        log_error "链式应用后 xray 配置校验失败，已恢复原配置"; return 1
    fi
    if command -v sing-box >/dev/null 2>&1 && [[ -f /etc/sing-box/config.json ]] \
        && ! sing-box check -c /etc/sing-box/config.json >/dev/null 2>&1; then
        _chain_restore_configs; _chain_drop_backups
        log_error "链式应用后 sing-box 配置校验失败，已恢复原配置"; return 1
    fi
    after=$(cat /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
        /etc/sing-box/config.json 2>/dev/null | md5sum)
    if [[ "$1" == "restart" && "$before" != "$after" ]]; then
        local svc svcs=()
        for svc in xray hysteria-server sing-box; do
            systemctl cat "$svc" >/dev/null 2>&1 && svcs+=("$svc")
        done
        systemctl restart "${svcs[@]}"
        sleep 2
        if ! systemctl is-active "${svcs[@]}" >/dev/null 2>&1; then
            _chain_restore_configs
            systemctl restart "${svcs[@]}" 2>/dev/null || true
            _chain_drop_backups
            log_error "链式重启后服务异常，已恢复原配置并重启"; return 1
        fi
    fi
    _chain_drop_backups
    log_info "链式配置已应用（分配: $(get_state CHAIN_ASSIGN '')）"
}

# 重配协议后重放：已开启才应用
apply_chain_if_enabled() {
    [[ "$(get_state CHAIN_ENABLED 0)" == "1" ]] || return 0
    _chain_apply "$@"
}

do_chain_menu_impl() {
    local assign state_assign count i n proto land choice input item sub link ok ip
    local -a links=("" "" "" "") existing=("" "" "" "")
    local changed=""

    # 从实际配置 + state 重新载入（每次回主界面都刷新）
    _chain_menu_reload() {
        assign=$(_chain_read_actual)
        state_assign=$(get_state CHAIN_ASSIGN '1:0,2:0,3:0,4:0,5:0')
        links=("" "" "" ""); existing=("" "" "" ""); count=0
        for i in 1 2 3; do
            links[$i]=$(get_state "CHAIN_LINK_$i" '')
            [[ -n "${links[$i]}" ]] && count=$i
        done
        local _n _host _port _net _sec
        while read -r _n _host _port _net _sec; do
            [[ "$_n" =~ ^[1-3]$ ]] || continue
            existing[$_n]="$_host:$_port $_net/$_sec"
            (( _n > count )) && count=$_n
        done < <(_chain_existing_landings)
        for i in 1 2 3 4 5; do
            n=$(_chain_assign_get "$assign" "$i")
            (( ${n:-0} > count )) && count=$n
        done
    }

    # 应用步骤（关闭/开启/管理落地机共用）：$1=改动的协议编号列表（空格分隔，可空）
    _chain_menu_apply() {
        local protos="$1" p
        local old_enabled old_count old_assign
        local -a old_links=("" "" "" "")
        old_enabled=$(get_state CHAIN_ENABLED 0)
        old_count=$(get_state CHAIN_COUNT 0)
        old_assign=$(get_state CHAIN_ASSIGN '1:0,2:0,3:0,4:0,5:0')
        for i in 1 2 3; do old_links[$i]=$(get_state "CHAIN_LINK_$i" ''); done
        for i in 1 2 3; do
            if (( i <= count )); then
                save_state "CHAIN_LINK_$i" "${links[$i]}"
            else
                save_state "CHAIN_LINK_$i" ""
            fi
        done
        save_state CHAIN_COUNT "$count"
        save_state CHAIN_ASSIGN "$assign"
        if [[ "$assign" == '1:0,2:0,3:0,4:0,5:0' ]]; then
            save_state CHAIN_ENABLED 0
        else
            save_state CHAIN_ENABLED 1
        fi
        if _chain_apply restart; then
            if [[ -n "$protos" ]]; then
                for p in $protos; do
                    land=$(_chain_assign_get "$assign" "$p")
                    echo "✓ $(_chain_proto_name "$p") 已改为 $(_chain_exit_text "${land:-0}")"
                done
            else
                echo "✓ 落地机设置已应用"
            fi
            case " $protos " in
                *" 4 "*)
                    ip=$(curl -s --max-time 10 --socks5-hostname 127.0.0.1:10808 \
                        https://api.ipify.org || echo 失败)
                    land=$(_chain_assign_get "$assign" 4)
                    echo "  hy2 出口: $ip（预期：$(_chain_exit_text "${land:-0}")）" ;;
            esac
            case " $protos " in
                *" 5 "*)
                    ip=$(curl -s --max-time 10 --socks5-hostname 127.0.0.1:10809 \
                        https://api.ipify.org || echo 失败)
                    land=$(_chain_assign_get "$assign" 5)
                    echo "  anytls 出口: $ip（预期：$(_chain_exit_text "${land:-0}")）" ;;
            esac
            case " $protos " in
                *" 1 "*|*" 2 "*|*" 3 "*)
                    echo "  cdn-xhttp/cdn-grpc/xhttp-reality 请用客户端连接后确认出口" ;;
            esac
        else
            save_state CHAIN_ENABLED "$old_enabled"
            save_state CHAIN_COUNT "$old_count"
            save_state CHAIN_ASSIGN "$old_assign"
            for i in 1 2 3; do save_state "CHAIN_LINK_$i" "${old_links[$i]}"; done
            echo "✗ 应用失败，已回滚到修改前"
        fi
        read -rp "按回车返回..." _ || true
    }

    while true; do
        _chain_menu_reload
        echo "链式代理（vless-reality / naive 固定直连）"
        if [[ "$state_assign" != "$assign" ]]; then
            log_warn "state 与实际配置不一致，下表以实际配置为准"
        fi
        {
            printf '编号\x01协议\x01出口\n'
            printf '__RT_SEP__\n'
            for proto in 1 2 3 4 5; do
                land=$(_chain_assign_get "$assign" "$proto")
                if [[ "${land:-0}" != "0" ]]; then _c='\033[1;32m'; else _c='\033[0m'; fi
                printf '%s\x01%s\x01%s\n' "$(printf "${_c}%s\033[0m" "$proto")" \
                    "$(printf "${_c}%s\033[0m" "$(_chain_proto_name "$proto")")" \
                    "$(printf "${_c}%s\033[0m" "$(_chain_exit_text "${land:-0}")")"
                printf ' \x01 \x01 \n'
            done
            printf '%s\x01%s\x01%s\n' "$(printf '\033[0m-\033[0m')" "$(printf '\033[0mvless-reality\033[0m')" "$(printf '\033[0m直连（固定）\033[0m')"
            printf '%s\x01%s\x01%s\n' "$(printf '\033[0m-\033[0m')" "$(printf '\033[0mnaive\033[0m')" "$(printf '\033[0m直连（固定）\033[0m')"
        } | render_table "6,22,24"
        if (( count == 0 )); then
            echo "  落地机：无"
        else
            for ((i = 1; i <= count; i++)); do
                if [[ -n "${links[$i]}" ]]; then
                    echo "  落地机：$i) 落地$i  $(_chain_link_info "${links[$i]}")"
                elif [[ -n "${existing[$i]}" ]]; then
                    echo "  落地机：$i) 落地$i（沿用现有配置） ${existing[$i]}"
                else
                    echo "  落地机：$i) 落地$i（未填写链接）"
                fi
            done
        fi
        echo "  1. 关闭链式（改为直连）"
        echo "  2. 开启链式"
        echo "  3. 管理落地机"
        echo "  q. 返回"
        read -rp "请选择: " choice || return 0
        case "$choice" in
            q|Q|0) return 0 ;;
            1)
                changed=""
                for proto in 1 2 3 4 5; do
                    land=$(_chain_assign_get "$assign" "$proto")
                    if [[ "${land:-0}" != "0" ]]; then
                        printf "  %s %-13s -> 落地%s\n" "$proto" "$(_chain_proto_name "$proto")" "$land"
                        changed="$changed $proto"
                    fi
                done
                if [[ -z "$changed" ]]; then
                    echo "当前没有走链式的协议"; continue
                fi
                read -rp "输入要关闭的编号（可多个，空格或逗号分隔，回车取消）: " input || input=""; input=${input//,/ }; input=${input//，/ }
                [[ -z "$input" ]] && continue
                local todo=""
                for item in $input; do
                    case " $changed " in
                        *" $item "*) todo="$todo $item" ;;
                        *) log_warn "编号 $item 不在列表中，已忽略" ;;
                    esac
                done
                [[ -z "$todo" ]] && continue
                for proto in $todo; do
                    assign=$(_chain_assign_set "$assign" "$proto" 0)
                done
                _chain_menu_apply "${todo# }"
                ;;
            2)
                changed=""
                for proto in 1 2 3 4 5; do
                    land=$(_chain_assign_get "$assign" "$proto")
                    if [[ "${land:-0}" == "0" ]]; then
                        echo "  $proto $(_chain_proto_name "$proto")"
                        changed="$changed $proto"
                    fi
                done
                if [[ -z "$changed" ]]; then
                    echo "所有协议都已走链式"; continue
                fi
                local usable=0
                for ((i = 1; i <= count; i++)); do
                    [[ -n "${links[$i]}" || -n "${existing[$i]}" ]] && usable=$((usable + 1))
                done
                if (( usable == 0 )); then
                    echo "请先到 3. 管理落地机 添加落地"; continue
                fi
                read -rp "输入要开启的编号（可多个，空格或逗号分隔，回车取消）: " input || input=""; input=${input//,/ }; input=${input//，/ }
                [[ -z "$input" ]] && continue
                local todo2=""
                for item in $input; do
                    case " $changed " in
                        *" $item "*) todo2="$todo2 $item" ;;
                        *) log_warn "编号 $item 不在列表中，已忽略" ;;
                    esac
                done
                [[ -z "$todo2" ]] && continue
                land=1
                if (( count > 1 )); then
                    read -rp "走哪台落地 [1-$count，默认 1]: " land || land=1
                    [[ -z "$land" ]] && land=1
                    if ! [[ "$land" =~ ^[0-9]+$ ]] || (( land < 1 || land > count )); then
                        log_warn "落地编号无效，已取消"; continue
                    fi
                fi
                for proto in $todo2; do
                    assign=$(_chain_assign_set "$assign" "$proto" "$land")
                done
                _chain_menu_apply "${todo2# }"
                ;;
            3)
                echo "管理落地机（现有 $count 台，最多 3 台）:"
                echo "  1. 新增"
                echo "  2. 修改"
                echo "  3. 删除"
                echo "  q. 返回"
                read -rp "请选择: " sub || sub=0
                case "$sub" in
                    1)
                        if (( count >= 3 )); then
                            log_warn "最多 3 台落地机"; continue
                        fi
                        while true; do
                            read -rp "落地 $((count + 1)) 节点链接 vless://（回车取消）: " link || link=""
                            [[ -z "$link" ]] && break
                            if _chain_validate_link "$link"; then
                                count=$((count + 1)); links[$count]="$link"
                                existing[$count]=""
                                _chain_menu_apply ""
                                break
                            fi
                            log_warn "链接不合格（须 vless:// 且含 @ 和端口），请重新输入"
                        done
                        ;;
                    2)
                        if (( count == 0 )); then
                            echo "当前没有落地机"; continue
                        fi
                        read -rp "修改哪台落地 [1-$count]: " i || i=""
                        if ! [[ "$i" =~ ^[0-9]+$ ]] || (( i < 1 || i > count )); then
                            log_warn "落地编号无效，已取消"; continue
                        fi
                        while true; do
                            read -rp "落地 $i 新链接 vless://（回车取消）: " link || link=""
                            [[ -z "$link" ]] && break
                            if _chain_validate_link "$link"; then
                                links[$i]="$link"; existing[$i]=""
                                _chain_menu_apply ""
                                break
                            fi
                            log_warn "链接不合格（须 vless:// 且含 @ 和端口），请重新输入"
                        done
                        ;;
                    3)
                        if (( count == 0 )); then
                            echo "当前没有落地机"; continue
                        fi
                        read -rp "删除哪台落地 [1-$count]: " i || i=""
                        if ! [[ "$i" =~ ^[0-9]+$ ]] || (( i < 1 || i > count )); then
                            log_warn "落地编号无效，已取消"; continue
                        fi
                        changed=""
                        for proto in 1 2 3 4 5; do
                            land=$(_chain_assign_get "$assign" "$proto")
                            [[ "${land:-0}" == "$i" ]] && changed="$changed $proto"
                        done
                        if [[ -n "$changed" ]]; then
                            local names=""
                            for proto in $changed; do
                                names="$names $(_chain_proto_name "$proto")"
                            done
                            read -rp "以下协议将改为直连：${names# }，确认？[y/N]: " ok || ok=n
                            [[ "$ok" =~ ^[yY]$ ]] || continue
                        fi
                        for proto in 1 2 3 4 5; do
                            land=$(_chain_assign_get "$assign" "$proto")
                            if [[ "${land:-0}" == "$i" ]]; then
                                assign=$(_chain_assign_set "$assign" "$proto" 0)
                            elif (( ${land:-0} > i )); then
                                assign=$(_chain_assign_set "$assign" "$proto" $((land - 1)))
                            fi
                        done
                        for ((n = i; n < count; n++)); do
                            links[$n]="${links[$((n + 1))]}"
                            existing[$n]="${existing[$((n + 1))]}"
                        done
                        links[$count]=""; existing[$count]=""
                        count=$((count - 1))
                        _chain_menu_apply "${changed# }"
                        ;;
                    q|Q|0) ;;
                    *) log_warn "无效输入: $sub" ;;
                esac
                ;;
            *) log_warn "无效输入: $choice" ;;
        esac
    done
}
