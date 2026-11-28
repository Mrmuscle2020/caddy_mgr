#!/usr/bin/env bash
# Caddy 一键安装与管理脚本 (Reality 自偷专用版)
# 快捷命令: cm

set -u

readonly SCRIPT_VERSION="v1.2.0"
readonly DEFAULT_SCRIPT_URL="https://raw.githubusercontent.com/Mrmuscle2020/caddy_mgr/main/caddy-mgr.sh"
readonly SHORTCUT_PATH="/usr/local/bin/cm"
readonly CADDYFILE="/etc/caddy/Caddyfile"
readonly BACKUP_DIR="/etc/caddy/backups"
readonly CERT_BASE="/var/lib/caddy/.local/share/caddy/certificates"
readonly DEFAULT_PORT="8001"
readonly DEFAULT_WEBROOT="/var/www/html"

# 颜色定义（兼容非 TTY 输出）
if [[ -t 1 ]]; then
    readonly RED='\033[0;31m'
    readonly GREEN='\033[0;32m'
    readonly YELLOW='\033[0;33m'
    readonly BLUE='\033[0;34m'
    readonly CYAN='\033[0;36m'
    readonly BOLD='\033[1m'
    readonly NC='\033[0m'
else
    readonly RED=''
    readonly GREEN=''
    readonly YELLOW=''
    readonly BLUE=''
    readonly CYAN=''
    readonly BOLD=''
    readonly NC=''
fi

print_info() {
    printf "%b[信息]%b %s\n" "${BLUE}" "${NC}" "$1"
}

print_ok() {
    printf "%b[成功]%b %s\n" "${GREEN}" "${NC}" "$1"
}

print_warn() {
    printf "%b[注意]%b %s\n" "${YELLOW}" "${NC}" "$1"
}

print_err() {
    printf "%b[错误]%b %s\n" "${RED}" "${NC}" "$1"
}

pause() {
    echo ""
    read -r -p "按回车键继续..." _ || exit 0
}

confirm_yes_no() {
    local prompt="$1"
    local default="${2:-N}"
    local answer=""
    if [[ "$default" == "Y" ]]; then
        read -r -p "${prompt} [Y/n]: " answer || exit 0
        [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]
    else
        read -r -p "${prompt} [y/N]: " answer || exit 0
        [[ "$answer" =~ ^[Yy]$ ]]
    fi
}

check_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        print_err "请使用 root 权限运行，例如：sudo bash caddy-mgr.sh 或 sudo cm"
        exit 1
    fi
}

ensure_shortcut() {
    local self_path="${BASH_SOURCE[0]:-}"
    if [[ -z "$self_path" || ! -r "$self_path" ]]; then
        return 0
    fi

    local resolved_self=""
    local resolved_target=""
    resolved_self="$(readlink -f "$self_path" 2>/dev/null || echo "$self_path")"
    resolved_target="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || echo "$SHORTCUT_PATH")"

    if [[ "$resolved_self" == "$resolved_target" ]]; then
        return 0
    fi

    if [[ ! -e "$SHORTCUT_PATH" ]]; then
        if cp -f "$resolved_self" "$SHORTCUT_PATH" && chmod +x "$SHORTCUT_PATH"; then
            print_ok "已自动注册快捷命令：以后在任意目录输入 cm 即可打开本菜单"
        else
            print_warn "未能注册快捷命令 ${SHORTCUT_PATH}，但不影响脚本继续使用"
        fi
    elif ! cmp -s "$resolved_self" "$SHORTCUT_PATH" 2>/dev/null; then
        if cp -f "$resolved_self" "$SHORTCUT_PATH" && chmod +x "$SHORTCUT_PATH"; then
            print_info "已同步更新快捷命令 ${SHORTCUT_PATH}"
        fi
    fi
}

# ------------------------------
# 状态检测与配置解析
# ------------------------------

is_caddy_installed() {
    command -v caddy >/dev/null 2>&1
}

get_caddy_version() {
    if is_caddy_installed; then
        caddy version 2>/dev/null | awk 'NR==1 {print $1}'
    else
        echo "未安装"
    fi
}

get_caddy_status_text() {
    if ! is_caddy_installed; then
        printf "%b未安装%b" "${RED}" "${NC}"
        return 0
    fi
    if systemctl is-active --quiet caddy 2>/dev/null; then
        printf "%b运行中 (active)%b" "${GREEN}" "${NC}"
    else
        printf "%b未运行 (inactive)%b" "${YELLOW}" "${NC}"
    fi
}

parse_current_domain() {
    if [[ ! -f "$CADDYFILE" ]]; then
        echo ""
        return 0
    fi

    local domain=""
    domain="$(awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*http:\/\/[^[:space:]{]+/ {
            line = $0
            sub(/^[[:space:]]*http:\/\//, "", line)
            sub(/[[:space:]{].*$/, "", line)
            print line
            exit
        }
    ' "$CADDYFILE" 2>/dev/null)"

    if [[ -z "$domain" ]]; then
        domain="$(awk '
            /^[[:space:]]*#/ { next }
            /^[[:space:]]*[a-zA-Z0-9.-]+\.[a-zA-Z0-9.-]+[[:space:]]*\{/ {
                line = $0
                sub(/^[[:space:]]*/, "", line)
                sub(/[[:space:]{].*$/, "", line)
                if (line !~ /^http:\/\// && line !~ /^https:\/\//) {
                    print line
                    exit
                }
            }
        ' "$CADDYFILE" 2>/dev/null)"
    fi

    echo "$domain"
}

parse_current_port() {
    if [[ ! -f "$CADDYFILE" ]]; then
        echo "$DEFAULT_PORT"
        return 0
    fi

    local port=""
    port="$(awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*https_port[[:space:]]+[0-9]+/ {
            print $2
            exit
        }
    ' "$CADDYFILE" 2>/dev/null)"

    if [[ -n "$port" ]]; then
        echo "$port"
    else
        echo "$DEFAULT_PORT"
    fi
}

parse_current_webroot() {
    if [[ ! -f "$CADDYFILE" ]]; then
        echo "$DEFAULT_WEBROOT"
        return 0
    fi

    local webroot=""
    webroot="$(awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*root[[:space:]]+\*[[:space:]]+/ {
            print $3
            exit
        }
    ' "$CADDYFILE" 2>/dev/null)"

    if [[ -n "$webroot" && "$webroot" != "/usr/share/caddy" ]]; then
        echo "$webroot"
    else
        echo "$DEFAULT_WEBROOT"
    fi
}

find_domain_cert() {
    local domain="$1"
    if [[ -z "$domain" || ! -d "$CERT_BASE" ]]; then
        echo ""
        return 0
    fi
    find "$CERT_BASE" -type f -name "${domain}.crt" 2>/dev/null | head -n 1
}

get_cert_status_text() {
    local domain="$1"
    if [[ -z "$domain" ]]; then
        printf "%b未配置域名%b" "${YELLOW}" "${NC}"
        return 0
    fi
    local cert_file=""
    cert_file="$(find_domain_cert "$domain")"
    if [[ -n "$cert_file" && -f "$cert_file" ]]; then
        if command -v openssl >/dev/null 2>&1; then
            local issuer=""
            issuer="$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null || true)"
            if [[ "$issuer" == *"STAGING"* ]]; then
                printf "%b测试证书 (STAGING)%b" "${YELLOW}" "${NC}"
                return 0
            fi
        fi
        printf "%b已签发 (正常)%b" "${GREEN}" "${NC}"
    else
        printf "%b未签发 / 等待申请%b" "${YELLOW}" "${NC}"
    fi
}

get_webroot_status_text() {
    local webroot="$1"
    if [[ ! -d "$webroot" ]]; then
        printf "%b目录不存在%b" "${YELLOW}" "${NC}"
        return 0
    fi
    if [[ -f "${webroot}/index.html" ]]; then
        printf "%b%s (已有 index.html)%b" "${GREEN}" "$webroot" "${NC}"
    elif [[ -n "$(ls -A "$webroot" 2>/dev/null)" ]]; then
        printf "%b%s (有文件但无 index.html)%b" "${YELLOW}" "$webroot" "${NC}"
    else
        printf "%b%s (空目录)%b" "${YELLOW}" "$webroot" "${NC}"
    fi
}

# ------------------------------
# 终极版 Caddyfile 模板与校验工具
# ------------------------------

render_caddyfile() {
    local domain="$1"
    local port="$2"
    local webroot="$3"

    cat <<EOF
{
	https_port ${port}
	auto_https disable_redirects
	servers {
		protocols h1 h2
	}
}

http://${domain} {
	redir https://{host}{uri} permanent
}

${domain} {
	bind 127.0.0.1
	root * ${webroot}
	encode zstd gzip
	@hidden {
		path /.git* /.github* /.env*
	}
	respond @hidden 404
	file_server
	header {
		-Server
	}
}
EOF
}

backup_caddyfile() {
    if [[ ! -f "$CADDYFILE" ]]; then
        echo ""
        return 0
    fi
    mkdir -p "$BACKUP_DIR"
    local ts=""
    ts="$(date +%Y%m%d-%H%M%S)"
    local bak="${BACKUP_DIR}/Caddyfile.bak.${ts}"
    cp -f "$CADDYFILE" "$bak"
    echo "$bak"
}

fix_webroot_perms() {
    local webroot="$1"
    mkdir -p "$webroot"
    if id caddy >/dev/null 2>&1; then
        chown -R caddy:caddy "$webroot"
    else
        print_warn "系统中暂未找到 caddy 用户（可能还未安装 Caddy），已先设置目录可读权限"
    fi
    chmod -R a+rX "$webroot"
}

is_safe_webroot() {
    local path="$1"
    if [[ -z "$path" || "${path:0:1}" != "/" ]]; then
        return 1
    fi
    if [[ "$path" == *".."* ]]; then
        return 1
    fi
    # 去掉末尾多余斜杠（保留根目录 /）
    while [[ "$path" != "/" && "$path" == */ ]]; do
        path="${path%/}"
    done
    case "$path" in
        /|/var|/var/www|/etc|/root|/home|/usr|/usr/*|/bin|/sbin|/lib|/lib64|/opt|/tmp|/boot|/dev|/proc|/sys|/run)
            return 1
            ;;
    esac
    return 0
}

# ------------------------------
# 1. 安装 / 更新 / 卸载 Caddy
# ------------------------------

install_caddy_apt() {
    if is_caddy_installed; then
        print_warn "检测到已安装 Caddy ($(get_caddy_version))"
        if ! confirm_yes_no "是否仍要重新配置官方源并执行安装/覆盖？" "N"; then
            return 0
        fi
    fi

    if ! command -v apt-get >/dev/null 2>&1; then
        print_err "未找到 apt-get，当前系统不是 Debian/Ubuntu，暂不支持此一键源安装"
        return 1
    fi

    print_info "正在更新软件源并安装基础依赖 (curl, gpg, git 等)..."
    apt-get update
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y \
        debian-keyring debian-archive-keyring apt-transport-https curl gnupg git; then
        print_err "基础依赖安装失败，请检查网络连接或 apt 源状态"
        return 1
    fi

    print_info "正在添加 Caddy 官方 GPG 密钥与软件源..."
    mkdir -p /usr/share/keyrings
    if ! curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg; then
        print_err "下载或导入 Caddy GPG 密钥失败"
        return 1
    fi

    if ! curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
        | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null; then
        print_err "写入 Caddy 软件源失败"
        return 1
    fi

    print_info "正在安装 Caddy..."
    apt-get update
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y caddy; then
        print_err "Caddy 安装失败，请查看上方报错信息"
        return 1
    fi

    # 装完先停掉默认站点，防止它占着 80/443 或干扰后续配置
    systemctl stop caddy >/dev/null 2>&1 || true
    fix_webroot_perms "$DEFAULT_WEBROOT"

    echo ""
    print_ok "Caddy 安装完成！当前版本：$(get_caddy_version)"
    print_info "已自动先暂停默认 Caddy 服务，防止在配置终极版 Caddyfile 前占用 443 端口。"
    print_info "下一步建议：回主菜单选 [2] 快速配置域名 -> 再选 [3] 从 GitHub 拉取静态网站。"
}

update_caddy_apt() {
    if ! is_caddy_installed; then
        print_err "当前尚未安装 Caddy，请先选择 [1] 一键安装"
        return 1
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
        print_err "未找到 apt-get，无法通过 apt 更新"
        return 1
    fi

    local old_ver=""
    old_ver="$(get_caddy_version)"
    print_info "当前版本：${old_ver}，正在检查更新..."
    apt-get update
    if DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade caddy; then
        local new_ver=""
        new_ver="$(get_caddy_version)"
        print_ok "更新操作完成：${old_ver} -> ${new_ver}"
    else
        print_err "更新 Caddy 失败"
        return 1
    fi
}

uninstall_caddy_apt() {
    if ! is_caddy_installed && [[ ! -d /etc/caddy ]]; then
        print_warn "未检测到 Caddy 安装痕迹"
        return 0
    fi

    print_warn "即将彻底卸载 Caddy 程序！"
    if ! confirm_yes_no "确认继续卸载 Caddy？" "N"; then
        print_info "已取消卸载"
        return 0
    fi

    systemctl stop caddy >/dev/null 2>&1 || true
    systemctl disable caddy >/dev/null 2>&1 || true

    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y caddy || true
        DEBIAN_FRONTEND=noninteractive apt-get autoremove -y || true
    fi
    rm -f /etc/apt/sources.list.d/caddy-stable.list
    rm -f /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    hash -r 2>/dev/null || true

    if confirm_yes_no "是否同时删除 Caddy 配置目录 (/etc/caddy) 和证书数据 (/var/lib/caddy)？" "N"; then
        rm -rf /etc/caddy /var/lib/caddy
        print_ok "已清理 /etc/caddy 和 /var/lib/caddy"
    else
        print_info "已保留配置和证书数据（网站目录 ${DEFAULT_WEBROOT} 也不会被删除）"
    fi

    if [[ -e "$SHORTCUT_PATH" ]] && confirm_yes_no "是否顺便删除快捷命令 ${SHORTCUT_PATH}？" "N"; then
        rm -f "$SHORTCUT_PATH"
        print_ok "已删除快捷命令 ${SHORTCUT_PATH}"
    fi

    print_ok "Caddy 卸载完成"
}

menu_install() {
    while true; do
        clear
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b       1. 安装 / 更新 / 卸载 Caddy%b\n" "${BOLD}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "  当前状态: %b  |  版本: %s\n" "$(get_caddy_status_text)" "$(get_caddy_version)"
        echo "------------------------------------------------"
        echo "  1. 一键安装 Caddy（官方 Debian/Ubuntu 源）"
        echo "  2. 更新 Caddy 到最新版"
        echo "  3. 彻底卸载 Caddy"
        echo "------------------------------------------------"
        echo "  0. 返回主菜单"
        echo "================================================"
        read -r -p "请输入数字 [0-3]: " choice || exit 0
        echo ""
        case "$choice" in
            1) install_caddy_apt; pause ;;
            2) update_caddy_apt; pause ;;
            3) uninstall_caddy_apt; pause ;;
            0) return 0 ;;
            *) print_warn "无效输入，请输入 0 到 3"; sleep 1 ;;
        esac
    done
}

# ------------------------------
# 2. Caddyfile 配置管理
# ------------------------------

quick_configure_caddyfile() {
    local cur_domain=""
    local cur_port=""
    local cur_webroot=""
    cur_domain="$(parse_current_domain)"
    cur_port="$(parse_current_port)"
    cur_webroot="$(parse_current_webroot)"

    echo "=== 快速配置 Caddyfile（终极版模板） ==="
    echo "提示：方括号里是默认值，直接按回车就能采用。"
    echo ""

    # 1. 输入域名
    local domain=""
    while true; do
        if [[ -n "$cur_domain" ]]; then
            read -r -p "请输入你的域名 [${cur_domain}]: " domain || exit 0
            domain="${domain:-$cur_domain}"
        else
            read -r -p "请输入你的域名（例如 sub.example.com）: " domain || exit 0
        fi
        # 去掉误输的协议头、空格和末尾斜杠
        domain="${domain#http://}"
        domain="${domain#https://}"
        domain="${domain%%/*}"
        domain="${domain//[[:space:]]/}"

        if [[ -z "$domain" || "$domain" != *.* ]]; then
            print_warn "域名格式看起来不对（例如需要包含点号，如 sub.example.com），请重新输入"
            continue
        fi
        break
    done

    # 2. 输入内部 HTTPS 回落端口
    local port=""
    while true; do
        read -r -p "请输入内部 HTTPS 回落端口 [${cur_port}]: " port || exit 0
        port="${port:-$cur_port}"
        if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
            print_warn "端口必须是 1 到 65535 之间的纯数字"
            continue
        fi
        if (( port == 443 || port == 80 )); then
            print_warn "不能填 ${port}！443 要留给 sing-box，80 要留给申请证书，请用 8001 这类高位端口"
            continue
        fi
        break
    done

    # 3. 输入网页根目录
    local webroot=""
    while true; do
        read -r -p "请输入静态网页目录 [${cur_webroot}]: " webroot || exit 0
        webroot="${webroot:-$cur_webroot}"
        if ! is_safe_webroot "$webroot"; then
            print_warn "路径无效或过于危险（必须是以 / 开头的具体子目录，如 /var/www/html）"
            continue
        fi
        if [[ "$webroot" == /root/* || "$webroot" == /home/* ]]; then
            print_warn "把网页放在 /root 或 /home 下会导致 caddy 用户无权读取（访问报 403），强烈建议使用 /var/www/html！"
            if ! confirm_yes_no "确认仍要使用 ${webroot} 吗？" "N"; then
                continue
            fi
        fi
        break
    done

    # 4. 预览配置并确认
    echo ""
    print_info "即将生成的 ${CADDYFILE} 内容预览："
    echo "------------------------------------------------"
    render_caddyfile "$domain" "$port" "$webroot"
    echo "------------------------------------------------"
    if ! confirm_yes_no "确认写入并应用以上配置吗？" "Y"; then
        print_info "已取消写入"
        return 0
    fi

    # 5. 写入临时文件并校验
    local tmp_file=""
    tmp_file="$(mktemp /tmp/Caddyfile.XXXXXX)"
    render_caddyfile "$domain" "$port" "$webroot" > "$tmp_file"

    if is_caddy_installed; then
        print_info "正在校验 Caddyfile 语法..."
        if ! caddy validate --config "$tmp_file" --adapter caddyfile >/dev/null 2>&1; then
            print_err "语法校验未通过！详细报错如下："
            caddy validate --config "$tmp_file" --adapter caddyfile || true
            rm -f "$tmp_file"
            return 1
        fi
        print_ok "语法校验通过 (Valid configuration)"
    else
        print_warn "当前尚未安装 Caddy，已跳过语法校验"
    fi

    # 6. 备份旧配置并替换
    mkdir -p "$(dirname "$CADDYFILE")"
    local bak_file=""
    bak_file="$(backup_caddyfile)"
    if [[ -n "$bak_file" ]]; then
        print_info "已备份原配置到：${bak_file}"
    fi

    mv -f "$tmp_file" "$CADDYFILE"
    chmod 644 "$CADDYFILE"
    fix_webroot_perms "$webroot"
    print_ok "已写入 ${CADDYFILE}"

    # 7. 若已安装 Caddy 则设置开机自启并重启
    if is_caddy_installed; then
        systemctl enable caddy >/dev/null 2>&1 || true
        print_info "正在重启 Caddy 使配置生效..."
        if systemctl restart caddy; then
            print_ok "Caddy 重启成功！现在 80 端口与 127.0.0.1:${port} 已就绪"
        else
            print_err "Caddy 启动失败！请到菜单 [5] 查看日志排查（常见原因：80 端口被占）"
        fi
    fi
}

preview_template_caddyfile() {
    echo "=== 默认终极版 Caddyfile 模板预览 ==="
    echo "------------------------------------------------"
    render_caddyfile "你的域名.com" "$DEFAULT_PORT" "$DEFAULT_WEBROOT"
    echo "------------------------------------------------"
    echo "关键设计说明（大白话）："
    echo "  • protocols h1 h2       : 关掉 HTTP/3，彻底防止响应头泄露 ${DEFAULT_PORT} 端口"
    echo "  • auto_https disable... : 关掉默认 80->${DEFAULT_PORT} 跳转，改由下方手动跳到 443"
    echo "  • bind 127.0.0.1        : 把网页锁在本机回环，外网无法直接扫到 ${DEFAULT_PORT}"
    echo "  • @hidden ... 404       : 禁止外人偷看 .git / .github / .env 文件"
    echo "  • encode zstd gzip      : 开启网页压缩，访问更快"
    echo "  • header { -Server }    : 隐藏 Server: Caddy 响应头"
}

view_current_caddyfile() {
    if [[ ! -f "$CADDYFILE" ]]; then
        print_warn "当前尚未生成 ${CADDYFILE}"
        return 0
    fi
    echo "=== 当前 ${CADDYFILE} 内容 ==="
    echo "------------------------------------------------"
    nl -ba "$CADDYFILE"
    echo "------------------------------------------------"
}

edit_caddyfile_manual() {
    if [[ ! -f "$CADDYFILE" ]]; then
        print_warn "未找到 ${CADDYFILE}，建议先用 [1] 快速配置生成后再编辑"
        if ! confirm_yes_no "是否仍要创建空白配置并编辑？" "N"; then
            return 0
        fi
        mkdir -p "$(dirname "$CADDYFILE")"
        touch "$CADDYFILE"
    fi

    local bak_file=""
    bak_file="$(backup_caddyfile)"
    if [[ -n "$bak_file" ]]; then
        print_info "编辑前已自动备份到：${bak_file}"
    fi

    local editor="${EDITOR:-nano}"
    if ! command -v "$editor" >/dev/null 2>&1; then
        if command -v nano >/dev/null 2>&1; then
            editor="nano"
        elif command -v vi >/dev/null 2>&1; then
            editor="vi"
        else
            print_err "未找到 nano 或 vi 编辑器，无法手动编辑"
            return 1
        fi
    fi

    while true; do
        "$editor" "$CADDYFILE"
        if ! is_caddy_installed; then
            print_warn "尚未安装 Caddy，无法校验语法，已保存修改"
            return 0
        fi

        echo ""
        print_info "正在自动校验语法..."
        if caddy validate --config "$CADDYFILE" --adapter caddyfile; then
            print_ok "语法校验通过！"
            if systemctl is-active --quiet caddy 2>/dev/null; then
                if confirm_yes_no "是否立即平滑重载 Caddy 让新配置生效？" "Y"; then
                    if systemctl reload caddy; then
                        print_ok "Caddy 已平滑重载生效"
                    else
                        print_warn "reload 失败，尝试改为 restart..."
                        systemctl restart caddy && print_ok "Caddy 已重启生效" || print_err "重启失败，请查看日志"
                    fi
                fi
            else
                if confirm_yes_no "Caddy 当前未运行，是否立即启动？" "Y"; then
                    systemctl start caddy && print_ok "Caddy 已启动" || print_err "启动失败，请查看日志"
                fi
            fi
            return 0
        else
            print_err "语法校验失败！请检查是否多打了中文引号、少写了大括号等"
            echo "  1. 重新打开编辑器继续修改"
            echo "  2. 放弃本次修改，恢复刚刚的备份"
            echo "  3. 暂不处理，直接返回（注意此时配置是有错的）"
            read -r -p "请选择 [1-3]: " fix_choice || exit 0
            case "$fix_choice" in
                1) continue ;;
                2)
                    if [[ -n "$bak_file" && -f "$bak_file" ]]; then
                        cp -f "$bak_file" "$CADDYFILE"
                        print_ok "已恢复为编辑前的备份"
                    else
                        print_warn "没有可用备份"
                    fi
                    return 0
                    ;;
                *) return 0 ;;
            esac
        fi
    done
}

restore_caddyfile_backup() {
    if [[ ! -d "$BACKUP_DIR" ]]; then
        print_warn "目前还没有任何历史备份"
        return 0
    fi

    local backups=()
    mapfile -t backups < <(ls -1t "${BACKUP_DIR}"/Caddyfile.bak.* 2>/dev/null | head -n 10)
    if [[ ${#backups[@]} -eq 0 ]]; then
        print_warn "目前还没有任何历史备份"
        return 0
    fi

    echo "=== 最近 ${#backups[@]} 份历史备份 ==="
    local i=1
    for f in "${backups[@]}"; do
        printf "  %d. %s\n" "$i" "$(basename "$f")"
        ((i++))
    done
    echo "  0. 取消返回"
    echo ""

    local idx=""
    read -r -p "请输入要恢复的备份编号 [0-${#backups[@]}]: " idx || exit 0
    if [[ "$idx" == "0" || -z "$idx" ]]; then
        return 0
    fi
    if [[ ! "$idx" =~ ^[0-9]+$ ]] || (( idx < 1 || idx > ${#backups[@]} )); then
        print_warn "编号无效"
        return 1
    fi

    local chosen="${backups[$((idx - 1))]}"
    echo ""
    print_info "备份文件预览 ($(basename "$chosen"))："
    echo "------------------------------------------------"
    cat "$chosen"
    echo "------------------------------------------------"

    if is_caddy_installed; then
        if ! caddy validate --config "$chosen" --adapter caddyfile >/dev/null 2>&1; then
            print_warn "注意：该备份文件当前无法通过 caddy validate 校验！"
        fi
    fi

    if ! confirm_yes_no "确认用此备份覆盖当前 ${CADDYFILE} 吗？" "N"; then
        print_info "已取消恢复"
        return 0
    fi

    backup_caddyfile >/dev/null || true
    cp -f "$chosen" "$CADDYFILE"
    print_ok "已恢复备份：$(basename "$chosen")"

    if is_caddy_installed && confirm_yes_no "是否立即重启 Caddy 使恢复的配置生效？" "Y"; then
        systemctl restart caddy && print_ok "Caddy 已重启生效" || print_err "重启失败，请检查日志"
    fi
}

menu_caddyfile() {
    while true; do
        clear
        local cur_domain=""
        local cur_port=""
        local cur_webroot=""
        cur_domain="$(parse_current_domain)"
        cur_port="$(parse_current_port)"
        cur_webroot="$(parse_current_webroot)"

        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b          2. Caddyfile 配置管理%b\n" "${BOLD}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "  当前域名: %s  |  回落端口: 127.0.0.1:%s\n" "${cur_domain:-未配置}" "$cur_port"
        printf "  网页目录: %s\n" "$cur_webroot"
        echo "------------------------------------------------"
        echo "  1. 快速配置（输入域名，套用终极版模板）"
        echo "  2. 预览默认终极版模板"
        echo "  3. 查看当前正在用的配置"
        echo "  4. 手动修改配置（退出时自动检查语法）"
        echo "  5. 恢复历史备份"
        echo "------------------------------------------------"
        echo "  0. 返回主菜单"
        echo "================================================"
        read -r -p "请输入数字 [0-5]: " choice || exit 0
        echo ""
        case "$choice" in
            1) quick_configure_caddyfile; pause ;;
            2) preview_template_caddyfile; pause ;;
            3) view_current_caddyfile; pause ;;
            4) edit_caddyfile_manual; pause ;;
            5) restore_caddyfile_backup; pause ;;
            0) return 0 ;;
            *) print_warn "无效输入，请输入 0 到 5"; sleep 1 ;;
        esac
    done
}

# ------------------------------
# 3. 静态网站部署 (GitHub 公开仓库)
# ------------------------------

ensure_git_installed() {
    if command -v git >/dev/null 2>&1; then
        return 0
    fi
    print_info "未检测到 git，正在自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y git
    else
        print_err "未找到 apt-get，请先手动安装 git"
        return 1
    fi
}

deploy_from_github() {
    ensure_git_installed || return 1

    local default_root=""
    default_root="$(parse_current_webroot)"
    local webroot=""
    read -r -p "目标网页目录 [${default_root}]: " webroot || exit 0
    webroot="${webroot:-$default_root}"
    if ! is_safe_webroot "$webroot"; then
        print_err "目录路径不合法或太危险：${webroot}"
        return 1
    fi

    local old_url=""
    if [[ -d "${webroot}/.git" ]]; then
        old_url="$(git -c safe.directory="$webroot" -C "$webroot" remote get-url origin 2>/dev/null || true)"
    fi

    local repo_url=""
    while true; do
        if [[ -n "$old_url" ]]; then
            read -r -p "请输入 GitHub 公开仓库地址 [${old_url}]: " repo_url || exit 0
            repo_url="${repo_url:-$old_url}"
        else
            read -r -p "请输入 GitHub 公开仓库地址（例如 https://github.com/user/site.git）: " repo_url || exit 0
        fi
        repo_url="${repo_url//[[:space:]]/}"
        if [[ ! "$repo_url" =~ ^https?:// ]]; then
            print_warn "请填写以 https:// 开头的公开仓库地址"
            continue
        fi
        break
    done

    local branch=""
    read -r -p "请输入分支名（直接回车使用仓库默认分支）: " branch || exit 0
    branch="${branch//[[:space:]]/}"

    # 先克隆到临时目录，确保拉取成功再替换正式目录，避免拉取失败把原网站删空
    local stage_dir=""
    stage_dir="$(mktemp -d /tmp/caddy-site.XXXXXX)"
    print_info "正在从 GitHub 浅克隆仓库..."

    local clone_ok=0
    if [[ -n "$branch" ]]; then
        if git clone --depth 1 --branch "$branch" "$repo_url" "$stage_dir/repo"; then
            clone_ok=1
        fi
    else
        if git clone --depth 1 "$repo_url" "$stage_dir/repo"; then
            clone_ok=1
        fi
    fi

    if (( clone_ok == 0 )); then
        print_err "拉取仓库失败！请检查地址是否正确、仓库是否为公开 (Public)、分支是否存在。"
        rm -rf "$stage_dir"
        return 1
    fi

    if [[ -d "$webroot" && -n "$(ls -A "$webroot" 2>/dev/null)" ]]; then
        print_warn "目录 ${webroot} 中当前已有文件，即将替换为刚拉取的新网站"
        if ! confirm_yes_no "确认替换吗？" "Y"; then
            rm -rf "$stage_dir"
            print_info "已取消部署"
            return 0
        fi
    fi

    rm -rf "$webroot"
    mkdir -p "$(dirname "$webroot")"
    mv "$stage_dir/repo" "$webroot"
    rm -rf "$stage_dir"

    fix_webroot_perms "$webroot"

    print_ok "静态网站已成功部署到 ${webroot}！"
    if [[ ! -f "${webroot}/index.html" ]]; then
        print_warn "未在仓库根目录找到 index.html！请确认你推送的是编译好的纯静态文件（index.html 必须在根目录）。"
    fi
    local latest_commit=""
    latest_commit="$(git -c safe.directory="$webroot" -C "$webroot" log -1 --format="%h %ci %s" 2>/dev/null || true)"
    if [[ -n "$latest_commit" ]]; then
        print_info "当前版本：${latest_commit}"
    fi
}

update_from_github() {
    ensure_git_installed || return 1

    local webroot=""
    webroot="$(parse_current_webroot)"
    if ! is_safe_webroot "$webroot"; then
        print_err "当前解析到的网页目录不安全：${webroot}"
        return 1
    fi

    if [[ ! -d "${webroot}/.git" ]]; then
        print_warn "${webroot} 不是从 GitHub 拉取的 Git 仓库，无法直接更新"
        print_info "请先使用 [1] 从 GitHub 公开仓库拉取网站"
        return 1
    fi

    local remote_url=""
    remote_url="$(git -c safe.directory="$webroot" -C "$webroot" remote get-url origin 2>/dev/null || true)"
    print_info "网页目录：${webroot}"
    print_info "仓库地址：${remote_url:-未知}"
    print_info "正在从 GitHub 同步最新内容..."

    if ! git -c safe.directory="$webroot" -C "$webroot" fetch --depth 1 origin; then
        print_err "连接 GitHub 拉取更新失败，请检查网络或仓库状态"
        return 1
    fi

    if ! git -c safe.directory="$webroot" -C "$webroot" reset --hard FETCH_HEAD; then
        print_err "同步最新文件失败"
        return 1
    fi
    git -c safe.directory="$webroot" -C "$webroot" clean -fd >/dev/null 2>&1 || true

    fix_webroot_perms "$webroot"

    local latest_commit=""
    latest_commit="$(git -c safe.directory="$webroot" -C "$webroot" log -1 --format="%h %ci %s" 2>/dev/null || true)"
    print_ok "网站已更新到最新版本！${latest_commit:+（${latest_commit}）}"
    print_info "纯静态文件更新不需要重启 Caddy，刷新浏览器即可看到效果。"
}

create_default_test_page() {
    local webroot=""
    webroot="$(parse_current_webroot)"
    if ! is_safe_webroot "$webroot"; then
        print_err "当前解析到的网页目录不安全：${webroot}"
        return 1
    fi

    if [[ -d "$webroot" && -n "$(ls -A "$webroot" 2>/dev/null)" ]]; then
        print_warn "目录 ${webroot} 已有文件，生成测试页会覆盖其中的 index.html"
        if ! confirm_yes_no "确认继续生成临时默认测试页吗？" "N"; then
            print_info "已取消"
            return 0
        fi
    fi

    mkdir -p "$webroot"
    cat > "${webroot}/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Personal Notes</title>
  <style>
    :root {
      color-scheme: light dark;
      --bg: #0f172a;
      --card: #1e293b;
      --text: #e2e8f0;
      --muted: #94a3b8;
      --accent: #38bdf8;
    }
    @media (prefers-color-scheme: light) {
      :root {
        --bg: #f8fafc;
        --card: #ffffff;
        --text: #0f172a;
        --muted: #64748b;
        --accent: #0284c7;
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      display: grid;
      place-items: center;
      background: var(--bg);
      color: var(--text);
      font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
      padding: 24px;
    }
    main {
      max-width: 560px;
      width: 100%;
      background: var(--card);
      border-radius: 16px;
      padding: 36px 32px;
      box-shadow: 0 20px 50px rgba(0, 0, 0, 0.15);
    }
    h1 {
      margin: 0 0 12px;
      font-size: 1.75rem;
      letter-spacing: -0.02em;
    }
    p {
      margin: 0 0 16px;
      line-height: 1.7;
      color: var(--muted);
    }
    .tag {
      display: inline-block;
      font-size: 0.8rem;
      color: var(--accent);
      letter-spacing: 0.08em;
      text-transform: uppercase;
      margin-bottom: 10px;
    }
  </style>
</head>
<body>
  <main>
    <div class="tag">Online</div>
    <h1>Welcome</h1>
    <p>Everything is up and running smoothly. New articles and projects will be published here soon.</p>
  </main>
</body>
</html>
EOF
    fix_webroot_perms "$webroot"
    print_ok "已在 ${webroot}/index.html 生成临时测试页"
}

show_webroot_info() {
    local webroot=""
    webroot="$(parse_current_webroot)"
    echo "=== 当前静态网站目录状态 ==="
    echo "  目录路径  : ${webroot}"
    if [[ ! -d "$webroot" ]]; then
        print_warn "目录尚不存在"
        return 0
    fi
    local owner=""
    local file_count=0
    owner="$(stat -c '%U:%G' "$webroot" 2>/dev/null || echo '未知')"
    file_count="$(find "$webroot" -maxdepth 2 -type f 2>/dev/null | wc -l)"
    echo "  目录归属  : ${owner}"
    echo "  文件数量  : ${file_count} 个（含二级目录）"
    if [[ -f "${webroot}/index.html" ]]; then
        echo "  首页文件  : index.html 存在"
    else
        echo "  首页文件  : 未找到 index.html"
    fi

    if [[ -d "${webroot}/.git" ]] && command -v git >/dev/null 2>&1; then
        local remote_url=""
        local last_log=""
        remote_url="$(git -c safe.directory="$webroot" -C "$webroot" remote get-url origin 2>/dev/null || echo '未知')"
        last_log="$(git -c safe.directory="$webroot" -C "$webroot" log -1 --format="%h %ci %s" 2>/dev/null || echo '无提交记录')"
        echo "  Git 仓库  : ${remote_url}"
        echo "  最近提交  : ${last_log}"
    else
        echo "  Git 仓库  : 非 Git 仓库（纯本地文件）"
    fi
}

menu_website() {
    while true; do
        clear
        local cur_webroot=""
        cur_webroot="$(parse_current_webroot)"

        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b      3. 静态网站部署 (GitHub 公开仓库)%b\n" "${BOLD}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "  网站目录: %b\n" "$(get_webroot_status_text "$cur_webroot")"
        echo "------------------------------------------------"
        echo "  1. 从 GitHub 公开仓库拉取网站（首次部署/换仓库）"
        echo "  2. 一键更新网站（同步 GitHub 最新内容）"
        echo "  3. 生成临时默认测试页（新机救急/测试用）"
        echo "  4. 查看当前网站目录详情"
        echo "------------------------------------------------"
        echo "  0. 返回主菜单"
        echo "================================================"
        read -r -p "请输入数字 [0-4]: " choice || exit 0
        echo ""
        case "$choice" in
            1) deploy_from_github; pause ;;
            2) update_from_github; pause ;;
            3) create_default_test_page; pause ;;
            4) show_webroot_info; pause ;;
            0) return 0 ;;
            *) print_warn "无效输入，请输入 0 到 4"; sleep 1 ;;
        esac
    done
}

# ------------------------------
# 4. 服务控制
# ------------------------------

service_action() {
    local action="$1"
    if ! is_caddy_installed; then
        print_err "尚未安装 Caddy，请先到主菜单 [1] 安装"
        return 1
    fi

    case "$action" in
        start)
            systemctl start caddy && print_ok "Caddy 已启动" || print_err "启动失败，请到菜单 [5] 查看日志"
            ;;
        restart)
            if [[ -f "$CADDYFILE" ]] && ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
                print_err "Caddyfile 语法校验不通过，已阻止重启！请先去菜单 [2] 检查配置"
                caddy validate --config "$CADDYFILE" --adapter caddyfile || true
                return 1
            fi
            systemctl restart caddy && print_ok "Caddy 已重启" || print_err "重启失败，请到菜单 [5] 查看日志"
            ;;
        reload)
            if [[ ! -f "$CADDYFILE" ]]; then
                print_err "未找到 ${CADDYFILE}"
                return 1
            fi
            if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
                print_err "语法校验不通过，已放弃重载！"
                caddy validate --config "$CADDYFILE" --adapter caddyfile || true
                return 1
            fi
            if systemctl is-active --quiet caddy 2>/dev/null; then
                systemctl reload caddy && print_ok "Caddy 配置已平滑重载" || print_err "重载失败，请尝试重启或查看日志"
            else
                print_warn "Caddy 当前未运行，将直接启动..."
                systemctl start caddy && print_ok "Caddy 已启动" || print_err "启动失败"
            fi
            ;;
        stop)
            systemctl stop caddy && print_ok "Caddy 已停止" || print_err "停止失败"
            ;;
        toggle_enable)
            if systemctl is-enabled --quiet caddy 2>/dev/null; then
                systemctl disable caddy && print_ok "已关闭 Caddy 开机自启"
            else
                systemctl enable caddy && print_ok "已开启 Caddy 开机自启"
            fi
            ;;
        status)
            systemctl status caddy --no-pager || true
            ;;
    esac
}

menu_service() {
    while true; do
        clear
        local enabled_text="未知"
        if is_caddy_installed; then
            if systemctl is-enabled --quiet caddy 2>/dev/null; then
                enabled_text="${GREEN}已开启${NC}"
            else
                enabled_text="${YELLOW}未开启${NC}"
            fi
        fi

        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b             4. Caddy 服务控制%b\n" "${BOLD}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "  运行状态: %b  |  开机自启: %b\n" "$(get_caddy_status_text)" "$enabled_text"
        echo "------------------------------------------------"
        echo "  1. 启动 Caddy"
        echo "  2. 重启 Caddy"
        echo "  3. 平滑重载配置（先检查语法再 reload）"
        echo "  4. 停止 Caddy"
        echo "  5. 开启 / 关闭开机自启"
        echo "  6. 查看详细运行状态 (systemctl status)"
        echo "------------------------------------------------"
        echo "  0. 返回主菜单"
        echo "================================================"
        read -r -p "请输入数字 [0-6]: " choice || exit 0
        echo ""
        case "$choice" in
            1) service_action start; pause ;;
            2) service_action restart; pause ;;
            3) service_action reload; pause ;;
            4) service_action stop; pause ;;
            5) service_action toggle_enable; pause ;;
            6) service_action status; pause ;;
            0) return 0 ;;
            *) print_warn "无效输入，请输入 0 到 6"; sleep 1 ;;
        esac
    done
}

# ------------------------------
# 5. 一键体检 & 排障日志
# ------------------------------

run_full_diagnostics() {
    local domain=""
    local port=""
    local webroot=""
    domain="$(parse_current_domain)"
    port="$(parse_current_port)"
    webroot="$(parse_current_webroot)"

    echo "================================================"
    echo "              Caddy 一键全项体检报告"
    echo "================================================"
    echo "  检测域名: ${domain:-未配置}  |  目标回落端口: 127.0.0.1:${port}"
    echo "  网站目录: ${webroot}"
    echo "------------------------------------------------"

    # 1. 服务状态
    if ! is_caddy_installed; then
        printf "  ❌ [1/6] Caddy 未安装\n"
        echo "================================================"
        return 0
    fi
    if systemctl is-active --quiet caddy 2>/dev/null; then
        printf "  ✅ [1/6] Caddy 服务运行正常 (%s)\n" "$(get_caddy_version)"
    else
        printf "  ❌ [1/6] Caddy 服务未运行，请先启动或查看日志\n"
    fi

    # 2. 配置文件语法
    if [[ -f "$CADDYFILE" ]]; then
        if caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
            printf "  ✅ [2/6] Caddyfile 语法校验通过\n"
        else
            printf "  ❌ [2/6] Caddyfile 语法存在错误\n"
        fi
    else
        printf "  ❌ [2/6] 未找到 %s\n" "$CADDYFILE"
    fi

    # 3. 端口监听安全检查
    if command -v ss >/dev/null 2>&1; then
        local tcp_listen=""
        local udp_listen=""
        tcp_listen="$(ss -tlnp 2>/dev/null || true)"
        udp_listen="$(ss -ulnp 2>/dev/null || true)"

        if echo "$tcp_listen" | grep -qE ':80\b.*caddy'; then
            printf "  ✅ [3/6] TCP 80 端口正常由 Caddy 监听（用于证书申请和跳 HTTPS）\n"
        else
            printf "  ⚠️ [3/6] TCP 80 端口未由 Caddy 监听（可能影响证书自动申请/续期）\n"
        fi

        if echo "$tcp_listen" | grep -qE "127\.0\.0\.1:${port}\b"; then
            printf "  ✅ [3/6] TCP %s 仅绑定在 127.0.0.1，外网无法直连\n" "$port"
        elif echo "$tcp_listen" | grep -qE ":${port}\b"; then
            printf "  ❌ [3/6] TCP %s 似乎暴露在了公网地址上，请检查 bind 127.0.0.1！\n" "$port"
        else
            printf "  ❌ [3/6] 未检测到端口 %s 在监听\n" "$port"
        fi

        if echo "$tcp_listen" | grep -qE ':443\b.*caddy'; then
            printf "  ❌ [3/6] Caddy 占用了 443 端口，会与 sing-box 冲突！\n"
        elif echo "$tcp_listen" | grep -qE ':443\b.*sing-box'; then
            printf "  ✅ [3/6] TCP 443 端口正由 sing-box 监听，Caddy 未抢占\n"
        else
            printf "  ℹ️ [3/6] Caddy 未占用 443 端口（当前 443 尚空闲，可继续部署 sing-box）\n"
        fi

        if echo "$udp_listen" | grep -qE ":${port}\b.*caddy"; then
            printf "  ❌ [3/6] 检测到 UDP %s 在监听，HTTP/3 未彻底关闭！\n" "$port"
        else
            printf "  ✅ [3/6] UDP %s 未监听（HTTP/3 已关闭）\n" "$port"
        fi
    else
        printf "  ℹ️ [3/6] 系统缺少 ss 命令，跳过端口检查\n"
    fi

    # 4. 证书状态检查
    if [[ -n "$domain" ]]; then
        local cert_file=""
        cert_file="$(find_domain_cert "$domain")"
        if [[ -n "$cert_file" && -f "$cert_file" ]]; then
            if command -v openssl >/dev/null 2>&1; then
                local issuer=""
                local end_date=""
                local end_ts=0
                local now_ts=0
                local days_left=""
                issuer="$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
                end_date="$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
                end_ts="$(date -d "$end_date" +%s 2>/dev/null || echo 0)"
                now_ts="$(date +%s)"
                if (( end_ts > 0 )); then
                    days_left="$(( (end_ts - now_ts) / 86400 )) 天"
                else
                    days_left="未知"
                fi
                if [[ "$issuer" == *"STAGING"* ]]; then
                    printf "  ⚠️ [4/6] 签发的是测试证书 (STAGING)，浏览器会报错\n"
                else
                    printf "  ✅ [4/6] 正式 HTTPS 证书已就绪，剩余有效期约 %s\n" "$days_left"
                fi
                printf "      颁发机构: %s\n" "$issuer"
            else
                printf "  ✅ [4/6] 证书文件已存在：%s\n" "$cert_file"
            fi
        else
            printf "  ❌ [4/6] 尚未找到 %s 的证书文件（若刚配置好，请等 10 秒再测或查证书日志）\n" "$domain"
        fi
    else
        printf "  ⚠️ [4/6] 未配置域名，跳过证书检查\n"
    fi

    # 5. 本机 SNI 访问 + Alt-Svc 泄密检测 + .git 屏蔽检测
    if [[ -n "$domain" ]] && command -v curl >/dev/null 2>&1; then
        local headers=""
        local curl_rc=0
        headers="$(curl -sSI --max-time 5 --resolve "${domain}:${port}:127.0.0.1" "https://${domain}:${port}/" 2>/dev/null)" || curl_rc=$?
        if (( curl_rc != 0 )); then
            headers="$(curl -skSI --max-time 5 --resolve "${domain}:${port}:127.0.0.1" "https://${domain}:${port}/" 2>/dev/null)" || curl_rc=$?
            if (( curl_rc == 0 )); then
                printf "  ⚠️ [5/6] 本机 HTTPS 仅在忽略证书(-k)时通畅（证书可能还在签发中）\n"
            fi
        fi

        if (( curl_rc == 0 )) && [[ -n "$headers" ]]; then
            local status_line=""
            status_line="$(echo "$headers" | head -n 1 | tr -d '\r')"
            printf "  ✅ [5/6] 本机 SNI 回环访问正常 (%s)\n" "$status_line"

            if echo "$headers" | grep -qi '^alt-svc:'; then
                local altsvc_val=""
                altsvc_val="$(echo "$headers" | grep -i '^alt-svc:' | head -n 1 | tr -d '\r')"
                printf "  ❌ [5/6] 发现 Alt-Svc 泄密头：%s\n" "$altsvc_val"
            else
                printf "  ✅ [5/6] 响应头无 Alt-Svc，未泄露内部端口 %s\n" "$port"
            fi

            if [[ -d "${webroot}/.git" ]]; then
                local git_code=""
                git_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "${domain}:${port}:127.0.0.1" "https://${domain}:${port}/.git/config" 2>/dev/null || echo '000')"
                if [[ "$git_code" == "404" ]]; then
                    printf "  ✅ [5/6] /.git/config 已成功屏蔽（返回 404）\n"
                else
                    printf "  ⚠️ [5/6] /.git/config 返回状态码 %s（预期为 404，请检查 @hidden 规则）\n" "$git_code"
                fi
            fi
        else
            printf "  ❌ [5/6] 本机 SNI 回环请求失败（curl 退出码 %s），Caddy 可能未正常运行\n" "$curl_rc"
        fi
    else
        printf "  ⚠️ [5/6] 未配置域名或缺少 curl，跳过本机访问测试\n"
    fi

    # 6. 网站目录与权限检查
    if [[ -d "$webroot" ]]; then
        if [[ -f "${webroot}/index.html" ]]; then
            if id caddy >/dev/null 2>&1; then
                if su -s /bin/sh caddy -c "test -r '${webroot}/index.html'" 2>/dev/null; then
                    printf "  ✅ [6/6] 网页目录 %s 及 index.html 权限正常\n" "$webroot"
                else
                    printf "  ❌ [6/6] caddy 用户无权读取 %s/index.html，请重新部署网页或执行授权\n" "$webroot"
                fi
            else
                printf "  ✅ [6/6] 网页目录 %s 存在且包含 index.html\n" "$webroot"
            fi
        else
            printf "  ⚠️ [6/6] 网页目录 %s 存在，但缺少 index.html（访问首页可能会 404）\n" "$webroot"
        fi
    else
        printf "  ❌ [6/6] 网页目录 %s 不存在\n" "$webroot"
    fi

    echo "================================================"
}

view_cert_logs() {
    echo "=== Caddy 证书与报错日志 (最近 100 条筛选) ==="
    echo "------------------------------------------------"
    local out=""
    out="$(journalctl -u caddy -n 100 --no-pager 2>/dev/null | grep -iE 'acme|challenge|certificate|error|warn' || true)"
    if [[ -n "$out" ]]; then
        echo "$out"
    else
        print_info "最近 100 条日志里没有证书或报错关键词，以下显示最近 30 条日志："
        journalctl -u caddy -n 30 --no-pager 2>/dev/null || true
    fi
    echo "------------------------------------------------"
}

view_recent_logs() {
    echo "=== Caddy 最近 50 条完整日志 ==="
    echo "------------------------------------------------"
    journalctl -u caddy -n 50 --no-pager 2>/dev/null || true
    echo "------------------------------------------------"
}

follow_live_logs() {
    echo "=== 正在实时查看 Caddy 日志（按 Ctrl+C 返回菜单） ==="
    trap ':' INT
    journalctl -u caddy -f --no-pager 2>/dev/null || true
    trap - INT
    echo ""
}

menu_diagnostics() {
    while true; do
        clear
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b            5. 一键体检 & 排障日志%b\n" "${BOLD}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        echo "  1. 一键全项体检（服务 / 端口 / 证书 / 防泄密 / 权限）"
        echo "  2. 查看证书申请与报错日志"
        echo "  3. 查看最近 50 条完整日志"
        echo "  4. 实时滚动查看日志（Ctrl+C 返回）"
        echo "------------------------------------------------"
        echo "  0. 返回主菜单"
        echo "================================================"
        read -r -p "请输入数字 [0-4]: " choice || exit 0
        echo ""
        case "$choice" in
            1) run_full_diagnostics; pause ;;
            2) view_cert_logs; pause ;;
            3) view_recent_logs; pause ;;
            4) follow_live_logs; pause ;;
            0) return 0 ;;
            *) print_warn "无效输入，请输入 0 到 4"; sleep 1 ;;
        esac
    done
}

# ------------------------------
# 6. 更新脚本 & 7. 卸载脚本
# ------------------------------

self_update_script() {
    if ! command -v curl >/dev/null 2>&1; then
        print_err "未检测到 curl 命令，无法从 GitHub 下载更新（可先运行 apt install -y curl）"
        return 1
    fi

    echo "=== 更新脚本 ==="
    echo "  当前版本: ${SCRIPT_VERSION}"
    echo "  更新源  : ${DEFAULT_SCRIPT_URL}"
    echo ""

    local tmp_script=""
    tmp_script="$(mktemp /tmp/caddy-mgr.XXXXXX)"
    print_info "正在从 GitHub 下载最新脚本..."

    if ! curl -fsSL --max-time 20 "$DEFAULT_SCRIPT_URL" -o "$tmp_script"; then
        print_err "下载失败！请检查网络连通性或仓库地址是否正确。"
        rm -f "$tmp_script"
        return 1
    fi

    if [[ ! -s "$tmp_script" ]]; then
        print_err "下载到的文件为空，已取消更新"
        rm -f "$tmp_script"
        return 1
    fi

    sed -i 's/\r$//' "$tmp_script"

    local first_line=""
    first_line="$(head -n 1 "$tmp_script" 2>/dev/null || true)"
    if [[ "$first_line" != "#!/usr/bin/env bash"* ]]; then
        print_err "下载内容不是有效的 Bash 脚本（可能返回了网页），已安全中止更新"
        rm -f "$tmp_script"
        return 1
    fi

    if ! bash -n "$tmp_script" >/dev/null 2>&1; then
        print_err "下载的新脚本语法校验未通过，已安全中止更新："
        bash -n "$tmp_script" || true
        rm -f "$tmp_script"
        return 1
    fi

    local new_ver=""
    new_ver="$(grep -m1 '^readonly SCRIPT_VERSION=' "$tmp_script" 2>/dev/null | cut -d'"' -f2 || true)"
    new_ver="${new_ver:-未知版本}"

    if [[ -f "$SHORTCUT_PATH" ]] && cmp -s "$tmp_script" "$SHORTCUT_PATH" 2>/dev/null; then
        print_ok "当前已经是最新版本 (${SCRIPT_VERSION})，无需更新！"
        rm -f "$tmp_script"
        return 0
    fi

    if ! cp -f "$tmp_script" "$SHORTCUT_PATH" || ! chmod +x "$SHORTCUT_PATH"; then
        print_err "更新 ${SHORTCUT_PATH} 失败，请检查文件权限"
        rm -f "$tmp_script"
        return 1
    fi

    local self_path="${BASH_SOURCE[0]:-}"
    if [[ -n "$self_path" && -e "$self_path" ]]; then
        local resolved_self=""
        local resolved_target=""
        resolved_self="$(readlink -f "$self_path" 2>/dev/null || echo "$self_path")"
        resolved_target="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || echo "$SHORTCUT_PATH")"
        if [[ "$resolved_self" != "$resolved_target" && -w "$resolved_self" ]]; then
            cp -f "$tmp_script" "$resolved_self" && chmod +x "$resolved_self" || true
        fi
    fi

    rm -f "$tmp_script"
    print_ok "脚本更新完成：${SCRIPT_VERSION} -> ${new_ver}，即将自动重新打开新版菜单..."
    sleep 1
    exec "$SHORTCUT_PATH"
}

uninstall_self_script() {
    echo "=== 卸载脚本 ==="
    print_info "注意：此操作仅删除本管理脚本（不会卸载 Caddy，也不会删除配置、证书和网站文件）。"
    echo ""

    local answer=""
    read -r -p "是否确认卸载脚本？[y/N]: " answer || exit 0
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        print_info "已取消卸载（仅输入 y 或 Y 才会删除）"
        return 0
    fi

    local self_path="${BASH_SOURCE[0]:-}"
    local resolved_self=""
    if [[ -n "$self_path" ]]; then
        resolved_self="$(readlink -f "$self_path" 2>/dev/null || echo "$self_path")"
    fi

    if [[ -e "$SHORTCUT_PATH" ]]; then
        rm -f "$SHORTCUT_PATH"
        print_ok "已删除快捷命令：${SHORTCUT_PATH}"
    fi

    if [[ -n "$resolved_self" && "$resolved_self" != "$SHORTCUT_PATH" && -f "$resolved_self" ]]; then
        rm -f "$resolved_self"
        print_ok "已删除脚本文件：${resolved_self}"
    fi

    hash -r 2>/dev/null || true
    print_ok "脚本已卸载完成。"
    exit 0
}

# ------------------------------
# 主菜单
# ------------------------------

main_menu() {
    while true; do
        clear
        local cur_domain=""
        local cur_port=""
        local cur_webroot=""
        cur_domain="$(parse_current_domain)"
        cur_port="$(parse_current_port)"
        cur_webroot="$(parse_current_webroot)"

        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "%b     Caddy 管理脚本 %s (Reality 自偷专用)%b\n" "${BOLD}" "${SCRIPT_VERSION}" "${NC}"
        printf "%b================================================%b\n" "${CYAN}" "${NC}"
        printf "  运行状态 : %b  |  版本 : %s\n" "$(get_caddy_status_text)" "$(get_caddy_version)"
        printf "  当前域名 : %-18s |  端口 : 127.0.0.1:%s\n" "${cur_domain:-未配置}" "$cur_port"
        printf "  HTTPS证书: %b\n" "$(get_cert_status_text "$cur_domain")"
        printf "  网页目录 : %b\n" "$(get_webroot_status_text "$cur_webroot")"
        echo "------------------------------------------------"
        echo "  1. 安装 / 更新 / 卸载 Caddy"
        echo "  2. Caddyfile 配置管理"
        echo "  3. 静态网站部署 (GitHub 拉取/更新)"
        echo "  4. 服务控制 (启动 / 重启 / 重载 / 停止)"
        echo "  5. 一键体检 & 排障日志"
        echo "  6. 更新脚本"
        echo "  7. 卸载脚本"
        echo "------------------------------------------------"
        echo "  0. 退出脚本  (快捷命令: cm)"
        echo "================================================"
        read -r -p "请输入数字 [0-7]: " choice || exit 0
        echo ""
        case "$choice" in
            1) menu_install ;;
            2) menu_caddyfile ;;
            3) menu_website ;;
            4) menu_service ;;
            5) menu_diagnostics ;;
            6) self_update_script; pause ;;
            7) uninstall_self_script; pause ;;
            0) echo "已退出，以后输入 cm 可随时再次打开。"; exit 0 ;;
            *) print_warn "无效输入，请输入 0 到 7"; sleep 1 ;;
        esac
    done
}

main() {
    check_root
    ensure_shortcut
    main_menu
}

main "$@"
