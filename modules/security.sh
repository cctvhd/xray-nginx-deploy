#!/usr/bin/env bash
# ============================================================
# modules/security.sh
# SSH 登录安全检查与加固
# ============================================================

_security_ssh_service() {
    if systemctl list-unit-files sshd.service >/dev/null 2>&1; then
        echo "sshd"
    elif systemctl list-unit-files ssh.service >/dev/null 2>&1; then
        echo "ssh"
    else
        echo "sshd"
    fi
}

# 重启 SSH 使新配置生效。Ubuntu 24.04 默认 ssh.socket 激活：监听端口
# 由 socket 持有，sshd-socket-generator 在 daemon-reload 时按
# sshd_config 的 Port/ListenAddress/AddressFamily 重新生成 socket
# 覆盖。只重启 ssh.service 不会换绑端口，改端口会验证失败回滚；
# socket 激活时必须 daemon-reload + 重启 ssh.socket。
_security_restart_ssh() {
    local service="$1"
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
        systemctl daemon-reload || return 1
        systemctl restart ssh.socket
        return $?
    fi
    systemctl restart "${service}.service"
}

_security_sshd_config_test() {
    if command -v sshd >/dev/null 2>&1; then
        sshd -t
    elif [[ -x /usr/sbin/sshd ]]; then
        /usr/sbin/sshd -t
    else
        log_error "未找到 sshd 命令，无法验证 SSH 配置"
        return 1
    fi
}

_security_sshd_effective_config() {
    if command -v sshd >/dev/null 2>&1; then
        sshd -T 2>/dev/null
    elif [[ -x /usr/sbin/sshd ]]; then
        /usr/sbin/sshd -T 2>/dev/null
    else
        return 1
    fi
}

_security_sshd_effective_value() {
    local key="$1"
    awk -v k="$key" '$1 == k { $1=""; sub(/^ /, ""); print; exit }' <<< "${SSHD_EFFECTIVE_CONFIG:-}"
}

_security_effective_value_from() {
    local config="$1" key="$2"
    awk -v k="$key" '$1 == k { $1=""; sub(/^ /, ""); print; exit }' <<< "$config"
}

_security_current_ssh_ports() {
    local ports effective_ports
    effective_ports=$(awk '$1 == "port" { print $2 }' <<< "${SSHD_EFFECTIVE_CONFIG:-}" \
        | sort -n -u \
        | tr '\n' ' ' \
        | sed 's/[[:space:]]*$//')
    if [[ -n "$effective_ports" ]]; then
        echo "$effective_ports"
        return
    fi

    ports=$(ss -tlnp 2>/dev/null \
        | awk '/sshd|ssh/{print $4}' \
        | grep -oE '[0-9]+$' \
        | sort -n -u \
        | tr '\n' ' ' \
        | sed 's/[[:space:]]*$//')
    [[ -n "$ports" ]] && echo "$ports" || echo "22"
}

_security_validate_ports() {
    local port
    for port in $1; do
        [[ "$port" =~ ^[0-9]+$ ]] || return 1
        (( port >= 1 && port <= 65535 )) || return 1
    done
}

_security_has_authorized_key() {
    local path
    if (( ${#SECURITY_AUTHORIZED_KEY_FILES[@]} == 0 )); then
        SECURITY_AUTHORIZED_KEY_FILES=("/root/.ssh/authorized_keys")
    fi
    for path in "${SECURITY_AUTHORIZED_KEY_FILES[@]}"; do
        [[ -s "$path" ]] && ssh-keygen -lf "$path" >/dev/null 2>&1 && return 0
    done
    return 1
}

_security_root_authorized_key_files() {
    local configured="${1:-}" entry expanded
    configured="${configured:-.ssh/authorized_keys}"

    SECURITY_AUTHORIZED_KEY_FILES=()
    for entry in $configured; do
        case "$entry" in
            AuthorizedKeysCommand*) continue ;;
            none) continue ;;
            ./*) expanded="/root/${entry#./}" ;;
            /*) expanded="$entry" ;;
            *) expanded="/root/$entry" ;;
        esac
        SECURITY_AUTHORIZED_KEY_FILES+=("$expanded")
    done

    if (( ${#SECURITY_AUTHORIZED_KEY_FILES[@]} == 0 )); then
        SECURITY_AUTHORIZED_KEY_FILES=("/root/.ssh/authorized_keys")
    fi
}

_security_primary_authorized_key_file() {
    echo "${SECURITY_AUTHORIZED_KEY_FILES[0]:-/root/.ssh/authorized_keys}"
}

_security_ensure_dropin_include() {
    local main_conf="/etc/ssh/sshd_config" first_active
    [[ -f "$main_conf" ]] || return 0

    first_active=$(awk '/^[[:space:]]*($|#)/ { next } { print; exit }' "$main_conf")
    if [[ "$first_active" =~ ^[[:space:]]*[Ii]nclude[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$) ]]; then
        return 0
    fi

    SECURITY_MAIN_CONF_BACKUP="${main_conf}.bak.$(date +%Y%m%d%H%M%S)"
    cp -f "$main_conf" "$SECURITY_MAIN_CONF_BACKUP"
    {
        echo "Include /etc/ssh/sshd_config.d/*.conf"
        sed '/^[[:space:]]*Include[[:space:]]\+\/etc\/ssh\/sshd_config\.d\/\*\.conf/I d' "$main_conf"
    } > "${main_conf}.tmp.$$"
    mv -f "${main_conf}.tmp.$$" "$main_conf"
    log_info "已在 ${main_conf} 启用 sshd_config.d drop-in"
}

_security_managed_directives() {
    cat <<'EOF'
port
pubkeyauthentication
authorizedkeysfile
authenticationmethods
permitrootlogin
passwordauthentication
kbdinteractiveauthentication
challengeresponseauthentication
hostbasedauthentication
permitemptypasswords
gssapiauthentication
usepam
clientaliveinterval
clientalivecountmax
x11forwarding
gatewayports
allowagentforwarding
allowtcpforwarding
maxauthtries
logingracetime
maxsessions
maxstartups
permittunnel
allowstreamlocalforwarding
addressfamily
listenaddress
tcpkeepalive
kexalgorithms
ciphers
macs
strictmodes
ignorerhosts
printmotd
printlastlog
banner
syslogfacility
loglevel
compression
rekeylimit
EOF
}

_security_managed_directives_regex() {
    _security_managed_directives | paste -sd'|' -
}

_security_dropin_files() {
    local dropin_dir="$1"
    [[ -d "$dropin_dir" ]] || return 0
    find "$dropin_dir" -maxdepth 1 -type f -name "*.conf" -print 2>/dev/null | sort
}

_security_dropin_conflicts() {
    local target="$1" dropin_dir file keys
    dropin_dir=$(dirname "$target")
    keys=$(_security_managed_directives_regex)

    while IFS= read -r file; do
        [[ "$file" == "$target" ]] && continue
        awk -v keys="$keys" '
            BEGIN {
                split(keys, items, "|")
                for (i in items) managed[items[i]] = 1
            }
            /^[[:space:]]*($|#)/ { next }
            tolower($1) == "match" { exit }
            /^[[:space:]]*[Ii]nclude[[:space:]]+\/etc\/crypto-policies\// {
                print FILENAME ":" FNR ": " $0
                next
            }
            {
                key = tolower($1)
                if (managed[key]) {
                    print FILENAME ":" FNR ": " $0
                }
            }
        ' "$file"
    done < <(_security_dropin_files "$dropin_dir")
}

_security_comment_conflicting_dropins() {
    local target="$1" dropin_dir file keys tmp changed total=0
    dropin_dir=$(dirname "$target")
    keys=$(_security_managed_directives_regex)

    while IFS= read -r file; do
        [[ "$file" == "$target" ]] && continue
        changed=0
        tmp="${file}.tmp.$$"
        awk -v keys="$keys" '
            BEGIN {
                split(keys, items, "|")
                for (i in items) managed[items[i]] = 1
            }
            /^[[:space:]]*($|#)/ { print; next }
            tolower($1) == "match" {
                print
                in_match = 1
                next
            }
            in_match { print; next }
            /^[[:space:]]*[Ii]nclude[[:space:]]+\/etc\/crypto-policies\// {
                print "# disabled by xray-nginx-deploy security module: " $0
                changed = 1
                next
            }
            {
                key = tolower($1)
                if (managed[key]) {
                    print "# disabled by xray-nginx-deploy security module: " $0
                    changed = 1
                    next
                }
                print
            }
            END { exit changed ? 10 : 0 }
        ' "$file" > "$tmp" || changed=$?

        if [[ "$changed" == "10" ]]; then
            local backup
            backup="${file}.bak.$(date +%Y%m%d%H%M%S)"
            cp -f "$file" "$backup"
            mv -f "$tmp" "$file"
            SECURITY_MODIFIED_DROPINS+=("${file}|${backup}")
            log_info "已注释冲突项: ${file}"
            total=$((total + 1))
        else
            rm -f "$tmp"
        fi
    done < <(_security_dropin_files "$dropin_dir")

    (( total > 0 )) && log_info "已处理 ${total} 个 SSH drop-in 配置文件"
}

_security_restore_modified_dropins() {
    local item file backup
    for item in "${SECURITY_MODIFIED_DROPINS[@]:-}"; do
        file=${item%%|*}
        backup=${item#*|}
        [[ -f "$backup" ]] || continue
        cp -f "$backup" "$file"
        log_warn "已恢复 SSH drop-in 备份: ${file}"
    done
    if [[ -n "${SECURITY_MAIN_CONF_BACKUP:-}" && -f "$SECURITY_MAIN_CONF_BACKUP" ]]; then
        cp -f "$SECURITY_MAIN_CONF_BACKUP" /etc/ssh/sshd_config
        log_warn "已恢复 /etc/ssh/sshd_config 备份"
    fi
}

_security_latest_backup() {
    local pattern="$1" latest=""
    while IFS= read -r backup; do
        latest="$backup"
        break
    done < <(find "$(dirname "$pattern")" -maxdepth 1 -type f -name "$(basename "$pattern")" -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn \
        | awk '{print $2}')
    [[ -n "$latest" ]] && echo "$latest"
}

_security_effective_ports_match() {
    local effective="$1" expected="$2" effective_ports expected_ports
    effective_ports=$(awk '$1 == "port" { print $2 }' <<< "$effective" \
        | sort -n -u \
        | tr '\n' ' ' \
        | sed 's/[[:space:]]*$//')
    expected_ports=$(printf '%s\n' "$expected" \
        | tr ' ' '\n' \
        | sort -n -u \
        | tr '\n' ' ' \
        | sed 's/[[:space:]]*$//')
    [[ "$effective_ports" == "$expected_ports" ]]
}

_security_require_effective_value() {
    local effective="$1" key="$2" expected="$3" actual
    actual=$(_security_effective_value_from "$effective" "$key")
    if [[ "$actual" != "$expected" ]]; then
        log_error "SSH 生效配置不符合预期: ${key}=${actual:-missing}，期望 ${expected}"
        return 1
    fi
}

_security_verify_effective_config() {
    local effective="$1" ssh_ports="$2" root_login="$3" allow_forward="$4" gateway_ports="$5"
    local permit_tunnel="$6" alive_interval="$7" crypto_mode="$8" expected_kex="${9:-curve25519-sha256,diffie-hellman-group16-sha512}"

    _security_effective_ports_match "$effective" "$ssh_ports" || {
        log_error "SSH 生效端口不符合预期: ${ssh_ports}"
        return 1
    }
    # 'without-password' is a legacy alias for 'prohibit-password'; normalize before comparing
    local actual_root_login normalized_expected
    actual_root_login=$(_security_effective_value_from "$effective" "permitrootlogin")
    [[ "$actual_root_login" == "without-password" ]] && actual_root_login="prohibit-password"
    normalized_expected="$root_login"
    [[ "$normalized_expected" == "without-password" ]] && normalized_expected="prohibit-password"
    if [[ "$actual_root_login" != "$normalized_expected" ]]; then
        log_error "SSH 生效配置不符合预期: permitrootlogin=${actual_root_login:-missing}，期望 ${normalized_expected}"
        return 1
    fi
    _security_require_effective_value "$effective" "passwordauthentication" "no" || return 1
    _security_require_effective_value "$effective" "kbdinteractiveauthentication" "no" || return 1
    _security_require_effective_value "$effective" "pubkeyauthentication" "yes" || return 1
    _security_require_effective_value "$effective" "authenticationmethods" "publickey" || return 1
    _security_require_effective_value "$effective" "clientaliveinterval" "$alive_interval" || return 1
    _security_require_effective_value "$effective" "clientalivecountmax" "10" || return 1
    _security_require_effective_value "$effective" "allowtcpforwarding" "$allow_forward" || return 1
    _security_require_effective_value "$effective" "allowagentforwarding" "$allow_forward" || return 1
    _security_require_effective_value "$effective" "gatewayports" "$gateway_ports" || return 1
    _security_require_effective_value "$effective" "permittunnel" "$permit_tunnel" || return 1
    _security_require_effective_value "$effective" "allowstreamlocalforwarding" "no" || return 1
    _security_require_effective_value "$effective" "compression" "no" || return 1
    # sshd -T normalizes RekeyLimit to bytes+seconds: 1G 1h -> 1073741824 3600
    _security_require_effective_value "$effective" "rekeylimit" "1073741824 3600" || return 1
    _security_require_effective_value "$effective" "maxauthtries" "3" || return 1
    _security_require_effective_value "$effective" "logingracetime" "30" || return 1
    _security_require_effective_value "$effective" "maxsessions" "3" || return 1
    _security_require_effective_value "$effective" "maxstartups" "10:30:60" || return 1
    _security_require_effective_value "$effective" "strictmodes" "yes" || return 1
    [[ "$crypto_mode" == "modern" ]] || return 0
    _security_require_effective_value "$effective" "kexalgorithms" "$expected_kex" || return 1
    _security_require_effective_value "$effective" "ciphers" "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com" || return 1
    _security_require_effective_value "$effective" "macs" "hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com" || return 1
}

_security_ports_listening() {
    local ssh_ports="$1" port listening
    listening=$(ss -tln 2>/dev/null || true)
    for port in $ssh_ports; do
        if ! awk -v p="$port" '$4 ~ ":" p "$" { found = 1 } END { exit found ? 0 : 1 }' <<< "$listening"; then
            log_error "SSH 重启后未检测到端口 ${port} 正在监听"
            return 1
        fi
    done
}

_security_restore_security_dropin() {
    local dropin="$1" latest_backup
    latest_backup=$(_security_latest_backup "${dropin}.bak.*")
    if [[ -n "$latest_backup" ]]; then
        cp -f "$latest_backup" "$dropin"
    else
        rm -f "$dropin"
    fi
}

_security_apply_crypto_policy() {
    # 不再修改系统全局 crypto-policy；modern 算法在 drop-in 里显式写
    return 1
}

_security_restore_crypto_policy() {
    [[ -z "${SECURITY_CRYPTO_POLICY_BACKUP:-}" ]] && return 0
    command -v update-crypto-policies >/dev/null 2>&1 || return 0
    update-crypto-policies --set "$SECURITY_CRYPTO_POLICY_BACKUP" 2>/dev/null || true
    log_warn "已恢复系统 crypto-policy: ${SECURITY_CRYPTO_POLICY_BACKUP}"
    SECURITY_CRYPTO_POLICY_BACKUP=""
}

_security_key_valid() {
    local key type keydata
    key=$(printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [[ -z "$key" ]] && return 1
    # 支持选项前缀: from="1.2.3.4" ssh-ed25519 AAAA...
    type=""; keydata=""
    local -a _fields; read -ra _fields <<< "$key"
    local _i
    for ((_i=0; _i<${#_fields[@]}; _i++)); do
        case "${_fields[$_i]}" in
            ssh-ed25519|sk-ssh-ed25519@openssh.com|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa|ssh-dss|sk-*@openssh.com)
                type="${_fields[$_i]}"; keydata="${_fields[$((_i+1))]:-}"; break ;;
        esac
    done
    [[ -z "$type" ]] && return 1
    [[ ${#keydata} -lt 40 ]] && return 1
    case "$type" in
        ssh-ed25519|sk-ssh-ed25519@openssh.com) ;;
        ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
        sk-ecdsa-sha2-nistp256@openssh.com) ;;
        ssh-rsa) log_warn "检测到 ssh-rsa；建议改用 ED25519 新密钥" ;;
        ssh-dss) log_warn "ssh-dss 已不安全，强烈建议更换 ED25519 密钥" ;;
        *) return 1 ;;
    esac
    SECURITY_KEY_TYPE="$type"
    return 0
}

_security_key_user_home() {
    local user="$1" home
    if command -v getent >/dev/null 2>&1; then
        home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6)
    fi
    [[ -z "$home" ]] && home=$(awk -F: -v u="$user" '$1==u{print $6;exit}' /etc/passwd 2>/dev/null)
    if [[ -z "$home" ]]; then
        [[ "$user" == "root" ]] && home="/root" || home="/home/$user"
    fi
    echo "$home"
}

_security_key_file_for() {
    local user="$1" home pattern entry
    home=$(_security_key_user_home "$user")
    pattern=""
    [[ -n "${SSHD_EFFECTIVE_CONFIG:-}" ]] && pattern=$(_security_sshd_effective_value "authorizedkeysfile")
    [[ -z "$pattern" ]] && pattern=".ssh/authorized_keys"
    entry=$(awk '{print $1}' <<< "$pattern")
    entry="${entry//%u/$user}"
    entry="${entry//%h/$home}"
    entry="${entry//%H/$home}"
    case "$entry" in
        /*) echo "$entry" ;;
        ./*) echo "${home}/${entry#./}" ;;
        *) echo "${home}/${entry}" ;;
    esac
}

_security_key_ensure_dir() {
    local key_file="$1" user="${2:-root}" key_dir
    key_dir=$(dirname "$key_file")
    mkdir -p "$key_dir"
    chmod 700 "$key_dir"
    [[ -f "$key_file" ]] || touch "$key_file"
    chmod 600 "$key_file"
    if [[ "$user" != "root" ]]; then
        chown "$user:" "$key_dir" "$key_file" 2>/dev/null || true
    fi
    command -v restorecon >/dev/null 2>&1 \
        && restorecon -v "$key_dir" "$key_file" 2>/dev/null || true
}

_security_key_list() {
    local key_file="$1" i=0 line ktype kcomment kfp tmpf
    if [[ ! -s "$key_file" ]]; then
        log_info "（无授权公钥）"
        return 0
    fi
    tmpf=$(mktemp)
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        (( i++ ))
        ktype=$(awk '{print $1}' <<< "$line")
        kcomment=$(awk 'NF>=3{for(j=3;j<=NF;j++) printf "%s%s",$j,(j<NF?" ":""); print ""}' <<< "$line")
        kfp=$(printf '%s\n' "$line" > "$tmpf" && ssh-keygen -lf "$tmpf" 2>/dev/null | awk '{print $2}' || echo "?")
        printf "  %2d. %-13s  %-16s  %s\n" "$i" "$ktype" "${kcomment:-（无注释）}" "${kfp}"
    done < "$key_file"
    rm -f "$tmpf"
}

_security_key_append() {
    local key_file="$1" key="$2" user="${3:-root}"
    _security_key_ensure_dir "$key_file" "$user"
    if grep -qxF "$key" "$key_file" 2>/dev/null; then
        log_info "该公钥已存在，跳过追加"
        return 0
    fi
    # 文件末尾缺换行时直接追加会把新钥拼到上一行注释里 (实测发生过)
    if [[ -s "$key_file" && -n "$(tail -c 1 "$key_file")" ]]; then
        printf '\n' >> "$key_file"
    fi
    printf '%s\n' "$key" >> "$key_file"
    log_info "公钥已追加 → ${key_file}"
}

_security_key_replace() {
    local key_file="$1" key="$2" user="${3:-root}" backup
    _security_key_ensure_dir "$key_file" "$user"
    if [[ -s "$key_file" ]]; then
        backup="${key_file}.bak.$(date +%Y%m%d%H%M%S)"
        cp -f "$key_file" "$backup"
        log_info "已备份原文件 → ${backup}"
    fi
    printf '%s\n' "$key" > "$key_file"
    log_info "authorized_keys 已替换 → ${key_file}"
}

_security_key_delete() {
    local key_file="$1"
    local count=0 line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        (( count++ ))
    done < "$key_file"
    if (( count == 0 )); then
        log_info "（无授权公钥可删）"
        return 0
    fi
    local sel
    read -rp "输入要删除的公钥序号 [1-${count}，q 取消]: " sel
    if [[ "${sel,,}" == "q" || -z "$sel" ]]; then
        log_info "已取消"
        return 0
    fi
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > count )); then
        log_error "序号无效: ${sel}"
        return 1
    fi
    local lineno=0 idx=0 target_lineno=0 target_content=""
    while IFS= read -r line; do
        (( lineno++ ))
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        (( idx++ ))
        if (( idx == sel )); then
            target_lineno=$lineno
            target_content="$line"
            break
        fi
    done < "$key_file"
    local ktype kcomment
    ktype=$(awk '{print $1}' <<< "$target_content")
    kcomment=$(awk 'NF>=3{for(j=3;j<=NF;j++) printf "%s%s",$j,(j<NF?" ":""); print ""}' <<< "$target_content")
    if (( count == 1 )); then
        log_warn "这是最后一个授权公钥，删除后将无法用密钥登录，请确认有其他登录方式"
    fi
    log_warn "将删除: ${ktype} ${kcomment:-（无注释）}"
    local confirm
    read -rp "确认删除？[y/N]: " confirm
    if [[ "${confirm,,}" != "y" ]]; then
        log_info "已取消"
        return 0
    fi
    local backup="${key_file}.bak.$(date +%Y%m%d%H%M%S)"
    cp -f "$key_file" "$backup"
    log_info "已备份原文件 → ${backup}"
    sed -i "${target_lineno}d" "$key_file"
    log_info "已删除第 ${sel} 个公钥 → ${key_file}"
}

_security_add_authorized_key_interactive() {
    local key key_file
    key_file=$(_security_primary_authorized_key_file)

    echo ""
    log_warn "未检测到 root 可用 SSH 公钥。"
    log_info "将写入: ${key_file}"
    read -rp "是否现在粘贴一个 SSH 公钥？[y/N]: " add_key
    [[ "${add_key,,}" != "y" ]] && return 1

    echo "请粘贴单行公钥（推荐 ssh-ed25519 AAAA... comment）："
    read -r key
    if ! _security_key_valid "$key"; then
        log_error "公钥格式看起来不正确，已取消写入"
        return 1
    fi
    _security_key_append "$key_file" "$key"
}


_security_rollback_all() {
    local dropin="$1" service="$2"
    _security_restore_security_dropin "$dropin"
    _security_restore_modified_dropins
    if [[ -n "${SECURITY_MAIN_CONF_BACKUP:-}" && -f "$SECURITY_MAIN_CONF_BACKUP" ]]; then
        cp -f "$SECURITY_MAIN_CONF_BACKUP" /etc/ssh/sshd_config
    fi
    _security_restore_crypto_policy
    _security_restart_ssh "$service" 2>/dev/null || true
}

run_security_ssh() {
    log_step "========== SSH 登录安全检查与加固 =========="

    local service current_ports ssh_ports root_login allow_forward gateway_ports permit_tunnel alive_interval
    local crypto_mode effective_after
    local current_root_login current_password_auth current_pubkey_auth current_auth_keys
    local current_allow_forward current_gateway_ports current_permit_tunnel current_alive_interval conflicts
    service=$(_security_ssh_service)
    SSHD_EFFECTIVE_CONFIG=$(_security_sshd_effective_config || true)
    current_ports=$(_security_current_ssh_ports)
    current_root_login=$(_security_sshd_effective_value "permitrootlogin")
    current_password_auth=$(_security_sshd_effective_value "passwordauthentication")
    current_pubkey_auth=$(_security_sshd_effective_value "pubkeyauthentication")
    current_auth_keys=$(_security_sshd_effective_value "authorizedkeysfile")
    current_allow_forward=$(_security_sshd_effective_value "allowtcpforwarding")
    current_gateway_ports=$(_security_sshd_effective_value "gatewayports")
    current_permit_tunnel=$(_security_sshd_effective_value "permittunnel")
    current_alive_interval=$(_security_sshd_effective_value "clientaliveinterval")
    _security_root_authorized_key_files "$current_auth_keys"

    echo ""
    log_info "SSH 服务: ${service}.service"
    log_info "当前监听端口: ${current_ports}"
    log_info "当前 root 登录策略: ${current_root_login:-unknown}"
    log_info "当前密码登录: ${current_password_auth:-unknown} | 公钥登录: ${current_pubkey_auth:-unknown}"
    log_info "当前 AuthorizedKeysFile: ${current_auth_keys:-.ssh/authorized_keys}"
    log_info "root 密钥检查路径: ${SECURITY_AUTHORIZED_KEY_FILES[*]}"
    read -rp "SSH 端口（多个用空格分隔）[默认: ${current_ports}]: " ssh_ports
    ssh_ports="${ssh_ports:-$current_ports}"
    if ! _security_validate_ports "$ssh_ports"; then
        log_error "SSH 端口格式无效: ${ssh_ports}"
        return 1
    fi

    if ! _security_has_authorized_key; then
        _security_add_authorized_key_interactive || {
            log_warn "没有确认可用 SSH 公钥，本次不会禁用密码登录或重启 sshd。"
            save_state "SSH_PORTS" "$ssh_ports"
            save_state "CONF_SECURITY_SSH" "0"
            return 0
        }
    fi

    if ! _security_has_authorized_key; then
        log_warn "authorized_keys 仍为空，本次不会写入加固配置。"
        save_state "SSH_PORTS" "$ssh_ports"
        save_state "CONF_SECURITY_SSH" "0"
        return 0
    fi

    echo ""
    echo "Root 登录策略:"
    echo "  1. prohibit-password（推荐，仅允许密钥登录）"
    echo "  2. no（完全禁止 root 登录）"
    echo "  3. 保持当前值 (${current_root_login:-prohibit-password})"
    read -rp "输入序号 [1-3，默认 1]: " root_choice
    case "${root_choice:-1}" in
        2) root_login="no" ;;
        3) root_login="${current_root_login:-prohibit-password}" ;;
        *) root_login="prohibit-password" ;;
    esac

    if [[ "$root_login" == "no" ]]; then
        local _has_admin=0 _u _home
        while IFS=: read -r _u _ _uid _ _home _; do
            [[ "$_u" == "root" || "$_uid" -lt 1000 ]] && continue
            id -nG "$_u" 2>/dev/null | grep -qwE 'sudo|wheel' || continue
            local _kf; _kf=$(_security_key_file_for "$_u")
            if [[ -f "$_kf" ]] && ssh-keygen -lf "$_kf" >/dev/null 2>&1; then
                _has_admin=1; break
            fi
        done < /etc/passwd
        if [[ $_has_admin -eq 0 ]]; then
            log_error "root_login=no 但没有可用的非 root 管理员（需 sudo/wheel 组 + 可解析的 authorized_keys），拒绝继续"
            return 1
        fi
    fi
    if [[ "$(stat -c %a /root/.ssh 2>/dev/null)" != "700" ]] || \
       [[ "$(stat -c %a /root/.ssh/authorized_keys 2>/dev/null)" != "600" ]] || \
       [[ "$(stat -c %U /root/.ssh/authorized_keys 2>/dev/null)" != "root" ]]; then
        log_error "/root/.ssh 权限不正确（需目录 700、authorized_keys 600 属主 root），请先修复"
        return 1
    fi

    echo ""
    echo "SSH 转发设置:"
    echo "  1. 全部关闭（推荐，代理 VPS 不需要转发）"
    echo "  2. 逐项设置"
    read -rp "输入序号 [1-2，默认 1]: " forward_mode
    case "${forward_mode:-1}" in
        2)
            read -rp "是否允许 TCP/Agent 转发？[y/N/keep]: " forward_choice
            case "${forward_choice,,}" in
                y) allow_forward="yes" ;;
                keep|k) allow_forward="${current_allow_forward:-yes}" ;;
                *) allow_forward="no" ;;
            esac

            read -rp "是否允许远程转发绑定非 loopback？[y/N/keep]: " gateway_choice
            case "${gateway_choice,,}" in
                y) gateway_ports="yes" ;;
                keep|k) gateway_ports="${current_gateway_ports:-no}" ;;
                *) gateway_ports="no" ;;
            esac

            read -rp "是否允许 SSH tun 隧道？[y/N/keep]: " tunnel_choice
            case "${tunnel_choice,,}" in
                y) permit_tunnel="yes" ;;
                keep|k) permit_tunnel="${current_permit_tunnel:-no}" ;;
                *) permit_tunnel="no" ;;
            esac
            ;;
        *)
            allow_forward="no"
            gateway_ports="no"
            permit_tunnel="no"
            log_info "SSH 转发已全部关闭"
            ;;
    esac

    # 0 = 禁用服务端保活探测（sshd 默认）。多 WAN/NAT 环境下空闲映射过期后
    # 探测无回应会被误判客户端死亡而断线，故 0 必须可选；非 0 时至少 30。
    while true; do
        read -rp "ClientAliveInterval 秒数（0=禁用探测）[默认: ${current_alive_interval:-0}]: " alive_interval
        alive_interval="${alive_interval:-${current_alive_interval:-0}}"
        if [[ "$alive_interval" =~ ^[0-9]+$ ]] && (( alive_interval == 0 || alive_interval >= 30 )); then
            break
        fi
        log_error "ClientAliveInterval 必须是 0（禁用）或 >= 30 的数字，请重新输入"
    done

    echo ""
    echo "SSH 加密算法模式:"
    echo "  1. modern（推荐，现代高性能算法，旧客户端可能不兼容）"
    echo "  2. compatible（使用系统默认算法，兼容性更好）"
    read -rp "输入序号 [1-2，默认 1]: " crypto_choice
    case "${crypto_choice:-1}" in
        2) crypto_mode="compatible" ;;
        *) crypto_mode="modern" ;;
    esac

    local _kex="curve25519-sha256,diffie-hellman-group16-sha512" _supported
    _supported=$(ssh -Q kex 2>/dev/null || true)
    grep -qx "sntrup761x25519-sha512@openssh.com" <<<"$_supported" && _kex="sntrup761x25519-sha512@openssh.com,${_kex}"
    grep -qx "mlkem768x25519-sha256" <<<"$_supported" && _kex="mlkem768x25519-sha256,${_kex}"

    if [[ -z "$(ip -4 addr show scope global 2>/dev/null)" ]]; then
        log_error "本机没有全局 IPv4 地址，AddressFamily inet 会导致无法连接，拒绝继续"
        return 1
    fi

    local dropin_dir="/etc/ssh/sshd_config.d"
    local dropin="${dropin_dir}/10-xray-deploy-security.conf"
    SECURITY_MODIFIED_DROPINS=()
    SECURITY_MAIN_CONF_BACKUP=""
    SECURITY_CRYPTO_POLICY_BACKUP=""
    SECURITY_USE_CRYPTO_POLICY=0
    if [[ "$crypto_mode" == "modern" ]] && _security_apply_crypto_policy "DEFAULT:NO-SHA1"; then
        SECURITY_USE_CRYPTO_POLICY=1
    fi
    mkdir -p "$dropin_dir"
    _security_ensure_dropin_include
    if grep -qE '^[[:space:]]*(Port|ListenAddress)[[:space:]]' /etc/ssh/sshd_config 2>/dev/null; then
        if [[ -z "${SECURITY_MAIN_CONF_BACKUP:-}" ]]; then
            SECURITY_MAIN_CONF_BACKUP="/etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)"
            cp -f /etc/ssh/sshd_config "$SECURITY_MAIN_CONF_BACKUP"
        fi
        log_warn "主配置存在未注释的 Port/ListenAddress（会与 drop-in 叠加），已备份并注释:"
        grep -nE '^[[:space:]]*(Port|ListenAddress)[[:space:]]' /etc/ssh/sshd_config
        sed -i -E 's/^([[:space:]]*(Port|ListenAddress)[[:space:]])/# xray-deploy commented: \1/' /etc/ssh/sshd_config
    fi

    conflicts=$(_security_dropin_conflicts "$dropin")
    if [[ -n "$conflicts" ]]; then
        echo ""
        log_warn "检测到 sshd_config.d 中存在与本模块冲突的指令，将自动注销这些配置项并备份原文件。"
        printf '%s\n' "$conflicts"
        _security_comment_conflicting_dropins "$dropin"
    fi

    [[ -f "$dropin" ]] && cp -f "$dropin" "${dropin}.bak.$(date +%Y%m%d%H%M%S)"

    {
        echo "# Auto-generated by xray-nginx-deploy security module"
        for port in $ssh_ports; do
            echo "Port ${port}"
        done
        echo "AddressFamily inet"
        echo "ListenAddress 0.0.0.0"
        echo "PubkeyAuthentication yes"
        echo "AuthorizedKeysFile ${current_auth_keys:-.ssh/authorized_keys}"
        echo "AuthenticationMethods publickey"
        echo "PermitRootLogin ${root_login}"
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
        echo "ChallengeResponseAuthentication no"
        echo "HostbasedAuthentication no"
        echo "PermitEmptyPasswords no"
        echo "GSSAPIAuthentication no"
        echo "UsePAM yes"
        echo "ClientAliveInterval ${alive_interval}"
        echo "ClientAliveCountMax 10"
        echo "X11Forwarding no"
        echo "GatewayPorts ${gateway_ports}"
        echo "AllowAgentForwarding ${allow_forward}"
        echo "AllowTcpForwarding ${allow_forward}"
        echo "MaxAuthTries 3"
        echo "LoginGraceTime 30"
        echo "MaxSessions 3"
        echo "MaxStartups 10:30:60"
        echo "PermitTunnel ${permit_tunnel}"
        echo "AllowStreamLocalForwarding no"
        echo "Compression no"
        echo "RekeyLimit 1G 1h"
        echo "StrictModes yes"
        echo "IgnoreRhosts yes"
        echo "TCPKeepAlive yes"
        echo "PrintMotd no"
        echo "PrintLastLog yes"
        echo "Banner none"
        if [[ "$crypto_mode" == "modern" ]]; then
            echo "KexAlgorithms ${_kex}"
            echo "Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com"
            echo "MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com"
        fi
        echo "SyslogFacility AUTHPRIV"
        echo "LogLevel VERBOSE"
    } > "$dropin"

    log_info "已写入 ${dropin}"
    log_step "验证 SSH 配置语法..."
    if ! _security_sshd_config_test; then
        log_error "SSH 配置验证失败，已恢复备份（如存在）"
        _security_restore_security_dropin "$dropin"
        _security_restore_modified_dropins
        _security_restore_crypto_policy
        return 1
    fi

    log_step "验证 SSH 生效配置..."
    effective_after=$(_security_sshd_effective_config || true)
    if [[ -z "$effective_after" ]] || ! _security_verify_effective_config "$effective_after" "$ssh_ports" "$root_login" "$allow_forward" "$gateway_ports" "$permit_tunnel" "$alive_interval" "$crypto_mode" "$_kex"; then
        log_error "SSH 生效配置验证失败，已恢复备份（如存在）"
        _security_restore_security_dropin "$dropin"
        _security_restore_modified_dropins
        _security_restore_crypto_policy
        return 1
    fi

    echo ""
    log_warn "不要关闭当前 SSH 会话。重启后请新开终端测试端口: ${ssh_ports}"
    read -rp "确认现在重启 SSH 服务？[y/N]: " restart_ssh
    if [[ "${restart_ssh,,}" != "y" ]]; then
        log_warn "未重启 SSH，回滚所有改动（不留未验证配置）"
        _security_rollback_all "$dropin" "$service"
        save_state "CONF_SECURITY_SSH" "0"
        return 0
    fi

    # 防火墙已启用且端口变化：重启 ssh 前先放行新端口（新旧并存，确认后移除旧）
    local _fw_old_ports="" _fw_changed=0
    if [[ "$(get_state CONF_FIREWALL 0)" == "1" && "$ssh_ports" != "$current_ports" ]]; then
        _fw_old_ports=$(get_state "FIREWALL_SSH_PORTS" "")
        [[ -z "$_fw_old_ports" ]] && _fw_old_ports=$(get_state "SSH_PORTS" "")
        [[ -z "$_fw_old_ports" ]] && _fw_old_ports="$current_ports"
        local _merged
        _merged=$(echo "$_fw_old_ports $ssh_ports" | tr ' ' '\n' | sort -nu | tr '\n' ' ' | sed 's/ $//')
        save_state "FIREWALL_SSH_PORTS" "$_merged"
        _fw_changed=1
        if ! { load_module firewall 2>/dev/null && firewall_refresh_from_state; }; then
            log_error "防火墙刷新失败，回滚 SSH 配置（未重启 ssh）"
            save_state "FIREWALL_SSH_PORTS" "$_fw_old_ports"
            _security_rollback_all "$dropin" "$service"
            load_module firewall 2>/dev/null && firewall_refresh_from_state || true
            return 1
        fi
    fi

    if ! _security_restart_ssh "$service"; then
        log_error "SSH 重启失败"
        _security_rollback_all "$dropin" "$service"
        [[ "$_fw_changed" == "1" ]] && { save_state "FIREWALL_SSH_PORTS" "$_fw_old_ports"; load_module firewall 2>/dev/null && firewall_refresh_from_state || true; }
        return 1
    fi
    if ! _security_ports_listening "$ssh_ports"; then
        _security_rollback_all "$dropin" "$service"
        [[ "$_fw_changed" == "1" ]] && { save_state "FIREWALL_SSH_PORTS" "$_fw_old_ports"; load_module firewall 2>/dev/null && firewall_refresh_from_state || true; }
        return 1
    fi

    trap '_security_rollback_all "$dropin" "$service" >/dev/null 2>&1; if [[ "${_fw_changed:-0}" == "1" ]]; then save_state "FIREWALL_SSH_PORTS" "$_fw_old_ports"; load_module firewall 2>/dev/null && firewall_refresh_from_state >/dev/null 2>&1; fi; exit 129' HUP
    echo ""
    if [[ "$root_login" == "no" ]]; then
        log_warn "请用管理员用户新开终端登录，并执行 sudo -v 成功后，60 秒内输入 yes 确认，超时自动回滚"
    else
        log_warn "请新开终端登录验证（端口: ${ssh_ports}），60 秒内输入 yes 确认，超时自动回滚"
    fi
    local _confirm=""
    read -t 60 -rp "确认新连接正常请输入 yes: " _confirm || true
    trap - HUP
    if [[ "$_confirm" != "yes" ]]; then
        log_warn "未确认，回滚 SSH 配置..."
        _security_rollback_all "$dropin" "$service"
        [[ "$_fw_changed" == "1" ]] && { save_state "FIREWALL_SSH_PORTS" "$_fw_old_ports"; load_module firewall 2>/dev/null && firewall_refresh_from_state || true; }
        return 1
    fi
    # 确认通过后防火墙只留新端口
    if [[ "$_fw_changed" == "1" ]]; then
        save_state "FIREWALL_SSH_PORTS" "$ssh_ports"
        load_module firewall 2>/dev/null && firewall_refresh_from_state || true
    fi

    save_state "SSH_PORTS" "$ssh_ports"
    save_state "SSH_ROOT_LOGIN" "$root_login"
    save_state "SSH_ALLOW_FORWARD" "$allow_forward"
    save_state "SSH_GATEWAY_PORTS" "$gateway_ports"
    save_state "SSH_PERMIT_TUNNEL" "$permit_tunnel"
    save_state "SSH_CLIENT_ALIVE_INTERVAL" "$alive_interval"
    save_state "SSH_CRYPTO_MODE" "$crypto_mode"
    save_state "SSH_AUTHORIZED_KEYS_FILE" "$(_security_primary_authorized_key_file)"
    save_state "CONF_SECURITY_SSH" "1"

    log_info "SSH 已重启。请立即用新终端测试: ssh -p $(awk '{print $1}' <<< "$ssh_ports") root@<服务器IP>"
    log_info "========== SSH 登录安全检查与加固完成 =========="
}

run_security_keys() {
    log_step "========== SSH 公钥管理 =========="
    [[ -z "${SSHD_EFFECTIVE_CONFIG:-}" ]] && SSHD_EFFECTIVE_CONFIG=$(_security_sshd_effective_config || true)

    echo ""
    local target_user key_file
    read -rp "管理哪个用户的公钥？[默认: root]: " target_user
    target_user="${target_user:-root}"

    local user_exists=0
    if command -v getent >/dev/null 2>&1; then
        getent passwd "$target_user" >/dev/null 2>&1 && user_exists=1
    else
        grep -q "^${target_user}:" /etc/passwd 2>/dev/null && user_exists=1
    fi
    if (( user_exists == 0 )); then
        log_error "用户 ${target_user} 不存在"
        return 1
    fi

    key_file=$(_security_key_file_for "$target_user")
    log_info "公钥文件: ${key_file}"

    echo ""
    log_info "当前已授权公钥:"
    _security_key_list "$key_file"

    echo ""
    echo "操作:"
    echo "  a. 追加公钥（自动去重）"
    echo "  d. 删除公钥（按序号删除，自动备份）"
    echo "  r. 替换（备份原文件后重写）"
    echo "  q. 返回"
    read -rp "请选择 [a/d/r/q]: " key_action
    echo ""

    case "${key_action,,}" in
        a|r)
            echo "请粘贴单行公钥（ssh-ed25519 / ecdsa-sha2-nistp* / ssh-rsa）："
            read -r new_key
            if ! _security_key_valid "$new_key"; then
                log_error "公钥格式不正确（期望: TYPE AAAA... [comment]），已取消"
                return 1
            fi
            if [[ "${key_action,,}" == "a" ]]; then
                _security_key_append "$key_file" "$new_key" "$target_user"
            else
                _security_key_replace "$key_file" "$new_key" "$target_user"
            fi
            echo ""
            log_info "操作后 authorized_keys:"
            _security_key_list "$key_file"
            ;;
        d)
            _security_key_delete "$key_file"
            echo ""
            log_info "操作后 authorized_keys:"
            _security_key_list "$key_file"
            ;;
        q|Q) return 0 ;;
        *) log_warn "无效选择，已取消"; return 0 ;;
    esac

    log_info "========== SSH 公钥管理完成 =========="
}
