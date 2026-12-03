#!/usr/bin/env bash
# =============================================================================
#  Caddy 反向代理管理脚本  (fnOS / Debian)
#
#  默认目录: 脚本所在目录（可用 CADDY_BASE 覆盖，例如 /vol2/1000/caddy）
#  用法:     sudo bash /vol2/1000/caddy/caddy.sh
#
#  设计:
#    - Caddy 用官方 apt 源安装，systemd 服务名 caddy
#    - 主配置 Caddyfile 只放全局项，每个反代一个文件放在 sites/
#    - 停用的反代移到 sites-disabled/，不会被 Caddy 加载
#    - 所有证书/状态在 data/，访问日志在 logs/，改前备份在 backup/
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)"
BASE_DIR="${CADDY_BASE:-$SCRIPT_DIR}"
CONF="$BASE_DIR/Caddyfile"
SITES_DIR="$BASE_DIR/sites"
DISABLED_DIR="$BASE_DIR/sites-disabled"
DATA_DIR="$BASE_DIR/data"
LOG_DIR="$BASE_DIR/logs"
BACKUP_DIR="$BASE_DIR/backup"
SERVICE="caddy"
DROPIN_DIR="/etc/systemd/system/caddy.service.d"
DROPIN="$DROPIN_DIR/10-fnos.conf"
NAS_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$NAS_IP" ]] || NAS_IP="127.0.0.1"

CADDY_BIN="$(command -v caddy 2>/dev/null || true)"
BA_DIRECTIVE="basic_auth"

# ---- 颜色 -------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[36m'
    C_BOLD=$'\033[1m'
else
    C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""
fi

ok()   { printf '%s[OK]%s %s\n'   "$C_GREEN"  "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n'    "$C_YELLOW" "$C_RESET" "$*"; }
err()  { printf '%s[错误]%s %s\n' "$C_RED"    "$C_RESET" "$*" >&2; }
info() { printf '%s[信息]%s %s\n' "$C_BLUE"   "$C_RESET" "$*"; }
step() { printf '\n%s==> %s%s\n'  "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }

pause() {
    printf '\n'
    read -rp "按回车键继续..." _ || true
}

confirm() {
    local prompt="$1" default="${2:-N}" ans
    read -rp "$prompt [${default}]: " ans || return 1
    ans="${ans:-$default}"
    [[ "$ans" =~ ^[Yy] ]]
}

ask() {
    local prompt="$1" default="${2:-}" ans
    if [[ -n "$default" ]]; then
        read -rp "$prompt [$default]: " ans || true
        printf '%s' "${ans:-$default}"
    else
        read -rp "$prompt: " ans || true
        printf '%s' "$ans"
    fi
}

# ---- root 检查（自动提权） --------------------------------------------------
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    if [[ -t 0 ]] && command -v sudo >/dev/null 2>&1; then
        exec sudo -E bash "$0" "$@"
    fi
    err "需要 root 权限，请执行: sudo bash $0"
    exit 1
fi

# ---- 基础函数 ---------------------------------------------------------------
ensure_layout() {
    mkdir -p "$SITES_DIR" "$DISABLED_DIR" "$DATA_DIR" "$LOG_DIR" "$BACKUP_DIR"
    chmod 755 "$BASE_DIR" "$SITES_DIR" "$DISABLED_DIR" "$LOG_DIR" "$BACKUP_DIR" 2>/dev/null || true
    chmod 700 "$DATA_DIR" 2>/dev/null || true
}

detect_ba_directive() {
    if [[ -n "$CADDY_BIN" ]] && "$CADDY_BIN" version 2>/dev/null | grep -qE '^v2\.(6|7)\.'; then
        BA_DIRECTIVE="basicauth"
    else
        BA_DIRECTIVE="basic_auth"
    fi
}

write_default_conf() {
    [[ -f "$CONF" ]] && return 0
    cat > "$CONF" <<EOF
# =============================================================================
# Caddy 主配置（由 caddy.sh 生成，一般不需要手动修改）
# 反代请放在 sites/ 目录，每个站点一个 .caddy 文件
# =============================================================================
{
    admin 127.0.0.1:2019

    # 证书、acme 账户等全部放在数据盘，重装系统不丢
    storage file_system {
        root $DATA_DIR
    }

    # 所有站点的默认访问日志
    log {
        output file $LOG_DIR/access.log {
            roll_size 20MiB
            roll_keep 5
        }
        level INFO
    }
}

import $SITES_DIR/*.caddy
EOF
    chmod 644 "$CONF"
}

write_placeholder() {
    compgen -G "$SITES_DIR/*.caddy" >/dev/null 2>&1 && return 0
    cat > "$SITES_DIR/_placeholder.caddy" <<'EOF'
# 占位文件：保证 sites/ 为空时 Caddyfile 的 import 依然有效，可忽略。
EOF
    chmod 644 "$SITES_DIR/_placeholder.caddy"
}

# ---- 安装 Caddy -------------------------------------------------------------
install_caddy() {
    ensure_layout
    write_default_conf
    write_placeholder

    if [[ -n "$CADDY_BIN" ]]; then
        ok "Caddy 已安装: $("$CADDY_BIN" version 2>/dev/null | head -n1)"
        setup_service
        return 0
    fi

    step "添加 Caddy 官方 apt 源"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -o Acquire::Retries=3 || { err "apt-get update 失败"; return 1; }

    # 只补装缺少的工具，避免顺带升级 NAS 上已有的 apt/curl 等基础包
    local -a need=()
    command -v curl >/dev/null 2>&1 || need+=(curl)
    command -v gpg  >/dev/null 2>&1 || need+=(gpg)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || need+=(ca-certificates)
    if [[ ${#need[@]} -gt 0 ]]; then
        apt-get install -y -qq "${need[@]}" || { err "安装依赖失败: ${need[*]}"; return 1; }
    fi

    mkdir -p /usr/share/keyrings
    if [[ ! -s /usr/share/keyrings/caddy-stable-archive-keyring.gpg ]]; then
        curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
            | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg \
            || { err "下载 Caddy GPG key 失败"; return 1; }
    fi
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
        -o /etc/apt/sources.list.d/caddy-stable.list \
        || { err "写入 Caddy apt 源失败"; return 1; }

    step "安装 Caddy"
    apt-get update -o Acquire::Retries=3 || { err "apt-get update 失败"; return 1; }
    apt-get install -y caddy || { err "安装 Caddy 失败"; return 1; }

    CADDY_BIN="$(command -v caddy 2>/dev/null || true)"
    [[ -n "$CADDY_BIN" ]] || { err "安装后找不到 caddy 命令"; return 1; }
    ok "Caddy 安装完成: $("$CADDY_BIN" version 2>/dev/null | head -n1)"
    setup_service
}

upgrade_caddy() {
    [[ -n "$CADDY_BIN" ]] || { err "Caddy 尚未安装"; return 1; }
    step "检查并升级 Caddy"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -o Acquire::Retries=3 || { err "apt-get update 失败"; return 1; }
    apt-get install -y --only-upgrade caddy || { err "升级失败"; return 1; }
    CADDY_BIN="$(command -v caddy)"
    detect_ba_directive
    ok "当前版本: $("$CADDY_BIN" version 2>/dev/null | head -n1)"
    systemctl restart "$SERVICE" 2>/dev/null || true
}

uninstall_caddy() {
    step "卸载 Caddy"
    warn "将停止并卸载 Caddy 服务；默认保留 $BASE_DIR 下的配置、证书和日志。"
    confirm "确认卸载 Caddy?" N || { info "已取消"; return 0; }

    systemctl stop "$SERVICE" 2>/dev/null || true
    systemctl disable "$SERVICE" 2>/dev/null || true
    rm -f "$DROPIN"
    rmdir "$DROPIN_DIR" 2>/dev/null || true
    systemctl daemon-reload

    export DEBIAN_FRONTEND=noninteractive
    if dpkg -s caddy >/dev/null 2>&1; then
        apt-get purge -y caddy || { err "apt 卸载 Caddy 失败"; return 1; }
    else
        info "系统里没有 caddy 包，跳过 apt 卸载"
    fi
    CADDY_BIN=""

    if confirm "是否同时移除 Caddy 官方 apt 源?" Y; then
        rm -f /etc/apt/sources.list.d/caddy-stable.list
        rm -f /usr/share/keyrings/caddy-stable-archive-keyring.gpg
        ok "已移除 Caddy apt 源"
    fi

    if confirm "是否清空配置/证书/日志（保留 caddy.sh）?" N; then
        if confirm "此操作不可恢复，确认清空 $BASE_DIR 下的数据?" N; then
            local script_name
            script_name="$(basename "$0")"
            find "$BASE_DIR" -mindepth 1 -maxdepth 1 ! -name "$script_name" -exec rm -rf {} +
            ok "已清空数据目录（${script_name} 保留）"
        else
            info "已保留数据"
        fi
    fi

    ok "Caddy 已卸载。重新安装请选菜单 1。"
}

setup_service() {
    [[ -n "$CADDY_BIN" ]] || { err "Caddy 尚未安装"; return 1; }
    ensure_layout
    write_default_conf
    write_placeholder
    detect_ba_directive
    write_readme

    step "配置 systemd 服务"
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN" <<EOF
# 由 /vol2/1000/caddy/caddy.sh 生成
# 让系统自带的 caddy.service 使用数据盘上的配置和数据目录
[Service]
User=root
Group=root
ExecStart=
ExecStart=$CADDY_BIN run --config $CONF --adapter caddyfile
ExecReload=
ExecReload=$CADDY_BIN reload --config $CONF --adapter caddyfile --force
Environment=HOME=$BASE_DIR
Environment=XDG_DATA_HOME=$DATA_DIR
Environment=XDG_CONFIG_HOME=$BASE_DIR/.config
ReadWritePaths=$BASE_DIR
UMask=0022
EOF

    systemctl daemon-reload
    systemctl enable "$SERVICE" >/dev/null 2>&1 || warn "设置开机自启失败，请检查 systemctl"
    systemctl restart "$SERVICE" || true

    if wait_ready; then
        ok "Caddy 服务已启动 (systemctl: $SERVICE)"
    else
        err "Caddy 启动失败，最近日志:"
        journalctl -u "$SERVICE" -n 30 --no-pager 2>/dev/null || true
        return 1
    fi
}

wait_ready() {
    local i
    for i in $(seq 1 15); do
        if systemctl is-active --quiet "$SERVICE" \
            && curl -fsS --max-time 2 http://127.0.0.1:2019/config/ >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

validate_conf() {
    [[ -n "$CADDY_BIN" ]] || { err "Caddy 尚未安装"; return 1; }
    local out
    if ! out="$("$CADDY_BIN" validate --config "$CONF" --adapter caddyfile 2>&1)"; then
        err "Caddyfile 校验失败:"
        printf '%s\n' "$out" >&2
        return 1
    fi
    return 0
}

reload_caddy() {
    [[ -n "$CADDY_BIN" ]] || { err "Caddy 尚未安装"; return 1; }
    validate_conf || return 1

    local out
    if systemctl is-active --quiet "$SERVICE"; then
        if ! out="$("$CADDY_BIN" reload --config "$CONF" --adapter caddyfile --force 2>&1)"; then
            warn "热重载失败，改为重启服务"
            printf '%s\n' "$out" >&2
            systemctl restart "$SERVICE" || true
        fi
    else
        systemctl start "$SERVICE" || true
    fi

    sleep 1
    if systemctl is-active --quiet "$SERVICE"; then
        return 0
    fi
    err "Caddy 未运行，最近日志:"
    journalctl -u "$SERVICE" -n 30 --no-pager 2>/dev/null || true
    return 1
}

# ---- 站点元数据 -------------------------------------------------------------
meta_get() {
    local file="$1" key="$2"
    sed -n "s/^#@${key}: //p" "$file" 2>/dev/null | head -n1
}

slugify() {
    printf '%s' "$1" \
        | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#[^A-Za-z0-9._-]+#_#g; s#^[._-]+##; s#[._-]+$##'
}

find_site_file() {
    local addr="$1" f
    for f in "$SITES_DIR"/*.caddy "$DISABLED_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        [[ "$(basename "$f")" == "_placeholder.caddy" ]] && continue
        if [[ "$(meta_get "$f" address)" == "$addr" ]]; then
            printf '%s\n' "$f"
            return 0
        fi
    done
    return 1
}

valid_address() {
    local v="$1"
    [[ -n "$v" ]] || return 1
    case "$v" in
        *[[:space:]]*|*"{"*|*"}"*|*'"'*|*"'"*|*"#"*|*"\\"*) return 1 ;;
    esac
    return 0
}

valid_upstream() {
    local v="$1"
    [[ -n "$v" ]] || return 1
    case "$v" in
        *[[:space:]]*|*"{"*|*"}"*|*'"'*|*"'"*|*"#"*|*"\\"*) return 1 ;;
    esac
    return 0
}

backup_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    cp -a "$f" "$BACKUP_DIR/$(basename "$f").$(date +%Y%m%d-%H%M%S).bak"
}

write_site_file() {
    local file="$1" address="$2" upstream="$3" mode="$4" auth_user="${5:-}" auth_hash="${6:-}"
    local created
    created="$(date '+%Y-%m-%d %H:%M:%S')"

    {
        printf '#@address: %s\n' "$address"
        printf '#@upstream: %s\n' "$upstream"
        printf '#@mode: %s\n' "$mode"
        printf '#@created: %s\n' "$created"
        [[ -n "$auth_user" ]] && printf '#@auth_user: %s\n' "$auth_user"
        printf '\n'
        printf '%s {\n' "$address"
        if [[ "$mode" == "internal" ]]; then
            printf '    tls internal\n'
        fi
        printf '    reverse_proxy %s\n' "$upstream"
        if [[ -n "$auth_user" ]]; then
            printf '\n    %s {\n' "$BA_DIRECTIVE"
            printf '        %s %s\n' "$auth_user" "$auth_hash"
            printf '    }\n'
        fi
        printf '}\n'
    } > "$file"
    chmod 644 "$file"
}

# ---- 新增站点 ---------------------------------------------------------------
add_site() {
    local address="$1" upstream="$2" mode="$3" auth_user="${4:-}" auth_hash="${5:-}"
    ensure_layout
    detect_ba_directive

    valid_address "$address" || { err "访问地址包含非法字符: $address"; return 1; }
    valid_upstream "$upstream" || { err "后端地址包含非法字符: $upstream"; return 1; }

    local existing
    if existing="$(find_site_file "$address")"; then
        err "该访问地址已存在: $existing"
        return 1
    fi

    local slug file
    slug="$(slugify "$address")"
    [[ -n "$slug" ]] || slug="site_$(date +%s)"
    file="$SITES_DIR/$slug.caddy"
    if [[ -e "$file" ]]; then
        file="$SITES_DIR/${slug}-$(date +%H%M%S).caddy"
    fi

    write_site_file "$file" "$address" "$upstream" "$mode" "$auth_user" "$auth_hash"
    info "已写入: $file"

    if ! reload_caddy; then
        err "新配置未生效，已回滚"
        mv -f "$file" "$BACKUP_DIR/$(basename "$file").failed-$(date +%s)" 2>/dev/null || true
        reload_caddy >/dev/null 2>&1 || true
        return 1
    fi

    ok "反代已添加: $address  ->  $upstream"
    return 0
}

# ---- 交互式新增 -------------------------------------------------------------
ask_mode() {
    local default="$1" m
    printf '  证书方式:\n' >&2
    printf '    1) 自动 HTTPS（Let'\''s Encrypt，域名需解析到本机且 80/443 可从公网访问）\n' >&2
    printf '    2) 内部自签 HTTPS（内网域名，浏览器首次提示不安全）\n' >&2
    printf '    3) 纯 HTTP（不申请证书；IP:端口 或前面还有一层反代时用）\n' >&2
    read -rp "  选择 [$default]: " m || true
    case "${m:-$default}" in
        2) printf 'internal' ;;
        3) printf 'http' ;;
        *) printf 'https' ;;
    esac
}

parse_address() {
    local raw="$1"
    NORM_SCHEME=""
    NORM_HOSTPORT="$raw"
    raw="${raw%/}"
    if [[ "$raw" =~ ^([Hh][Tt][Tt][Pp][Ss]?)://(.*)$ ]]; then
        NORM_SCHEME="${BASH_REMATCH[1],,}"
        NORM_HOSTPORT="${BASH_REMATCH[2]}"
    fi
    NORM_HOSTPORT="${NORM_HOSTPORT%/}"
}

add_interactive() {
    step "新增反向代理"
    printf '示例:\n'
    printf '  nas.example.com            公网域名，自动 HTTPS\n'
    printf '  nas.lan                    内网域名，可选内部自签\n'
    printf '  :8081                      监听本机 8081 端口的纯 HTTP\n'
    printf '  192.168.50.82:8080         内网 IP + 端口，纯 HTTP\n\n'

    local raw
    raw="$(ask "访问地址（域名 / IP:端口 / :端口）")"
    [[ -n "$raw" ]] || { warn "已取消"; return 1; }

    parse_address "$raw"
    local scheme="$NORM_SCHEME" hp="$NORM_HOSTPORT" address mode

    if [[ -z "$hp" ]]; then
        err "访问地址不能为空"
        return 1
    fi

    if [[ "$hp" =~ ^:[0-9]+$ ]]; then
        # 形如 :8081，直接监听端口，纯 HTTP
        address="$hp"
        mode="http"
    elif [[ "$scheme" == "http" ]]; then
        address="http://$hp"
        mode="http"
    elif [[ "$scheme" == "https" ]]; then
        mode="$(ask_mode 1)"
        if [[ "$mode" == "http" ]]; then address="http://$hp"; else address="https://$hp"; fi
    else
        # 没写协议，根据输入猜一个合理默认值
        if [[ "$hp" =~ ^[0-9]+$ ]]; then
            address=":$hp"
            mode="http"
        elif [[ "$hp" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$ ]]; then
            address="http://$hp"
            mode="http"
        elif [[ "$hp" == \[* ]]; then
            address="http://$hp"
            mode="http"
        elif [[ "$hp" != *.* ]]; then
            # 单标签主机名（如 nas），公网证书申请不到，默认内部自签
            mode="$(ask_mode 2)"
            if [[ "$mode" == "http" ]]; then address="http://$hp"; else address="https://$hp"; fi
        else
            mode="$(ask_mode 1)"
            if [[ "$mode" == "http" ]]; then address="http://$hp"; else address="https://$hp"; fi
        fi
    fi

    local upstream
    upstream="$(ask "后端地址（如 127.0.0.1:8080）")"
    [[ -n "$upstream" ]] || { warn "已取消"; return 1; }
    upstream="${upstream%/}"
    if [[ "$upstream" =~ ^[0-9]+$ ]]; then
        upstream="127.0.0.1:$upstream"
    elif [[ "$upstream" == /* ]]; then
        upstream="unix/$upstream"
    fi

    local auth_user="" auth_hash="" pass pass2
    if confirm "是否添加访问密码（Basic Auth）?" N; then
        auth_user="$(ask "用户名" "admin")"
        read -rsp "密码: " pass || true
        printf '\n'
        read -rsp "再输一次: " pass2 || true
        printf '\n'
        if [[ -z "$pass" || "$pass" != "$pass2" ]]; then
            err "两次密码不一致或为空，已取消"
            return 1
        fi
        auth_hash="$("$CADDY_BIN" hash-password --plaintext "$pass" 2>/dev/null | head -n1)"
        if [[ -z "$auth_hash" ]]; then
            err "生成密码哈希失败"
            return 1
        fi
    fi

    printf '\n即将添加:\n  访问: %s\n  后端: %s\n  模式: %s\n' "$address" "$upstream" "$mode"
    [[ -n "$auth_user" ]] && printf '  密码: 用户名 %s\n' "$auth_user"
    confirm "确认写入并重载 Caddy?" Y || { warn "已取消"; return 1; }

    add_site "$address" "$upstream" "$mode" "$auth_user" "$auth_hash"
}

add_cli() {
    local address="" upstream="" mode="" auth=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --internal) mode="internal"; shift ;;
            --http)     mode="http";     shift ;;
            --https)    mode="https";    shift ;;
            --auth)     auth="${2:-}";   shift 2 ;;
            -*)         err "未知参数: $1"; return 1 ;;
            *)
                if [[ -z "$address" ]]; then
                    address="$1"
                elif [[ -z "$upstream" ]]; then
                    upstream="$1"
                else
                    err "参数过多: $1"; return 1
                fi
                shift
                ;;
        esac
    done

    [[ -n "$address" && -n "$upstream" ]] || {
        err "用法: caddy.sh add <访问地址> <后端地址> [--internal|--http|--https] [--auth 用户:密码]"
        return 1
    }

    parse_address "$address"
    local scheme="$NORM_SCHEME" hp="$NORM_HOSTPORT"
    if [[ "$hp" =~ ^:[0-9]+$ ]]; then
        address="$hp"
        mode="http"
    elif [[ -z "$scheme" ]]; then
        if [[ -n "$mode" ]]; then
            case "$mode" in
                internal) address="https://$hp" ;;
                http)     address="http://$hp" ;;
                https)    address="https://$hp" ;;
            esac
        elif [[ "$hp" =~ ^[0-9]+$ ]]; then
            address=":$hp"; mode="http"
        elif [[ "$hp" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$ ]]; then
            address="http://$hp"; mode="http"
        else
            address="https://$hp"; mode="https"
        fi
    else
        address="$scheme://$hp"
        [[ -z "$mode" ]] && mode="$scheme"
    fi

    # 显式 --http / --internal / --https 优先于输入里带的协议
    if [[ "$address" != :* ]]; then
        case "$mode" in
            http)           address="http://$hp" ;;
            internal|https) address="https://$hp" ;;
        esac
    fi

    local auth_user="" auth_hash=""
    if [[ -n "$auth" ]]; then
        auth_user="${auth%%:*}"
        local pass="${auth#*:}"
        if [[ -z "$auth_user" || -z "$pass" || "$auth_user" == "$auth" ]]; then
            err "--auth 格式应为 用户:密码"
            return 1
        fi
        auth_hash="$("$CADDY_BIN" hash-password --plaintext "$pass" 2>/dev/null | head -n1)"
        [[ -n "$auth_hash" ]] || { err "生成密码哈希失败"; return 1; }
    fi

    add_site "$address" "$upstream" "$mode" "$auth_user" "$auth_hash"
}

# ---- 列表 / 测试 ------------------------------------------------------------
mode_label() {
    case "$1" in
        https)    printf '自动HTTPS' ;;
        internal) printf '内部自签' ;;
        http)     printf 'HTTP' ;;
        *)        printf '%s' "$1" ;;
    esac
}

list_sites() {
    ensure_layout
    local f addr up mode n_active=0 n_disabled=0
    local -a rows=("状态"$'\t'"访问地址"$'\t'"后端"$'\t'"模式")
    for f in "$SITES_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        [[ "$(basename "$f")" == "_placeholder.caddy" ]] && continue
        addr="$(meta_get "$f" address)"
        [[ -n "$addr" ]] || continue
        up="$(meta_get "$f" upstream)"
        mode="$(meta_get "$f" mode)"
        n_active=$((n_active + 1))
        rows+=("启用"$'\t'"$addr"$'\t'"$up"$'\t'"$(mode_label "$mode")")
    done
    for f in "$DISABLED_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        addr="$(meta_get "$f" address)"
        [[ -n "$addr" ]] || continue
        up="$(meta_get "$f" upstream)"
        mode="$(meta_get "$f" mode)"
        n_disabled=$((n_disabled + 1))
        rows+=("停用"$'\t'"$addr"$'\t'"$up"$'\t'"$(mode_label "$mode")")
    done

    printf '%s\n' "${rows[@]}" | column -t -s $'\t'
    printf '\n共 %d 个启用，%d 个停用。\n' "$n_active" "$n_disabled"
    [[ -f "$CONF" ]] && printf '配置文件: %s\n' "$CONF"
}

parse_site_url() {
    local addr="$1"
    if [[ "$addr" =~ ^:([0-9]+)$ ]]; then
        SITE_PROTO="http"
        SITE_HOST=""
        SITE_PORT="${BASH_REMATCH[1]}"
        return 0
    fi

    SITE_PROTO="${addr%%://*}"
    if [[ "$SITE_PROTO" == "$addr" ]]; then
        SITE_PROTO="http"
        SITE_REST="${addr#:}"
    else
        SITE_REST="${addr#*://}"
    fi

    if [[ "$SITE_REST" == \[*\]:* ]]; then
        SITE_HOST="${SITE_REST%]:*}"
        SITE_HOST="${SITE_HOST#[}"
        SITE_PORT="${SITE_REST##*:}"
    elif [[ "$SITE_REST" == *:* ]]; then
        SITE_HOST="${SITE_REST%:*}"
        SITE_PORT="${SITE_REST##*:}"
    else
        SITE_HOST="$SITE_REST"
        if [[ "$SITE_PROTO" == "https" ]]; then SITE_PORT=443; else SITE_PORT=80; fi
    fi
}

test_site() {
    local addr="$1" code url resolve
    parse_site_url "$addr"
    local proto="$SITE_PROTO" host="$SITE_HOST" port="$SITE_PORT"

    if [[ -z "$host" ]]; then
        url="http://127.0.0.1:$port/"
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "$url" 2>/dev/null || true)"
    else
        url="$proto://$host"
        if [[ "$proto" == "https" && "$port" != "443" ]] || [[ "$proto" == "http" && "$port" != "80" ]]; then
            url="$url:$port"
        fi
        url="$url/"
        resolve="$host:$port:127.0.0.1"
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 --resolve "$resolve" "$url" 2>/dev/null || true)"
    fi
    printf '%s' "${code:-000}"
}

list_sites_test() {
    ensure_layout
    local f addr up mode code
    local -a rows=("状态"$'\t'"访问地址"$'\t'"后端"$'\t'"模式"$'\t'"HTTP")
    for f in "$SITES_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        [[ "$(basename "$f")" == "_placeholder.caddy" ]] && continue
        addr="$(meta_get "$f" address)"
        [[ -n "$addr" ]] || continue
        up="$(meta_get "$f" upstream)"
        mode="$(meta_get "$f" mode)"
        code="$(test_site "$addr")"
        rows+=("启用"$'\t'"$addr"$'\t'"$up"$'\t'"$(mode_label "$mode")"$'\t'"$code")
    done
    for f in "$DISABLED_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        addr="$(meta_get "$f" address)"
        [[ -n "$addr" ]] || continue
        up="$(meta_get "$f" upstream)"
        mode="$(meta_get "$f" mode)"
        rows+=("停用"$'\t'"$addr"$'\t'"$up"$'\t'"$(mode_label "$mode")"$'\t'"-")
    done
    printf '%s\n' "${rows[@]}" | column -t -s $'\t'
    printf '\n提示: HTTP 000 表示本机连不上（后端没起、端口错或站点未加载）。\n'
}

show_cert_site() {
    local addr="$1"
    parse_site_url "$addr"
    if [[ "$SITE_PROTO" != "https" ]]; then
        warn "$addr 不是 HTTPS 站点"
        return 1
    fi
    local host="$SITE_HOST" port="$SITE_PORT"
    [[ -n "$host" ]] || host="127.0.0.1"
    printf '站点: %s\n' "$addr"
    echo | timeout 8 openssl s_client -connect "127.0.0.1:$port" -servername "$host" 2>/dev/null \
        | openssl x509 -noout -subject -issuer -dates 2>/dev/null \
        || warn "读取证书失败（站点未启动或端口不对）"
}

# ---- 选择站点 ---------------------------------------------------------------
pick_site() {
    local -a files=() labels=()
    local f addr up state label i n
    for f in "$SITES_DIR"/*.caddy "$DISABLED_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        [[ "$(basename "$f")" == "_placeholder.caddy" ]] && continue
        addr="$(meta_get "$f" address)"
        [[ -n "$addr" ]] || continue
        up="$(meta_get "$f" upstream)"
        if [[ "$f" == "$SITES_DIR"/* ]]; then state="启用"; else state="停用"; fi
        files+=("$f")
        labels+=("[$state] $addr  ->  $up")
    done

    if [[ ${#files[@]} -eq 0 ]]; then
        warn "还没有任何反代站点"
        return 1
    fi

    printf '反代列表:\n'
    for i in "${!files[@]}"; do
        printf '  %2d) %s\n' "$((i + 1))" "${labels[$i]}"
    done
    read -rp "选择编号（0 取消）: " n || return 1
    [[ "$n" =~ ^[0-9]+$ ]] || { warn "输入无效"; return 1; }
    [[ "$n" -eq 0 ]] && return 1
    [[ "$n" -ge 1 && "$n" -le ${#files[@]} ]] || { warn "编号超出范围"; return 1; }

    SELECTED_FILE="${files[$((n - 1))]}"
    return 0
}

# ---- 修改 / 删除 / 启停 -----------------------------------------------------
edit_site() {
    pick_site || return 1
    local file="$SELECTED_FILE"
    local addr up new_up
    addr="$(meta_get "$file" address)"
    up="$(meta_get "$file" upstream)"

    printf '当前: %s  ->  %s\n' "$addr" "$up"
    new_up="$(ask "新的后端地址" "$up")"
    [[ -n "$new_up" ]] || { warn "已取消"; return 1; }
    new_up="${new_up%/}"
    if [[ "$new_up" =~ ^[0-9]+$ ]]; then
        new_up="127.0.0.1:$new_up"
    fi
    valid_upstream "$new_up" || { err "后端地址非法"; return 1; }
    [[ "$new_up" == "$up" ]] && { info "后端未变化"; return 0; }

    backup_file "$file"
    sed -i "s|^#@upstream: .*|#@upstream: $new_up|; s|^[[:space:]]*reverse_proxy[[:space:]].*|    reverse_proxy $new_up|" "$file"

    if ! reload_caddy; then
        err "重载失败，正在恢复原配置"
        local bak
        bak="$(ls -1t "$BACKUP_DIR/$(basename "$file")."*.bak 2>/dev/null | head -n1)"
        [[ -n "$bak" ]] && cp -a "$bak" "$file"
        reload_caddy >/dev/null 2>&1 || true
        return 1
    fi
    ok "已更新后端: $addr  ->  $new_up"
}

remove_site() {
    pick_site || return 1
    local file="$SELECTED_FILE" addr
    addr="$(meta_get "$file" address)"
    confirm "确认删除反代 $addr ?" N || { info "已取消"; return 0; }

    backup_file "$file"
    rm -f "$file"
    if ! reload_caddy; then
        err "重载失败，正在恢复"
        local bak
        bak="$(ls -1t "$BACKUP_DIR/$(basename "$file")."*.bak 2>/dev/null | head -n1)"
        [[ -n "$bak" ]] && cp -a "$bak" "$file"
        reload_caddy >/dev/null 2>&1 || true
        return 1
    fi
    ok "已删除: $addr（备份在 $BACKUP_DIR）"
}

toggle_site() {
    pick_site || return 1
    local file="$SELECTED_FILE" addr name dest
    addr="$(meta_get "$file" address)"
    name="$(basename "$file")"

    if [[ "$file" == "$SITES_DIR"/* ]]; then
        dest="$DISABLED_DIR/$name"
        [[ -e "$dest" ]] && dest="$DISABLED_DIR/${name%.caddy}-$(date +%H%M%S).caddy"
        mv -f "$file" "$dest"
        if reload_caddy; then ok "已停用: $addr"; else
            mv -f "$dest" "$file"; reload_caddy >/dev/null 2>&1 || true; err "停用失败，已恢复"; return 1
        fi
    else
        dest="$SITES_DIR/$name"
        [[ -e "$dest" ]] && dest="$SITES_DIR/${name%.caddy}-$(date +%H%M%S).caddy"
        mv -f "$file" "$dest"
        if reload_caddy; then ok "已启用: $addr"; else
            mv -f "$dest" "$file"; reload_caddy >/dev/null 2>&1 || true; err "启用失败，已恢复"; return 1
        fi
    fi
}

remove_cli() {
    local target="${1:-}" file=""
    [[ -n "$target" ]] || { err "用法: caddy.sh remove <访问地址|文件名>"; return 1; }
    if [[ -f "$target" ]]; then
        # 只允许删除本脚本管理的两个目录里的文件
        case "$target" in
            "$SITES_DIR"/*|"$DISABLED_DIR"/*) file="$target" ;;
            *) err "只能删除 $SITES_DIR 或 $DISABLED_DIR 下的站点文件"; return 1 ;;
        esac
    else
        file="$(find_site_file "$target" || true)"
        if [[ -z "$file" ]]; then
            local f
            for f in "$SITES_DIR"/*.caddy "$DISABLED_DIR"/*.caddy; do
                [[ -e "$f" ]] || continue
                [[ "$(basename "$f")" == "$target" || "$(basename "$f")" == "$target.caddy" ]] && { file="$f"; break; }
            done
        fi
    fi
    [[ -n "$file" && -f "$file" ]] || { err "找不到站点: $target"; return 1; }

    local addr; addr="$(meta_get "$file" address)"
    backup_file "$file"
    rm -f "$file"
    reload_caddy || return 1
    ok "已删除: $addr"
}

# ---- 状态 / 日志 ------------------------------------------------------------
show_status() {
    ensure_layout
    local active disabled
    active=0; disabled=0
    local f
    for f in "$SITES_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        [[ "$(basename "$f")" == "_placeholder.caddy" ]] && continue
        active=$((active + 1))
    done
    for f in "$DISABLED_DIR"/*.caddy; do
        [[ -e "$f" ]] || continue
        disabled=$((disabled + 1))
    done

    printf '%s\n' "------------------------------------------------------------"
    if [[ -n "$CADDY_BIN" ]]; then
        printf 'Caddy 版本 : %s\n' "$("$CADDY_BIN" version 2>/dev/null | head -n1)"
    else
        printf 'Caddy 版本 : 未安装\n'
    fi
    printf '服务状态   : %s（开机自启: %s）\n' \
        "$(systemctl is-active "$SERVICE" 2>/dev/null || true)" \
        "$(systemctl is-enabled "$SERVICE" 2>/dev/null || true)"
    printf '配置文件   : %s\n' "$CONF"
    printf '监听端口   :\n'
    ss -ltnp 2>/dev/null | awk 'NR==1 || /caddy/' | sed 's/^/  /'
    printf '反代数量   : %d 启用 / %d 停用\n' "$active" "$disabled"
    if [[ -f "$CONF" ]]; then
        if validate_conf >/dev/null 2>&1; then
            printf '配置校验   : 通过\n'
        else
            printf '配置校验   : %s失败%s\n' "$C_RED" "$C_RESET"
        fi
    fi
    printf '访问日志   : %s/access.log\n' "$LOG_DIR"
    printf '%s\n' "------------------------------------------------------------"
}

show_logs() {
    printf '最近 60 行 systemd 日志:\n'
    journalctl -u "$SERVICE" -n 60 --no-pager 2>/dev/null || true
    if [[ -f "$LOG_DIR/access.log" ]]; then
        printf '\n最近 30 行访问日志:\n'
        tail -n 30 "$LOG_DIR/access.log"
    fi
}

# ---- 使用说明 ---------------------------------------------------------------
write_readme() {
    show_usage > "$BASE_DIR/README.md"
    chmod 644 "$BASE_DIR/README.md"
}

show_usage() {
    cat <<EOF
=============================================================================
 Caddy 反向代理管理 - 使用说明
=============================================================================

一、如何运行
   sudo bash $BASE_DIR/caddy.sh
   直接执行 ./caddy.sh 也会自动用 sudo 提权。
   主菜单:
     1) 安装 / 更新 Caddy
     2) 配置反代（新增 / 修改 / 删除 / 启停）
     3) 运行状态 / 已添加的反代
     4) 使用说明
     5) 卸载 Caddy

二、新增反代的两个例子
   1) 公网域名自动 HTTPS
      访问地址: nas.example.com
      后端地址: 127.0.0.1:5666
      证书方式: 1（自动 HTTPS）
      要求: 域名 A 记录指向家里公网 IP，路由器把 80 和 443 转发到 $NAS_IP

   2) 内网端口纯 HTTP
      访问地址: :8081
      后端地址: 127.0.0.1:3000
      之后访问 http://$NAS_IP:8081

   反向代理会自动支持 WebSocket，无需额外配置。

三、目录结构
   $BASE_DIR/
     caddy.sh              本脚本
     Caddyfile             主配置（一般不用改）
     sites/*.caddy         已启用的反代，一个站点一个文件
     sites-disabled/       已停用的反代
     data/                 证书、ACME 账户等（重要，别删）
     logs/access.log       访问日志
     backup/               每次修改前的自动备份
     README.md             本说明

四、证书说明
   - 公网域名选“自动 HTTPS”：Caddy 自动向 Let's Encrypt 申请/续期证书。
     必须满足: 域名解析到本机、80/443 能从公网访问、没有别的程序占用这两个端口。
   - 内网域名选“内部自签 HTTPS”：Caddy 用本地 CA 签证书，浏览器首次访问会提示
     不安全，选择继续即可；也可以在浏览器/系统里信任 Caddy 的根证书
     （$DATA_DIR/pki/authorities/local/root.crt）。
   - IP 或自定义端口选“纯 HTTP”。
   - 本脚本安装的是 Caddy 官方标准版，不含 DNS 挑战插件；如需 Cloudflare /
     DuckDNS 等 DNS-01 证书，需要换带插件的 Caddy 版本并自行加 tls dns 配置。

五、服务管理
   systemctl status caddy        查看状态
   systemctl restart caddy       重启
   systemctl reload caddy        重载（推荐，不断连接）
   journalctl -u caddy -f        实时日志
   菜单 3 也可以完成这些操作。

六、卸载
   菜单 5“卸载 Caddy”会停止并卸载 Caddy 服务，默认保留
   $BASE_DIR 下的配置、证书和日志（以后重装可直接复用）。
   - 会先询问是否移除 Caddy 官方 apt 源；
   - 再询问是否清空数据目录，默认清空为“否”，且需要二次确认；
   - 清空数据时会保留 caddy.sh 本身。
   也可以命令行执行: sudo bash $BASE_DIR/caddy.sh uninstall

七、常见问题
   1. 80/443 被占用
      ss -ltnp | grep -E ':80 |:443 '
      停掉占用端口的程序，或在菜单 3 里看 Caddy 是否已启动。

   2. 证书申请失败
      检查域名解析、路由器 80/443 端口转发、Let's Encrypt 申请频率限制。
      日志: journalctl -u caddy -n 100 --no-pager

   3. 访问 502 / 000
      后端没启动、地址或端口写错；Docker 容器里的服务不要写 127.0.0.1，
      要写 NAS 的局域网 IP（如 $NAS_IP:端口）或使用 host 网络。

   4. 修改后不生效
      菜单 3 -> 重启/重载 Caddy；或 systemctl reload caddy。

   5. 想手动改配置
      改 sites/*.caddy 后执行: caddy validate --config $CONF --adapter caddyfile
      校验通过再 systemctl reload caddy。

八、安全提示
   - 暴露到公网的服务建议在“新增反代”时设置访问密码（Basic Auth）。
   - 不建议把 fnOS 管理面板 (5666/5667) 直接裸奔到公网；至少加 Basic Auth，
     或只允许内网/VPN 访问。
   - data/ 里存着证书私钥，权限已设为 700，不要随意分享。
=============================================================================
EOF
}

# ---- 菜单 -------------------------------------------------------------------
proxy_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        printf '%s\n' "============================================================"
        printf ' 配置反代 / 管理反代\n'
        printf '%s\n' "============================================================"
        printf '  1) 查看反代列表\n'
        printf '  2) 新增反代\n'
        printf '  3) 修改后端地址\n'
        printf '  4) 删除反代\n'
        printf '  5) 启用 / 停用反代\n'
        printf '  6) 测试所有反代连通性\n'
        printf '  0) 返回主菜单\n'
        printf '%s\n' "------------------------------------------------------------"
        read -rp "请选择 [0-6]: " choice || return 0
        case "$choice" in
            1) list_sites; pause ;;
            2) add_interactive; pause ;;
            3) edit_site; pause ;;
            4) remove_site; pause ;;
            5) toggle_site; pause ;;
            6) list_sites_test; pause ;;
            0) return 0 ;;
            *) warn "无效选择"; sleep 1 ;;
        esac
    done
}

status_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        printf '%s\n' "============================================================"
        printf ' 状态 / 查看已添加的反代\n'
        printf '%s\n' "============================================================"
        printf '  1) 服务与配置状态\n'
        printf '  2) 反代列表 + 连通性检测\n'
        printf '  3) 查看某个站点的证书\n'
        printf '  4) 重启 / 重载 Caddy\n'
        printf '  5) 查看最近日志\n'
        printf '  0) 返回主菜单\n'
        printf '%s\n' "------------------------------------------------------------"
        read -rp "请选择 [0-5]: " choice || return 0
        case "$choice" in
            1) show_status; pause ;;
            2) list_sites_test; pause ;;
            3)
                if pick_site; then
                    show_cert_site "$(meta_get "$SELECTED_FILE" address)"
                fi
                pause
                ;;
            4)
                printf '  1) 重载（推荐）\n  2) 重启\n  0) 取消\n'
                read -rp "选择: " choice || true
                case "$choice" in
                    1) reload_caddy && ok "已重载" ;;
                    2) systemctl restart "$SERVICE" && sleep 1 && systemctl is-active "$SERVICE" && ok "已重启" ;;
                    *) info "已取消" ;;
                esac
                pause
                ;;
            5) show_logs; pause ;;
            0) return 0 ;;
            *) warn "无效选择"; sleep 1 ;;
        esac
    done
}

install_menu() {
    if [[ -z "$CADDY_BIN" ]]; then
        install_caddy
        pause
        return
    fi

    show_status
    printf '\n'
    if confirm "是否检查并升级 Caddy 到最新版?" N; then
        upgrade_caddy
    else
        info "保持当前版本，仅检查/修复服务配置"
        setup_service
    fi
    pause
}

main_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        printf '%s\n' "============================================================"
        printf '  Caddy 反向代理管理   %s\n' "$(hostname 2>/dev/null || echo fnOS)"
        printf '  目录: %s\n' "$BASE_DIR"
        printf '%s\n' "============================================================"
        printf '  1) 安装 / 更新 Caddy\n'
        printf '  2) 配置反代 / 管理反代\n'
        printf '  3) 状态 / 查看已添加的反代\n'
        printf '  4) 使用说明\n'
        printf '  5) 卸载 Caddy\n'
        printf '  0) 退出\n'
        printf '%s\n' "------------------------------------------------------------"
        if [[ -n "$CADDY_BIN" ]]; then
            printf '  Caddy: %s | 服务: %s\n' \
                "$("$CADDY_BIN" version 2>/dev/null | head -n1)" \
                "$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
        else
            printf '  Caddy: 未安装\n'
        fi
        printf '%s\n' "------------------------------------------------------------"
        read -rp "请选择 [0-5]: " choice || exit 0
        case "$choice" in
            1) install_menu ;;
            2) proxy_menu ;;
            3) status_menu ;;
            4) show_usage; pause ;;
            5) uninstall_caddy; CADDY_BIN="$(command -v caddy 2>/dev/null || true)"; pause ;;
            0|q|Q) exit 0 ;;
            *) warn "无效选择"; sleep 1 ;;
        esac
    done
}

# ---- 入口 -------------------------------------------------------------------
case "${1:-}" in
    install)
        install_caddy
        ;;
    upgrade)
        upgrade_caddy
        ;;
    uninstall|remove-caddy)
        uninstall_caddy
        ;;
    add)
        shift
        add_cli "$@"
        ;;
    list)
        list_sites
        ;;
    status)
        show_status
        ;;
    test)
        list_sites_test
        ;;
    remove|delete)
        shift
        remove_cli "$@"
        ;;
    reload)
        reload_caddy && ok "已重载"
        ;;
    restart)
        systemctl restart "$SERVICE" && sleep 1 && show_status
        ;;
    logs)
        show_logs
        ;;
    help|-h|--help)
        show_usage
        ;;
    "")
        main_menu
        ;;
    *)
        err "未知命令: $1"
        printf '可用命令: install | upgrade | uninstall | add | list | status | test | remove | reload | restart | logs | help\n' >&2
        exit 1
        ;;
esac
