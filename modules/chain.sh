#!/bin/bash
# 链式代理：落地机链接与协议分配存 state，配置重生成后自动重放。
# state 键：CHAIN_ENABLED / CHAIN_COUNT / CHAIN_LINK_1..3 / CHAIN_ASSIGN
# CHAIN_ASSIGN 格式 "1:1,2:1,3:1,4:1,5:1"（协议编号:落地编号，0=直连）
# 协议：1 cdn-xhttp 2 cdn-grpc 3 xhttp-reality 4 hy2 5 anytls
# reality/naive 固定直连，不参与。

_chain_proto_name() {
    case "$1" in
        1) echo "cdn-xhttp" ;; 2) echo "cdn-grpc" ;; 3) echo "xhttp-reality" ;;
        4) echo "hy2" ;; 5) echo "anytls" ;;
    esac
}

# 从 live 配置反推落地链接写入 state（首次启用菜单时迁移现有链式，不打印链接）
_chain_seed_from_live() {
    [[ -n "$(get_state CHAIN_LINK_1 '')" ]] && return 0
    STATE_FILE="$STATE_FILE" python3 - <<'PYEOF' 2>/dev/null
import json, os, urllib.parse
try:
    c = json.load(open('/usr/local/etc/xray/config.json'))
except Exception:
    raise SystemExit
for o in c.get('outbounds', []):
    if str(o.get('tag', '')).startswith('chain'):
        v = o['settings']['vnext'][0]; u = v['users'][0]
        ss = o.get('streamSettings', {}); xs = ss.get('xhttpSettings', {})
        q = {'type': ss.get('network', 'xhttp'), 'security': ss.get('security', 'tls'),
             'sni': ss.get('tlsSettings', {}).get('serverName', ''),
             'path': xs.get('path', ''), 'mode': xs.get('mode', ''),
             'host': xs.get('host', '')}
        if xs.get('extra'):
            q['extra'] = json.dumps(xs['extra'])
        link = 'vless://%s@%s:%s?%s' % (u['id'], v['address'], v['port'],
                                         urllib.parse.urlencode(q))
        sf = os.environ['STATE_FILE']
        lines = [l for l in open(sf).read().splitlines()
                 if not l.startswith('CHAIN_LINK_1=')] if os.path.exists(sf) else []
        lines.append("CHAIN_LINK_1='%s'" % link.replace("'", "'\\''"))
        open(sf, 'w').write('\n'.join(lines) + '\n')
        break
PYEOF
}

# 应用链式到 live 配置（幂等）。参数 $1=restart 时重启有变化的服务。
apply_chain_if_enabled() {
    [[ "$(get_state CHAIN_ENABLED 0)" == "1" ]] || return 0
    local before after
    before=$(cat /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
        /etc/sing-box/config.json 2>/dev/null | md5sum)
    CHAIN_COUNT="$(get_state CHAIN_COUNT 1)" \
    CHAIN_ASSIGN="$(get_state CHAIN_ASSIGN '1:1,2:1,3:1,4:1,5:1')" \
    CHAIN_LINK_1="$(get_state CHAIN_LINK_1 '')" \
    CHAIN_LINK_2="$(get_state CHAIN_LINK_2 '')" \
    CHAIN_LINK_3="$(get_state CHAIN_LINK_3 '')" \
    python3 - <<'PYEOF'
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
count = int(os.environ.get('CHAIN_COUNT', '1'))
chains = {}
for i in range(1, count + 1):
    link = os.environ.get('CHAIN_LINK_%d' % i, '')
    if link:
        chains[i] = 'chain-%d' % i
c['outbounds'] = [o for o in c.get('outbounds', [])
                  if not str(o.get('tag', '')).startswith('chain-')
                  and o.get('tag') != 'chain-4evr' and o.get('tag') != 'chain-altare-cdn']
for i, tag in chains.items():
    c['outbounds'].append(parse_link(os.environ['CHAIN_LINK_%d' % i], tag))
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
# 移除旧的链式最终规则与 socks-chain 最终规则，稍后按分配重加
def is_final(r):
    return not any(k in r for k in ('port', 'domain', 'ip'))
rules[:] = [r for r in rules if not (
    is_final(r) and (str(r.get('outboundTag', '')).startswith('chain')
                     or set(r.get('inboundTag') or []) <=
                     {'socks-chain', 'socks-chain-anytls'}))]
# 改写协议最终规则的出站（拆分混合规则）
new_rules = []
for r in rules:
    inb = r.get('inboundTag') or []
    hit = [n for n, t in tags.items() if t in inb]
    if is_final(r) and hit:
        rest = [t for t in inb if t not in tags.values()]
        if rest:
            r2 = dict(r); r2['inboundTag'] = rest; new_rules.append(r2)
        for n in hit:
            land = assign.get(n, 0)
            new_rules.append({'type': 'field', 'inboundTag': [tags[n]],
                              'outboundTag': chains.get(land, 'direct')})
    else:
        new_rules.append(r)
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
        s += ('\noutbounds:\n  - name: chain\n    type: socks5\n'
              '    socks5:\n      addr: 127.0.0.1:10808\n')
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
    [[ $rc -ne 0 ]] && { log_error "链式应用失败"; return 1; }
    xray run -test -c /usr/local/etc/xray/config.json >/dev/null 2>&1 || {
        log_error "链式应用后 xray 配置校验失败"; return 1; }
    after=$(cat /usr/local/etc/xray/config.json /etc/hysteria/config.yaml \
        /etc/sing-box/config.json 2>/dev/null | md5sum)
    if [[ "$1" == "restart" && "$before" != "$after" ]]; then
        systemctl restart xray hysteria-server sing-box
        sleep 2
        systemctl is-active xray hysteria-server sing-box >/dev/null || {
            log_error "链式重启后服务异常"; return 1; }
    fi
    log_info "链式配置已应用（分配: $(get_state CHAIN_ASSIGN '')）"
}

do_chain_menu_impl() {
    _chain_seed_from_live
    echo "链式代理设置（reality/naive 固定直连）"
    local count assign i link choice proto land
    read -rp "几个落地机 [1-3，默认 $(get_state CHAIN_COUNT 1)]: " count
    count=${count:-$(get_state CHAIN_COUNT 1)}
    [[ "$count" =~ ^[1-3]$ ]] || { log_error "落地机数量须为 1-3"; return 1; }
    for ((i = 1; i <= count; i++)); do
        read -rp "落地 $i 节点链接 vless://（回车保留现有）: " link
        if [[ -n "$link" ]]; then
            [[ "$link" == vless://* ]] || { log_error "仅支持 vless:// 链接"; return 1; }
            save_state "CHAIN_LINK_$i" "$link"
        fi
        [[ -n "$(get_state "CHAIN_LINK_$i" '')" ]] || {
            log_error "落地 $i 链接为空"; return 1; }
    done
    save_state CHAIN_COUNT "$count"
    assign=$(get_state CHAIN_ASSIGN '1:1,2:1,3:1,4:1,5:1')
    while true; do
        echo "协议分配（编号切换开/关，多落地输入 协议:落地，如 3:2；回车确认）:"
        for proto in 1 2 3 4 5; do
            land=$(echo "$assign" | tr ',' '\n' | awk -F: -v p="$proto" '$1==p{print $2}')
            echo "  $proto $(_chain_proto_name "$proto") -> 落地 ${land:-0}（0=直连）"
        done
        read -rp "输入编号: " choice
        [[ -z "$choice" ]] && break
        for item in $choice; do
            if [[ "$item" =~ ^([1-5]):([0-3])$ ]]; then
                proto=${BASH_REMATCH[1]}; land=${BASH_REMATCH[2]}
            elif [[ "$item" =~ ^[1-5]$ ]]; then
                proto=$item
                cur=$(echo "$assign" | tr ',' '\n' | awk -F: -v p="$proto" '$1==p{print $2}')
                [[ "${cur:-0}" == "0" ]] && land=1 || land=0
            else
                log_warn "忽略无效输入: $item"; continue
            fi
            assign=$(echo "$assign" | tr ',' '\n' | awk -F: -v p="$proto" -v l="$land" \
                '$1==p{$2=l} {printf "%s%s:%s", (NR>1?",":""), $1, $2}')
        done
    done
    save_state CHAIN_ASSIGN "$assign"
    save_state CHAIN_ENABLED 1
    cp /usr/local/etc/xray/config.json \
        "/usr/local/etc/xray/config.json.bak.chain-$(date +%H%M%S)" 2>/dev/null || true
    apply_chain_if_enabled restart || return 1
    echo "出口验证（socks 10808）: $(curl -s --max-time 10 --socks5-hostname 127.0.0.1:10808 https://api.ipify.org || echo 失败)"
    log_info "链式设置完成，重配协议后将自动重放"
}
