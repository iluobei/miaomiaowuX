#!/bin/bash
# 妙妙屋 X 便携安装。仅管理当前目录中由本脚本安装的实例。
set -eo pipefail

VERSION="v0.6.8-beta.10"
GITHUB_REPO="iluobei/miaomiaowuX"
SCRIPT_URL="https://raw.githubusercontent.com/$GITHUB_REPO/main/quick-install.sh"
RELEASE_URL="https://github.com/$GITHUB_REPO/releases/download/$VERSION"
VERSION_FILE=".version"
PORT_FILE=".port"
PRODUCT_FILE=".mmwx-quick"
PID_FILE=".mmwx.pid"
STAGE=""

fail() {
    echo "错误：$*" >&2
    exit 1
}

# 动作共用入口，先核对产品，再联网、创建文件或操作进程。
# .version 和 .port 两个产品都有，不能拿它们推断这是妙妙屋 X。
check_installation() {
    local action="$1" path
    for path in mmw mmw.bak mmw.log mmw.pid .mmw.pid .mmw-quick mmw-linux-amd64 mmw-linux-arm64 mmw.db data/mmw.db; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            fail "发现旧版妙妙屋（mmw）。不支持直接升级到妙妙屋 X。请保留旧目录及备份，在空目录单独安装妙妙屋 X。"
        fi
    done
    for path in "$PRODUCT_FILE" "$VERSION_FILE" "$PORT_FILE" "$PID_FILE" mmwx mmwx.bak mmwx.log; do
        if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
            fail "安装文件异常（${path}），已停止。"
        fi
    done
    for path in data subscribes; do
        if [ -L "$path" ] || { [ -e "$path" ] && [ ! -d "$path" ]; }; then
            fail "请勿在当前目录使用外部数据路径（${path}）。"
        fi
    done

    if [ -f "$PRODUCT_FILE" ]; then
        [ "$(cat "$PRODUCT_FILE")" = "$GITHUB_REPO" ] || fail "无法确认产品归属，已停止。"
    elif [ "$action" != install ]; then
        fail "当前目录没有妙妙屋 X 快速安装标记。请使用原安装方式管理。"
    else
        for path in mmwx mmwx.bak mmwx.log "$PID_FILE" "$VERSION_FILE" "$PORT_FILE" data subscribes mmwx.db; do
            [ ! -e "$path" ] || fail "发现已有程序或数据（${path}），无法确认产品归属。请在空目录安装。"
        done
    fi
    if [ "$action" = install ]; then
        [ ! -e mmwx ] && [ ! -e "$PID_FILE" ] || fail "此处已安装妙妙屋 X，请使用 update。"
    else
        [ -x ./mmwx ] || fail "没有找到可运行的妙妙屋 X（mmwx）。"
    fi
}

download() {
    if command -v curl >/dev/null; then
        curl -fsSL --proto '=https' --retry 3 --connect-timeout 15 --max-time 300 -o "$2" "$1"
    else
        wget -q -O "$2" "$1"
    fi
}

stage_release() {
    local checksum
    case "$(uname -m)" in
        x86_64|amd64) BINARY_NAME=mmwx-linux-amd64 ;;
        aarch64|arm64) BINARY_NAME=mmwx-linux-arm64 ;;
        *) fail "仅支持 Linux amd64 和 arm64。" ;;
    esac
    STAGE=$(mktemp -d ./.mmwx-download.XXXXXXXX)
    trap 'rm -rf -- "$STAGE"' EXIT
    echo "正在下载妙妙屋 X ${VERSION}（${BINARY_NAME}）"
    download "$RELEASE_URL/checksums.txt" "$STAGE/checksums.txt"
    checksum=$(awk -v name="$BINARY_NAME" '$2 == name {print $1}' "$STAGE/checksums.txt")
    [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || fail "发布清单中没有唯一的 $BINARY_NAME 校验值。"
    download "$RELEASE_URL/$BINARY_NAME" "$STAGE/mmwx"
    [ -s "$STAGE/mmwx" ] || fail "程序下载不完整。"
    printf '%s  %s\n' "$checksum" "$STAGE/mmwx" | sha256sum -c - >/dev/null || fail "程序校验失败，已保留现有安装。"
    chmod 755 "$STAGE/mmwx"
}

# ask_port 问端口。优先走 /dev/tty,这样 `curl … | bash` 也能问 —— 那种写法下 stdin 是
# 管道、[ -t 0 ] 为假,但键盘其实还接着,以前一律闷头用默认值,用户没有机会改端口。
#
# 问不到就用默认值继续,绝不中断。收不到输入只有两种情况:
#   1) 真的没有终端(CI / 纯管道):/dev/tty 打不开;
#   2) `curl … | sudo bash`:sudo 自 1.9.14 起默认 use_pty(Debian 13、Ubuntu 24.04
#      都开着),脚本被关进它自建的 pty,/dev/tty 可读、提示也打得出来,但 sudo 自己的
#      stdin 已被管道占住,不会去读键盘,按键永远进不来。判据是「stdin 是管道」+
#      「在 sudo 下」,实测四种调用方式只有这一种组合收不到按键。
#
# 与 install.sh 的 read_choice 不同,这里问不到不 exit:那边要选本机/Docker、
# SQLite/PostgreSQL,选错后果完全不同,问不到就该停;这里只是个有合理默认的端口,
# 为它中断一次安装不值得,保持原来「用默认值继续」的行为。
# outer_tty 在「管道 + sudo」下找出真正连着键盘的那个终端,找不到回空串。
#
# sudo(use_pty)把脚本关进自建 pty,我们的 /dev/tty 指的就是它,里面永远不会有按键;
# 但 sudo 的输出照样转发到外层终端 —— 说明外层那个 tty 还在,只是脚本手上没有任何
# fd 指向它。沿进程链往上找第一个与自身不同的 tty 就是它:父进程那个 sudo 已经在
# 内层 pty 上了,再上一层才是外层终端。打开它直接读,按键就拿得到。
#
# 用 /proc 而不是 ps:ps 来自 procps,极简发行版未必装,而这段要在
# install_dependencies 之前就能用。只有 Linux 有 /proc,而原生安装本来就只支持
# Linux(见 check_architecture)。
#
# 读别人的终端在这里是安全的:管道里的 sudo 与外层 shell 同属一个前台进程组,
# 读它不会触发 SIGTTIN;外层 shell 此刻正等着这条管道结束,也不会来抢输入。
outer_tty() {
    local self up ppid dev
    self="$(readlink /proc/$$/fd/2 2>/dev/null)"   # fd2 在内层 pty 上,代表"自身这个终端"
    up="$PPID"
    for _ in 1 2 3 4 5 6 7 8; do
        [ -n "$up" ] && [ -d "/proc/$up" ] || return 0
        dev="$(readlink "/proc/$up/fd/0" 2>/dev/null)"
        case "$dev" in
            /dev/pts/*|/dev/tty[0-9]*|/dev/ttyS*)
                if [ "$dev" != "$self" ] && [ -c "$dev" ] && [ -r "$dev" ]; then
                    printf '%s' "$dev"
                    return 0
                fi
                ;;
        esac
        ppid="$(awk '/^PPid:/{print $2}' "/proc/$up/status" 2>/dev/null)"
        [ "$ppid" = "$up" ] && return 0
        up="$ppid"
    done
    return 0
}

PORT_RESULT=""
ask_port() {
    local default="$1" value=""
    PORT_RESULT="$default"
    { : < /dev/tty; } 2>/dev/null || { echo "使用端口: $PORT_RESULT"; return 0; }
    local source_tty="/dev/tty"
    # curl … | sudo bash:/dev/tty 是 sudo 造的内层 pty,键盘在外层终端上,
    # 换成外层终端就能照常发问;真找不到就用默认值继续,不中断安装。
    if [ ! -t 0 ] && [ -n "${SUDO_USER:-}" ]; then
        source_tty="$(outer_tty)"
        if [ -z "$source_tty" ]; then
            echo "收不到键盘输入(sudo 的 use_pty),使用端口: $PORT_RESULT"
            echo "想自己指定端口:curl -fsSL $SCRIPT_URL | sudo env PORT=8080 bash"
            return 0
        fi
    fi
    # -t 是兜底:万一判据漏了某种环境,也不会像原来的 read 那样无限等下去。
    read -r -t 60 -p "请输入端口号(默认 $default,直接回车使用默认值): " value <"$source_tty" || {
        echo
        echo "未读到输入,使用端口: $PORT_RESULT"
        return 0
    }
    PORT_RESULT="${value:-$default}"
}

# 只操作本实例记录的 PID。目录和启动时间都匹配才发送信号，
# 不能按进程名匹配 mmw、mmwx 或同机其他目录的实例。
process_start() {
    local stat
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    # 去掉 pid 和带括号的 comm，后面第 20 项是 starttime。
    awk '{print $20}' <<< "${stat##*) }"
}

stop_instance() {
    local pid started i
    [ -f "$PID_FILE" ] || fail "缺少进程记录，请先确认此目录的实例已停止。"
    read -r pid started < "$PID_FILE" || fail "进程记录无效。"
    [[ "$pid" =~ ^[1-9][0-9]*$ && "$started" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || fail "进程记录无效。"
    [ -d "/proc/$pid" ] || return 0
    [ "$(process_start "$pid")" = "$started" ] && [ "/proc/$pid/cwd" -ef . ] ||
        fail "进程记录与当前目录不符，未停止任何服务。"
    kill -TERM "$pid"
    for ((i=0; i<150; i++)); do
        [ -e "/proc/$pid/exe" ] && [ "$(process_start "$pid")" = "$started" ] || return 0
        sleep 0.1
    done
    fail "妙妙屋 X 尚未停止，未替换程序。"
}

start_instance() {
    local pid started
    PORT="$1" MMWX_DATA_DIR="$PWD/data" nohup ./mmwx </dev/null >>mmwx.log 2>&1 9<&- &
    pid=$!
    started=$(process_start "$pid") || return 1
    printf '%s %s\n' "$pid" "$started" > "$PID_FILE"
    sleep 2
    kill -0 "$pid" 2>/dev/null && [ "$(process_start "$pid")" = "$started" ]
}

install_or_update() {
    local action="$1" saved_port=8080 old_version=""
    if [ "$action" = update ]; then
        [ ! -f "$PORT_FILE" ] || saved_port=$(cat "$PORT_FILE")
        [ ! -f "$VERSION_FILE" ] || old_version=$(cat "$VERSION_FILE")
    fi
    ask_port "${PORT:-$saved_port}"
    [[ "$PORT_RESULT" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$PORT_RESULT" -le 65535 ] || fail "端口应为 1 到 65535。"
    stage_release
    if [ "$action" = update ]; then
        cp -p ./mmwx "$STAGE/previous"
        stop_instance
        mv -f "$STAGE/previous" mmwx.bak
    fi
    mkdir -p data
    printf '%s\n' "$GITHUB_REPO" > "$PRODUCT_FILE"
    mv -f "$STAGE/mmwx" mmwx
    if ! start_instance "$PORT_RESULT"; then
        if [ "$action" = update ]; then
            mv -f mmwx.bak mmwx
            printf '%s\n' "$old_version" > "$VERSION_FILE"
            start_instance "$saved_port" || fail "已恢复原程序，启动失败，请检查 mmwx.log。"
            fail "新版本启动失败，已恢复原程序。请检查 mmwx.log。"
        fi
        rm -f -- mmwx "$PID_FILE"
        fail "启动失败，请检查 mmwx.log 后重新安装。"
    fi
    printf '%s\n' "$VERSION" > "$VERSION_FILE"
    printf '%s\n' "$PORT_RESULT" > "$PORT_FILE"
    echo "妙妙屋 X $VERSION 已启动，访问 http://localhost:$PORT_RESULT"
    echo "更新请在此目录运行 curl -fsSL $SCRIPT_URL | bash -s -- update"
    echo "卸载请在此目录运行 curl -fsSL $SCRIPT_URL | bash -s -- uninstall"
}

uninstall() {
    local keep="${MMWX_KEEP_DATA:-${KEEP_DATA:-true}}" choice
    if [ -t 0 ]; then
        read -r -p "1 删除程序和数据，2 仅删除程序（默认 2） " choice
        keep=true
        if [ "$choice" = 1 ]; then keep=false; fi
    fi
    stop_instance
    rm -f -- mmwx mmwx.bak "$PID_FILE" "$VERSION_FILE" "$PORT_FILE" mmwx.log
    if [ "$keep" = false ]; then
        rm -rf -- data subscribes
        rm -f -- "$PRODUCT_FILE"
        echo "已删除此目录中的妙妙屋 X 和数据。"
    else
        echo "已卸载妙妙屋 X，保留 data、subscribes 和产品标记，便于重新安装。"
    fi
}

main() {
    local action="${1:-install}"
    case "$action" in
        install|update|uninstall) ;;
        *) fail "用法：bash quick-install.sh [install|update|uninstall]" ;;
    esac
    check_installation "$action"
    [ "$(uname -s)" = Linux ] && [ -r /proc/self/stat ] || fail "仅支持 Linux。"
    exec 9< .
    flock -n 9 || fail "无法锁定当前目录，请确认已安装 flock 且没有其他安装任务。"
    check_installation "$action"
    if [ "$action" = uninstall ]; then
        uninstall
    else
        install_or_update "$action"
    fi
}

main "$@"
