#!/bin/sh
# ============================================================================
# set-ssh-port.sh —— 把 SSH(sshd) 端口改成 522 并重启 SSH 服务
#
# 支持的系统 / 服务管理方式：
#   Linux : systemd（含 Ubuntu 22.10+ 的 ssh.socket 套接字激活）
#           SysV init（/etc/init.d/ssh*）
#           OpenRC（Alpine/Gentoo）
#           runit（Void 等）
#   BSD   : FreeBSD / OpenBSD / NetBSD / DragonFly（rc.d）
#
# 设计原则（防锁死）：
#   * 改之前先备份全部相关配置文件；
#   * 先把新端口在防火墙/SELinux 放行，再改配置；
#   * 改完用 `sshd -t` 校验，失败立刻还原；
#   * 服务重启失败也自动还原；
#   * 全程可用 -rollback 恢复到修改前（原始）状态。
#
# 用法（bash / sh 均可，单横线参数，大小写不敏感；需 root，没有 sudo 就直接用 root 跑）：
#   bash set-ssh-port.sh -port 522                      # root 直接运行，改成 522 并重启
#   sudo bash set-ssh-port.sh -port 522                 # 非 root 且装了 sudo
#   doas bash set-ssh-port.sh -port 522                 # OpenBSD 等只有 doas 的系统
#   su -c 'bash set-ssh-port.sh -port 522'              # 只有 su 的精简系统
#   bash set-ssh-port.sh -port 522 -keep-old            # 522 与 22 同时监听（验证后再关旧端口）
#   bash set-ssh-port.sh -port 522 -dry-run             # 只预演，不动系统（非 root 也能跑）
#   bash set-ssh-port.sh -status                        # 查看当前配置端口与实际监听（非 root 可跑）
#   bash set-ssh-port.sh -rollback                      # 恢复到最近一次修改前
#   bash set-ssh-port.sh -rollback-origin               # 恢复到最初（第一次运行前）的配置
#
# 也兼容双横线写法：--port 522 / --dry-run / --rollback ...
# ============================================================================
set -u

APP=ssh-port-522
PROG=${0##*/}
NEW_PORT=522
KEEP_OLD=0
CLOSE_OLD=0
DRY_RUN=0
ASSUME_YES=0
NO_RESTART=0
NO_FIREWALL=0
NO_SELINUX=0
ACTION=apply
CFG_OVERRIDE=
ROOT_PREFIX=${SSH_PORT_MANAGER_ROOT:-}
OS=
INIT=
SOCKET_MODE=0
SSHD_FOUND=0
SSHD_BIN=
CONFIG_FILE=
CONFIG_FILES=
OLD_PORTS=
BACKUP_DIR=
STATE_BASE=
ROLLBACK_ON_ABORT=0

MRK_BEGIN="# BEGIN ssh-port-522-managed (由 set-ssh-port.sh 生成，请勿手工编辑)"
MRK_END="# END ssh-port-522-managed"
# 识别用的短前缀：容忍行尾被编辑器改动过
MRK_BEGIN_MATCH="# BEGIN ssh-port-522-managed"
MRK_END_MATCH="# END ssh-port-522-managed"
TAG_COMMENT="#ssh-port-522# "

# ---------------------------------------------------------------- 输出 ---------
if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
    C_INFO=$(printf '\033[36m'); C_OK=$(printf '\033[32m')
    C_WARN=$(printf '\033[33m'); C_ERR=$(printf '\033[31m')
    C_DIM=$(printf '\033[2m');  C_END=$(printf '\033[0m')
else
    C_INFO=; C_OK=; C_WARN=; C_ERR=; C_DIM=; C_END=
fi

log()  { printf '%s[信息]%s %s\n' "$C_INFO" "$C_END" "$*"; }
ok()   { printf '%s[成功]%s %s\n' "$C_OK"   "$C_END" "$*"; }
warn() { printf '%s[警告]%s %s\n' "$C_WARN" "$C_END" "$*" >&2; }
err()  { printf '%s[错误]%s %s\n' "$C_ERR"  "$C_END" "$*" >&2; }
die()  { err "$*"; exit 1; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_END"; }

need_cmd() { command -v "$1" >/dev/null 2>&1; }

# 执行命令（argv 形式，避免拼接字符串导致含空格路径出错）
run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '  %s[dry-run]%s %s\n' "$C_DIM" "$C_END" "$*"
        return 0
    fi
    printf '  %s+%s %s\n' "$C_DIM" "$C_END" "$*"
    "$@"
}

usage() {
    cat <<EOF
用法: bash $PROG -port 522 [其他选项]

把 SSH 端口改为 522（默认）并重启 SSH 服务。改前备份、改后校验，失败自动回滚。
参数用单横线，大小写不敏感（-port / -Port 都行），也兼容双横线（--port）。

  -port N            指定端口（默认 522）
  -keep-old          保留原端口一起监听（过渡期用；验证成功后再执行一次不带此参数）
  -close-old         移除旧端口的防火墙放行（默认保留；会自动避开当前会话端口）
  -dry-run           只显示将要做的修改，不写文件、不改防火墙、不重启
  -yes, -y           跳过交互确认
  -no-restart        只改配置，不重启服务
  -no-firewall       不处理防火墙
  -no-selinux        不处理 SELinux 端口标签
  -rollback          恢复到「最近一次」修改前的配置并重启
  -rollback-origin   恢复到「第一次运行前」的原始配置并重启
  -status            显示当前配置端口、生效端口与监听状态
  -config PATH       手动指定 sshd_config
  -root DIR          测试用：所有路径前缀到 DIR，跳过防火墙/SELinux/服务操作
  -h, -help          显示本帮助

示例:
  bash $PROG -port 522                 # 已是 root 就这样跑
  sudo bash $PROG -port 522            # 非 root 且有 sudo
  doas bash $PROG -port 522            # 只有 doas
  su -c 'bash $PROG -port 522'         # 只有 su
  bash $PROG -port 522 -keep-old       # 过渡期双端口
  bash $PROG -dry-run                  # 预演（非 root 可跑）
  bash $PROG -rollback                 # 回滚

需要 root 才能改 sshd 配置；没有 sudo 的机器请用 root 直接运行或 su -c。

退出码: 0 成功 / 1 失败（配置已自动回滚）
EOF
}

# ---------------------------------------------------------------- 参数 ---------
# 单横线（-port 522）是主推写法；双横线（--port 522）作为兼容别名；参数名大小写不敏感
parse_args() {
    while [ $# -gt 0 ]; do
        _arg=$1
        _opt=$(printf '%s' "$_arg" | tr 'A-Z' 'a-z')
        case "$_opt" in
            -p|--p|-port|--port)
                [ $# -ge 2 ] || die "$_arg 缺少参数"
                NEW_PORT=$2; shift 2 ;;
            -p=*|--p=*|-port=*|--port=*)  NEW_PORT=${_arg#*=}; shift ;;
            -keep-old|--keep-old)         KEEP_OLD=1; shift ;;
            -close-old|--close-old)       CLOSE_OLD=1; shift ;;
            -dry-run|--dry-run|-check|--check) DRY_RUN=1; shift ;;
            -y|--y|-yes|--yes)            ASSUME_YES=1; shift ;;
            -no-restart|--no-restart)     NO_RESTART=1; shift ;;
            -no-firewall|--no-firewall)   NO_FIREWALL=1; shift ;;
            -no-selinux|--no-selinux)     NO_SELINUX=1; shift ;;
            -rollback|--rollback)         ACTION=rollback; shift ;;
            -rollback-origin|--rollback-origin) ACTION=rollback-origin; shift ;;
            -status|--status)             ACTION=status; shift ;;
            -config|--config)
                [ $# -ge 2 ] || die "$_arg 缺少参数"
                CFG_OVERRIDE=$2; shift 2 ;;
            -config=*|--config=*)         CFG_OVERRIDE=${_arg#*=}; shift ;;
            -root|--root)
                [ $# -ge 2 ] || die "$_arg 缺少参数"
                ROOT_PREFIX=$2; shift 2 ;;
            -root=*|--root=*)             ROOT_PREFIX=${_arg#*=}; shift ;;
            -h|-help|--h|--help)          usage; exit 0 ;;
            *)  err "未知参数: $_arg"; usage; exit 1 ;;
        esac
    done

    case "$NEW_PORT" in
        ''|*[!0-9]*) die "端口必须是数字: $NEW_PORT" ;;
    esac
    # 去掉前导 0（避免 Port 0522 这类写法）
    NEW_PORT=$(printf '%s' "$NEW_PORT" | sed 's/^0*//')
    [ -n "$NEW_PORT" ] || die "端口不合法: 0"
    [ "$NEW_PORT" -ge 1 ] 2>/dev/null && [ "$NEW_PORT" -le 65535 ] || die "端口超出范围(1-65535)"

    if [ -n "$ROOT_PREFIX" ]; then
        NO_FIREWALL=1
        NO_SELINUX=1
        NO_RESTART=1
        warn "测试模式(-root)：只操作 $ROOT_PREFIX 下的文件，跳过防火墙/SELinux/服务重启。"
    fi
}

# ---------------------------------------------------------------- 环境 ---------
detect_os() {
    _raw=${SSH_PORT_MANAGER_OS:-$(uname -s 2>/dev/null || echo unknown)}
    OS=$(printf '%s' "$_raw" | tr 'A-Z' 'a-z')
    case "$OS" in
        linux)                            OS=linux ;;
        freebsd|openbsd|netbsd|dragonfly) OS=bsd ;;
        *) die "不支持的系统: $_raw（本脚本只支持 Linux 与 BSD）" ;;
    esac
}

need_root() {
    [ "$DRY_RUN" -eq 1 ] && return 0
    [ -n "$ROOT_PREFIX" ] && return 0
    [ "$(id -u 2>/dev/null || echo 1)" -eq 0 ] && return 0

    err "需要 root 权限（当前 uid=$(id -u 2>/dev/null || echo '?')），修改 sshd 配置必须提权。"
    if need_cmd sudo; then
        err "请用: sudo bash $0 -port $NEW_PORT ..."
    elif need_cmd doas; then
        err "请用: doas bash $0 -port $NEW_PORT ..."
    else
        err "本机没有 sudo / doas：请直接用 root 登录后运行，或"
        err "  su -c 'bash $0 -port $NEW_PORT'"
        err "容器内可用: docker exec -u 0 <容器名> sh -c 'bash /tmp/set-ssh-port.sh -port $NEW_PORT'"
    fi
    err "只想看效果可以不加提权：$PROG -status 查看现状，-dry-run 需要能读配置即可。"
    exit 1
}

detect_init() {
    if [ -n "${SSH_PORT_MANAGER_INIT:-}" ]; then
        INIT=$SSH_PORT_MANAGER_INIT
        return 0
    fi
    if [ "$OS" = bsd ]; then
        INIT=bsd
    elif [ -d /run/systemd/system ] && need_cmd systemctl; then
        INIT=systemd
    elif need_cmd rc-service && { [ -d /etc/init.d ] || [ -d /etc/runlevels ]; }; then
        INIT=openrc
    elif need_cmd sv && { [ -d /run/runit/service ] || [ -d /etc/service ] || \
                          [ -d /var/service ] || [ -d /run/service ]; }; then
        INIT=runit
    elif [ -d /etc/init.d ]; then
        INIT=sysv
    else
        INIT=unknown
    fi
}

find_sshd_bin() {
    if [ -n "${SSH_PORT_MANAGER_SSHD:-}" ]; then
        SSHD_BIN=$SSH_PORT_MANAGER_SSHD
        SSHD_FOUND=1
        return 0
    fi
    if SSHD_BIN=$(command -v sshd 2>/dev/null) && [ -n "$SSHD_BIN" ]; then
        SSHD_FOUND=1
        return 0
    fi
    [ -n "$ROOT_PREFIX" ] && { SSHD_FOUND=0; return 1; }
    for p in /usr/sbin/sshd /sbin/sshd /usr/local/sbin/sshd \
             /usr/lib/openssh/sshd /usr/libexec/sshd /opt/local/sbin/sshd; do
        if [ -x "$p" ]; then SSHD_BIN=$p; SSHD_FOUND=1; return 0; fi
    done
    SSHD_FOUND=0
    return 1
}

# 从正在运行的进程里抓 -f 指定的配置（最可靠）
config_from_proc() {
    [ -n "$ROOT_PREFIX" ] && return 1
    need_cmd ps || return 1
    ps -A -o args= 2>/dev/null | awk '
        /[\/]sshd/ || /^sshd/ {
            for (i = 1; i < NF; i++) if ($i == "-f") { print $(i + 1); exit }
        }'
}

detect_config() {
    if [ -n "$CFG_OVERRIDE" ]; then
        CONFIG_FILE=$CFG_OVERRIDE
        [ -f "$CONFIG_FILE" ] || die "指定的配置文件不存在: $CONFIG_FILE"
        return 0
    fi
    _cand=$(config_from_proc || true)
    for p in "$_cand" /etc/ssh/sshd_config /usr/local/etc/ssh/sshd_config \
             /opt/local/etc/ssh/sshd_config /usr/pkg/etc/ssh/sshd_config \
             /etc/openssh/sshd_config; do
        [ -n "$p" ] || continue
        if [ -f "$ROOT_PREFIX$p" ]; then
            CONFIG_FILE=$ROOT_PREFIX$p
            return 0
        fi
    done
    die "找不到 sshd_config，请用 -config 指定路径。"
}

detect_state_dir() {
    case "$OS" in
        linux)   STATE_BASE=/var/lib/$APP ;;
        bsd)     STATE_BASE=/var/db/$APP ;;
        *)       STATE_BASE=/var/lib/$APP ;;
    esac
    STATE_BASE=$ROOT_PREFIX$STATE_BASE
}

# 临时文件统一放 TMPDIR，避免在 /etc/ssh 里留残file
tmp_path() {
    _d=${TMPDIR:-/tmp}
    [ -d "$_d" ] || _d=/tmp
    printf '%s/ssh-port-522.%s.%s' "$_d" "$$" "${1:-tmp}"
}

cleanup_tmp() {
    rm -f "${TMPDIR:-/tmp}/ssh-port-522.$$."* 2>/dev/null
}

# ---------------------------------------------------------------- 配置收集 ----
# 递归扫描，输出文件路径；递归调用放在 $(...) 子 shell 中，避免变量互相覆盖
scan_config() {
    _sc_file=${1:-}
    _sc_depth=${2:-0}
    [ -f "$_sc_file" ] || return 0
    printf '%s\n' "$_sc_file"
    [ "$_sc_depth" -ge 5 ] && return 0

    _sc_dir=$(dirname "$_sc_file")
    _sc_pats=$(awk '
        { line = $0; sub(/^[ \t]+/, "", line) }
        line == "" || substr(line, 1, 1) == "#" { next }
        tolower(substr(line, 1, 7)) == "include" {
            rest = substr(line, 8)
            if (rest == "" || rest ~ /^[ \t]/) print rest
        }' "$_sc_file")

    _sc_old_ifs=$IFS
    IFS='
'
    for _sc_pat in $_sc_pats; do
        IFS=$_sc_old_ifs
        for _sc_word in $_sc_pat; do
            # 去掉 Include 里可能带的引号
            _sc_word=$(printf '%s' "$_sc_word" | tr -d '"')
            [ -n "$_sc_word" ] || continue
            case "$_sc_word" in
                /*)
                    # sshd 对绝对路径按原样读取（测试模式下补前缀）
                    for _sc_g in $ROOT_PREFIX$_sc_word; do
                        [ -f "$_sc_g" ] || continue
                        _sc_sub=$(scan_config "$_sc_g" $((_sc_depth + 1)))
                        [ -n "$_sc_sub" ] && printf '%s\n' "$_sc_sub"
                    done ;;
                *)
                    # sshd 对相对路径按 /etc/ssh 解析，其次才是配置文件自身目录
                    for _sc_g in $ROOT_PREFIX/etc/ssh/$_sc_word "$_sc_dir/$_sc_word"; do
                        [ -f "$_sc_g" ] || continue
                        _sc_sub=$(scan_config "$_sc_g" $((_sc_depth + 1)))
                        [ -n "$_sc_sub" ] && printf '%s\n' "$_sc_sub"
                    done ;;
            esac
        done
    done
    IFS=$_sc_old_ifs

    # 惯例目录 sshd_config.d（多数发行版会 Include 它）
    for _sc_d in "$_sc_dir/sshd_config.d" "$ROOT_PREFIX/etc/ssh/sshd_config.d"; do
        [ -d "$_sc_d" ] || continue
        for _sc_g in "$_sc_d"/*.conf; do
            [ -f "$_sc_g" ] || continue
            _sc_sub=$(scan_config "$_sc_g" $((_sc_depth + 1)))
            [ -n "$_sc_sub" ] && printf '%s\n' "$_sc_sub"
        done
    done
}

collect_config_files() {
    CONFIG_FILES=$(scan_config "$CONFIG_FILE" 0 | awk 'NF && !seen[$0]++')
    [ -n "$CONFIG_FILES" ] || die "没能解析到任何配置文件。"
}

# 收集当前生效端口：优先用 sshd -T（能反映默认 22、Include、ListenAddress）
collect_old_ports() {
    OLD_PORTS=
    if [ "$SSHD_FOUND" -eq 1 ]; then
        _vals=$("$SSHD_BIN" -T -f "$CONFIG_FILE" 2>/dev/null | awk 'tolower($1) == "port" {print $2}')
        for _v in $_vals; do
            case "$_v" in ''|*[!0-9]*) continue ;; esac
            case " $OLD_PORTS " in *" $_v "*) ;; *) OLD_PORTS="$OLD_PORTS $_v" ;; esac
        done
    fi
    if [ -z "$OLD_PORTS" ]; then
        # 退化方案：解析配置文件里的 Port 与 ListenAddress host:port
        for _f in $(printf '%s\n' "$CONFIG_FILES"); do
            [ -n "$_f" ] || continue
            _vals=$(awk -v tag="$TAG_COMMENT" '
                { line = $0; sub(/^[ \t]+/, "", line) }
                line == "" { next }
                substr(line, 1, length(tag)) == tag {
                    line = substr(line, length(tag) + 1); sub(/^[ \t]+/, "", line)
                }
                line == "" || substr(line, 1, 1) == "#" { next }
                tolower(substr(line, 1, 4)) == "port" {
                    rest = substr(line, 5)
                    if (rest == "" || rest ~ /^[ \t]/) {
                        sub(/^[ \t]+/, "", rest); split(rest, a, /[ \t]+/); print a[1]
                    }
                    next
                }
                tolower(substr(line, 1, 13)) == "listenaddress" {
                    rest = substr(line, 14)
                    if (rest ~ /:[0-9]+[ \t]*$/) { sub(/^.*:/, "", rest); print rest }
                }' "$_f")
            for _v in $_vals; do
                case "$_v" in ''|*[!0-9]*) continue ;; esac
                case " $OLD_PORTS " in *" $_v "*) ;; *) OLD_PORTS="$OLD_PORTS $_v" ;; esac
            done
        done
    fi
    OLD_PORTS=$(printf '%s' "$OLD_PORTS")
    # 一个 Port/ListenAddress 都没有时，sshd 默认监听 22
    [ -z "$OLD_PORTS" ] && OLD_PORTS=22
}

kept_ports() {
    [ "$KEEP_OLD" -eq 1 ] || return 0
    for _p in $OLD_PORTS; do
        [ "$_p" = "$NEW_PORT" ] && continue
        printf '%s\n' "$_p"
    done
}

# ---------------------------------------------------------------- 备份 ---------
backup_all() {
    [ "$DRY_RUN" -eq 1 ] && return 0
    mkdir -p "$STATE_BASE" || die "无法创建状态目录: $STATE_BASE"
    chmod 700 "$STATE_BASE" 2>/dev/null || true
    _stamp=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo backup)
    BACKUP_DIR="$STATE_BASE/backup-$_stamp"
    _n=1
    while [ -d "$BACKUP_DIR" ]; do
        BACKUP_DIR="$STATE_BASE/backup-$_stamp-$_n"; _n=$((_n + 1))
    done
    mkdir -p "$BACKUP_DIR" || die "无法创建备份目录: $BACKUP_DIR"
    chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    : > "$BACKUP_DIR/manifest.tsv"
    : > "$BACKUP_DIR/created.tsv"

    _ok=1
    printf '%s\n' "$CONFIG_FILES" | while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        _saved="$BACKUP_DIR/$(printf '%03d' "$_n")-$(basename "$_f")"
        cp -p "$_f" "$_saved" || exit 1
        chmod 600 "$_saved" 2>/dev/null || true
        printf '%s\t%s\n' "$_saved" "$_f" >> "$BACKUP_DIR/manifest.tsv"
        _n=$((_n + 1))
    done || _ok=0
    [ "$_ok" -eq 1 ] || die "备份配置文件失败，未做任何修改。"

    printf '%s' "$OLD_PORTS" > "$BACKUP_DIR/old-ports.txt"
    printf '%s\n' "$BACKUP_DIR" > "$STATE_BASE/last-backup"
    [ -f "$STATE_BASE/origin-backup" ] || printf '%s\n' "$BACKUP_DIR" > "$STATE_BASE/origin-backup"
    ok "已备份 $(printf '%s\n' "$CONFIG_FILES" | grep -c .) 个配置文件 → $BACKUP_DIR"
}

# 本次运行额外改动的文件（例如 ssh.socket drop-in）加入同一份备份
backup_extra_file() {
    [ "$DRY_RUN" -eq 1 ] && return 0
    _f=$1
    [ -f "$_f" ] || return 0
    [ -n "$BACKUP_DIR" ] || return 0
    _saved="$BACKUP_DIR/$(printf '%03d' 99)-$(basename "$_f")"
    cp -p "$_f" "$_saved" || return 1
    chmod 600 "$_saved" 2>/dev/null || true
    printf '%s\t%s\n' "$_saved" "$_f" >> "$BACKUP_DIR/manifest.tsv"
    return 0
}

# 记录本次新建的文件，回滚时删除
record_created_file() {
    [ "$DRY_RUN" -eq 1 ] && return 0
    [ -n "$BACKUP_DIR" ] || return 0
    printf '%s\n' "$1" >> "$BACKUP_DIR/created.tsv"
}

# ---------------------------------------------------------------- 改写 ---------
commit_tmp() { # $1=目标文件 $2=临时文件
    if [ "$DRY_RUN" -eq 1 ]; then
        diff -u "$1" "$2" 2>/dev/null
        rm -f "$2"
        return 0
    fi
    cat "$2" > "$1" || { rm -f "$2"; return 1; }
    rm -f "$2"
}

# 校验现有托管块是否完整；损坏则拒绝继续，避免误删配置
check_managed_block() {
    awk -v b="$MRK_BEGIN_MATCH" -v e="$MRK_END_MATCH" '
        index($0, b) == 1 { if (inblk) bad = 1; inblk = 1; nb++ }
        index($0, e) == 1 { if (!inblk) bad = 1; inblk = 0; ne++ }
        END { if (bad || nb != ne) exit 1 }' "$1"
}

# 1) 删除旧托管块；2) 注释 Port / 带端口的 ListenAddress
rewrite_file() {
    _file=$1
    check_managed_block "$_file" || {
        err "配置里存在不完整的托管块标记（$MRK_BEGIN），请手工修复后重试。"
        return 1
    }
    _tmp=$(tmp_path "$(basename "$_file")")

    awk -v begin="$MRK_BEGIN_MATCH" -v end="$MRK_END_MATCH" -v tag="$TAG_COMMENT" '
        function kw(line, name,   t, rest) {
            t = line; sub(/^[ \t]+/, "", t)
            if (tolower(substr(t, 1, length(name))) != name) return 0
            rest = substr(t, length(name) + 1)
            return (rest == "" || rest ~ /^[ \t]/)
        }
        index($0, begin) == 1 { inblk = 1; next }
        index($0, end) == 1   { inblk = 0; next }
        inblk       { next }
        kw($0, "port") { print tag $0; next }
        kw($0, "listenaddress") {
            t = $0; sub(/^[ \t]+/, "", t)
            rest = substr(t, 14); sub(/^[ \t]+/, "", rest); sub(/[ \t]+$/, "", rest)
            if (match(rest, /:[0-9]+$/)) {
                addr = substr(rest, 1, RSTART - 1)
                print tag $0
                if (!(addr in seen_addr)) { seen_addr[addr] = 1; print "ListenAddress " addr }
                next
            }
            print; next
        }
        { print }' "$_file" > "$_tmp" || { rm -f "$_tmp"; return 1; }

    commit_tmp "$_file" "$_tmp"
}

# 把托管块插到第一个 Match 之前（Port 不允许出现在 Match 块内）
insert_block() {
    _file=$1
    _blk=$(tmp_path block)
    _tmp=$(tmp_path "$(basename "$_file")")

    {
        printf '%s\n' "$MRK_BEGIN"
        printf 'Port %s\n' "$NEW_PORT"
        _kept=$(kept_ports)
        if [ -n "$_kept" ]; then
            printf '# 过渡期保留的原端口（去掉 -keep-old 重跑即可删除）\n'
            for _p in $_kept; do printf 'Port %s\n' "$_p"; done
        fi
        printf '%s\n' "$MRK_END"
    } > "$_blk" || { rm -f "$_blk"; return 1; }

    awk -v blockfile="$_blk" '
        function emit(  l) { while ((getline l < blockfile) > 0) print l; close(blockfile) }
        function is_match(line,   t, rest) {
            t = line; sub(/^[ \t]+/, "", t)
            if (tolower(substr(t, 1, 5)) != "match") return 0
            rest = substr(t, 6)
            return (rest == "" || rest ~ /^[ \t]/)
        }
        !inserted && is_match($0) { emit(); inserted = 1 }
        { print }
        END { if (!inserted) emit() }' "$_file" > "$_tmp" || {
            rm -f "$_blk" "$_tmp"; return 1; }
    rm -f "$_blk"
    commit_tmp "$_file" "$_tmp"
}

apply_configs() {
    printf '%s\n' "$CONFIG_FILES" | while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        rewrite_file "$_f" || exit 1
    done || return 1
    insert_block "$CONFIG_FILE" || return 1

    # 结果自检：Port 522 必须恰好一行
    if [ "$DRY_RUN" -eq 0 ]; then
        _cnt=$(awk -v p="Port $NEW_PORT" 'tolower($0) == tolower(p)' "$CONFIG_FILE" | wc -l | tr -d ' ')
        [ "$_cnt" -ge 1 ] || { err "写入后未找到 Port $NEW_PORT，已中止。"; return 1; }
    fi
    return 0
}

# ---------------------------------------------------------------- 校验 ---------
validate_config() {
    [ "$DRY_RUN" -eq 1 ] && { log "[dry-run] 跳过 sshd -t 校验"; return 0; }
    if [ "$SSHD_FOUND" -ne 1 ]; then
        warn "未找到 sshd 可执行文件，跳过配置校验（请自行确认配置正确）。"
        return 0
    fi
    _out=$("$SSHD_BIN" -t -f "$CONFIG_FILE" 2>&1)
    _rc=$?
    if [ -n "$_out" ]; then printf '%s\n' "$_out" | sed 's/^/    /'; fi
    if [ "$_rc" -eq 0 ]; then
        ok "配置校验通过（sshd -t）"
        return 0
    fi
    err "配置校验失败（sshd -t）。"
    return 1
}

# 端口是否已被别的进程占用（避免 sshd 启动时 bind 失败）
check_port_available() {
    [ -n "$ROOT_PREFIX" ] && return 0
    case " $OLD_PORTS " in
        *" $NEW_PORT "*) return 0 ;;
    esac
    if port_listening "$NEW_PORT"; then
        err "端口 $NEW_PORT 已被其它进程占用，未做任何修改。"
        err "请先执行: ss -ltnp | grep ':$NEW_PORT'，换端口或释放后重试。"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- SELinux -----
handle_selinux() {
    [ "$OS" = linux ] || return 0
    [ "$NO_SELINUX" -eq 1 ] && { log "已跳过 SELinux 处理（-no-selinux）"; return 0; }
    [ -n "$ROOT_PREFIX" ] && return 0
    need_cmd getenforce || return 0
    [ "$(getenforce 2>/dev/null)" = "Disabled" ] && return 0

    if ! need_cmd semanage; then
        warn "SELinux 处于 $(getenforce) 状态，但缺少 semanage。"
        warn "重启后若 $NEW_PORT 不通，请安装 policycoreutils-python-utils 后执行："
        warn "  semanage port -a -t ssh_port_t -p tcp $NEW_PORT"
        return 0
    fi

    if semanage port -l 2>/dev/null | awk '$1 == "ssh_port_t" && $2 == "tcp" {for (i = 3; i <= NF; i++) print $i}' | tr -d ',' | grep -qx "$NEW_PORT"; then
        ok "SELinux 已允许 ssh_port_t tcp/$NEW_PORT"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] 将执行 semanage port -a -t ssh_port_t -p tcp $NEW_PORT"
        return 0
    fi
    if run semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null; then
        ok "SELinux 已添加 ssh_port_t tcp/$NEW_PORT"
    elif run semanage port -m -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null; then
        ok "SELinux 已修改 ssh_port_t tcp/$NEW_PORT"
    else
        warn "SELinux 端口标签处理失败，重启后可能无法监听 $NEW_PORT。"
        warn "请手动执行: semanage port -a -t ssh_port_t -p tcp $NEW_PORT"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- 防火墙 -------
# 只做“加放行”，默认不动旧端口；检测到启用中的防火墙但放行失败时中止整个流程
handle_firewall() {
    [ "$NO_FIREWALL" -eq 1 ] && { log "已跳过防火墙处理（-no-firewall）"; return 0; }
    [ "$OS" = linux ] || { log "非 Linux，跳过防火墙处理"; return 0; }
    [ -n "$ROOT_PREFIX" ] && return 0

    _active=0
    _failed=0

    if need_cmd firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
        _active=1
        if [ "$DRY_RUN" -eq 1 ]; then
            log "[dry-run] 将执行 firewall-cmd --permanent --add-port=$NEW_PORT/tcp && --reload"
        elif firewall-cmd --permanent --add-port="$NEW_PORT/tcp" >/dev/null 2>&1 &&
             firewall-cmd --reload >/dev/null 2>&1; then
            ok "firewalld 已放行 tcp/$NEW_PORT"
        else
            err "firewalld 放行 tcp/$NEW_PORT 失败。"
            _failed=1
        fi
    fi

    if need_cmd ufw && LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; then
        _active=1
        if [ "$DRY_RUN" -eq 1 ]; then
            log "[dry-run] 将执行 ufw allow $NEW_PORT/tcp"
        elif ufw allow "$NEW_PORT/tcp" >/dev/null 2>&1; then
            ok "ufw 已放行 tcp/$NEW_PORT"
        else
            err "ufw 放行 tcp/$NEW_PORT 失败。"
            _failed=1
        fi
    fi

    if [ "$_active" -eq 0 ] && need_cmd nft && nft list ruleset 2>/dev/null | grep -q 'hook input'; then
        _active=1
        _chain=$(nft -a list ruleset 2>/dev/null | awk '
            /^[ \t]*table / { tbl = $2 " " $3 }
            /^[ \t]*chain / { ch = $2 }
            /hook input/   { if (ch != "") { print tbl " " ch; exit } }')
        if [ -z "$_chain" ]; then
            warn "检测到 nftables input 链但无法解析表/链名，请手动放行 tcp/$NEW_PORT。"
            _failed=1
        elif nft list chain $_chain 2>/dev/null | grep -qE "dport $NEW_PORT .*accept"; then
            ok "nftables 已放行 tcp/$NEW_PORT"
        elif [ "$DRY_RUN" -eq 1 ]; then
            log "[dry-run] 将执行 nft insert rule $_chain tcp dport $NEW_PORT accept"
        elif run nft insert rule $_chain tcp dport "$NEW_PORT" accept >/dev/null 2>&1; then
            ok "nftables 已插入放行规则（多数发行版不会自动持久化，请确认 nftables.service 保存机制）"
        else
            err "nftables 放行 tcp/$NEW_PORT 失败。"
            _failed=1
        fi
    fi

    if [ "$_active" -eq 0 ] && need_cmd iptables && iptables -S INPUT >/dev/null 2>&1; then
        _active=1
        if iptables -C INPUT -p tcp --dport "$NEW_PORT" -j ACCEPT 2>/dev/null; then
            ok "iptables 已有 tcp/$NEW_PORT 放行规则"
        elif [ "$DRY_RUN" -eq 1 ]; then
            log "[dry-run] 将执行 iptables -I INPUT -p tcp --dport $NEW_PORT -j ACCEPT"
        elif run iptables -I INPUT -p tcp --dport "$NEW_PORT" -j ACCEPT >/dev/null 2>&1; then
            ok "iptables 已放行 tcp/$NEW_PORT"
            if need_cmd netfilter-persistent; then
                run netfilter-persistent save >/dev/null 2>&1 && ok "iptables 规则已持久化"
            else
                warn "iptables 规则未持久化，重启后失效（建议用 firewalld/ufw 或安装 iptables-persistent）"
            fi
        else
            err "iptables 放行 tcp/$NEW_PORT 失败。"
            _failed=1
        fi
    fi

    [ "$_active" -eq 0 ] && dim "  未检测到启用中的本机防火墙；云厂商安全组请自行放行 $NEW_PORT" \
        && return 0

    if [ "$_failed" -eq 1 ]; then
        err "防火墙放行失败，已中止（避免重启后连不上）。未修改 sshd 配置。"
        return 1
    fi

    if [ "$CLOSE_OLD" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        _cur_port=$(printf '%s' "${SSH_CONNECTION:-}" | awk '{print $4}')
        for _p in $OLD_PORTS; do
            [ "$_p" = "$NEW_PORT" ] && continue
            [ "$_p" = 22 ] && continue
            [ -n "$_cur_port" ] && [ "$_p" = "$_cur_port" ] && {
                warn "跳过关闭 tcp/$_p：这是当前 SSH 会话使用的端口"; continue; }
            if need_cmd firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
                run firewall-cmd --permanent --remove-port="$_p/tcp" >/dev/null 2>&1 && \
                    run firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld 已关闭 tcp/$_p"
            fi
            if need_cmd ufw && LC_ALL=C ufw status 2>/dev/null | grep -qi '^Status: active'; then
                run ufw delete allow "$_p/tcp" >/dev/null 2>&1 && ok "ufw 已关闭 tcp/$_p"
            fi
        done
    fi
    return 0
}

# ---------------------------------------------------------------- systemd ------
# Ubuntu 22.10+ / Debian 13：端口由 ssh.socket 决定，写 drop-in 才能生效
detect_socket_mode() {
    [ "$INIT" = systemd ] && [ "$OS" = linux ] || return 1
    [ -n "$ROOT_PREFIX" ] && return 1
    need_cmd systemctl || return 1
    systemctl cat ssh.socket >/dev/null 2>&1 || return 1
    if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
        SOCKET_MODE=1
        return 0
    fi
    return 1
}

write_socket_dropin() {
    [ "$SOCKET_MODE" -eq 1 ] || return 0
    _drop=/etc/systemd/system/ssh.socket.d/10-ssh-port.conf
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] 将写入 $_drop（ListenStream=$NEW_PORT）"
        return 0
    fi
    if ! mkdir -p /etc/systemd/system/ssh.socket.d; then
        err "无法创建 ssh.socket drop-in 目录"; return 1
    fi
    if [ -f "$_drop" ]; then
        backup_extra_file "$_drop" || { err "备份 $_drop 失败"; return 1; }
    else
        record_created_file "$_drop"
    fi
    {
        printf '# 由 set-ssh-port.sh 生成\n'
        printf '[Socket]\n'
        printf 'ListenStream=\n'
        printf 'ListenStream=%s\n' "$NEW_PORT"
        if [ "$KEEP_OLD" -eq 1 ]; then
            for _p in $OLD_PORTS; do
                [ "$_p" = "$NEW_PORT" ] && continue
                printf 'ListenStream=%s\n' "$_p"
            done
        fi
    } > "$_drop" || { err "写入 $_drop 失败"; return 1; }
    ok "已写入 ssh.socket drop-in: $_drop"
    return 0
}

# ---------------------------------------------------------------- 重启 ---------
restart_ssh() {
    if [ "$NO_RESTART" -eq 1 ]; then
        warn "已跳过重启（-no-restart），配置改动需手动生效。"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] 将重启 SSH 服务"
        return 0
    fi

    if [ "$OS" = bsd ]; then
        for _s in sshd ssh; do
            if [ -f "/etc/rc.d/$_s" ]; then
                run service "$_s" restart && ok "已重启 $_s (rc.d)" && return 0
            fi
        done
    fi

    if [ "$SOCKET_MODE" -eq 1 ]; then
        run systemctl daemon-reload || return 1
        if run systemctl restart ssh.socket; then
            ok "已重启 ssh.socket（新端口 $NEW_PORT 生效）"
            return 0
        fi
        err "ssh.socket 重启失败"
        return 1
    fi

    case "$INIT" in
        systemd)
            _unit=
            if systemctl cat ssh.service >/dev/null 2>&1; then
                _unit=ssh
            elif systemctl cat sshd.service >/dev/null 2>&1; then
                _unit=sshd
            else
                _unit=ssh
            fi
            run systemctl daemon-reload >/dev/null 2>&1
            if run systemctl restart "$_unit"; then
                ok "已重启 $_unit.service"
                return 0
            fi
            warn "systemctl restart $_unit 失败，尝试 SIGHUP 重载"
            if run systemctl kill -s HUP --kill-who=main "$_unit" >/dev/null 2>&1; then
                ok "已通过 systemctl kill -HUP 重载 $_unit"
                return 0
            fi ;;
        openrc)
            for _s in sshd ssh; do
                [ -x "/etc/init.d/$_s" ] || continue
                if run rc-service "$_s" restart; then
                    ok "已重启 $_s (OpenRC)"; return 0
                fi
                run rc-service "$_s" start >/dev/null 2>&1 && ok "已启动 $_s (OpenRC)" && return 0
            done ;;
        runit)
            for _s in sshd ssh; do
                if [ -d "/etc/sv/$_s" ] || [ -d "/etc/service/$_s" ] || \
                   [ -d "/var/service/$_s" ] || [ -d "/run/runit/service/$_s" ]; then
                    run sv restart "$_s" && ok "已重启 $_s (runit)" && return 0
                fi
            done ;;
        sysv)
            for _s in ssh sshd; do
                [ -x "/etc/init.d/$_s" ] || continue
                if run "/etc/init.d/$_s" restart; then
                    ok "已重启 $_s (SysV)"; return 0
                fi
                run "/etc/init.d/$_s" start >/dev/null 2>&1 && ok "已启动 $_s (SysV)" && return 0
            done ;;
    esac

    # 兜底：SIGHUP 只重读配置并重新 bind，不会断开已建立的连接
    for _pf in /run/sshd.pid /var/run/sshd.pid; do
        [ -f "$_pf" ] || continue
        _pid=$(cat "$_pf" 2>/dev/null || true)
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        _comm=$(ps -p "$_pid" -o comm= 2>/dev/null | tr -d ' ')
        case "$_comm" in
            *sshd*) run kill -HUP "$_pid" && ok "已发送 SIGHUP 重载 sshd (pid $_pid)" && return 0 ;;
            *)      warn "pid 文件 $_pf 已过期（pid $_pid 不是 sshd），跳过" ;;
        esac
    done

    err "未能重启 SSH 服务，请手动执行: systemctl restart ssh（或 service ssh restart）"
    return 1
}

# ---------------------------------------------------------------- 验证 ---------
listening_ports() {
    if need_cmd ss; then
        ss -ltn 2>/dev/null | awk 'NR > 1 {print $4}'
    elif need_cmd netstat; then
        netstat -an 2>/dev/null | awk '($1 ~ /tcp/) && ($NF ~ /LISTEN|LISTENING/) {print $4}'
    elif need_cmd lsof; then
        lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 {print $9}'
    fi
}

port_listening() {
    listening_ports | grep -qE "[:.]$1\$" 2>/dev/null
}

show_effective_ports() {
    if [ "$SSHD_FOUND" -eq 1 ] && [ -n "$CONFIG_FILE" ]; then
        _p=$("$SSHD_BIN" -T -f "$CONFIG_FILE" 2>/dev/null | awk 'tolower($1) == "port" {printf "%s ", $2}')
        [ -n "$_p" ] && dim "  sshd 生效端口: $_p"
    fi
    if [ "$SOCKET_MODE" -eq 1 ] && [ -z "$ROOT_PREFIX" ]; then
        _l=$(systemctl show ssh.socket -p Listen --value 2>/dev/null)
        [ -n "$_l" ] && dim "  ssh.socket 监听: $_l"
    fi
    _l=$(listening_ports | sort -u | tr '\n' ' ')
    [ -n "$_l" ] && dim "  本机监听: $(printf '%s' "$_l" | sed 's/[[:space:]]\+/ /g')"
}

verify() {
    [ "$NO_RESTART" -eq 1 ] && return 0
    [ "$DRY_RUN" -eq 1 ] && return 0

    if [ "$SOCKET_MODE" -eq 1 ]; then
        sleep 1
        if systemctl show ssh.socket -p Listen --value 2>/dev/null | grep -q ":$NEW_PORT"; then
            ok "验证成功：ssh.socket 已监听 $NEW_PORT"
            return 0
        fi
        warn "ssh.socket 未显示 $NEW_PORT，请检查 drop-in 是否生效。"
        return 1
    fi

    if ! need_cmd ss && ! need_cmd netstat && ! need_cmd lsof; then
        warn "系统缺少 ss/netstat/lsof，无法自动验证监听，请手动执行: ssh -p $NEW_PORT <user>@<host>"
        return 0
    fi

    _i=0
    while [ "$_i" -lt 5 ]; do
        if port_listening "$NEW_PORT"; then
            ok "验证成功：已在本机 $NEW_PORT 端口监听"
            return 0
        fi
        _i=$((_i + 1)); sleep 1
    done
    warn "5 秒内未在本机检测到 $NEW_PORT 监听。"
    warn "容器/云环境可能看不到，请立刻用新终端执行: ssh -p $NEW_PORT <user>@<host>"
    warn "若连不上，执行: bash $PROG -rollback（需 root）"
    return 1
}

# ---------------------------------------------------------------- 回滚 ---------
restore_backup() {
    _dir=$1
    [ -d "$_dir" ] || { err "备份目录不存在: $_dir"; return 1; }
    [ -f "$_dir/manifest.tsv" ] || { err "备份清单缺失: $_dir/manifest.tsv"; return 1; }

    _restored=0
    _failed=0
    _sep=$(printf '\t')
    while IFS=$_sep read -r _saved _target; do
        [ -n "$_saved" ] || continue
        if [ ! -f "$_saved" ]; then
            warn "备份文件缺失: $_saved"; _failed=$((_failed + 1)); continue
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '  [dry-run] 恢复 %s\n' "$_target"
            _restored=$((_restored + 1))
        elif cp -p "$_saved" "$_target"; then
            _restored=$((_restored + 1))
        else
            err "恢复失败: $_target"; _failed=$((_failed + 1))
        fi
    done < "$_dir/manifest.tsv"

    # 删除本次新建的文件（如 ssh.socket drop-in）
    if [ -f "$_dir/created.tsv" ] && [ "$DRY_RUN" -eq 0 ]; then
        while IFS= read -r _created; do
            [ -n "$_created" ] || continue
            [ -f "$_created" ] && rm -f "$_created" && ok "已删除本次新建的 $_created"
            _cdir=$(dirname "$_created")
            [ -d "$_cdir" ] && rmdir "$_cdir" 2>/dev/null || true
        done < "$_dir/created.tsv"
    fi

    [ "$DRY_RUN" -eq 1 ] && return 0
    if [ "$_failed" -gt 0 ]; then
        err "有 $_failed 个文件恢复失败，已跳过重启，请手工处理。"
        return 1
    fi
    ok "已恢复 $_restored 个配置文件"
    return 0
}

do_rollback() {
    _which=$1
    if [ "$_which" = origin ]; then
        _ptr="$STATE_BASE/origin-backup"
        _label="最初（第一次运行前）"
    else
        _ptr="$STATE_BASE/last-backup"
        _label="最近一次"
    fi
    [ -f "$_ptr" ] || die "没有找到备份记录: $_ptr（从未用本脚本修改过？）"
    _dir=$(cat "$_ptr")
    log "恢复$_label 备份: $_dir"
    restore_backup "$_dir" || return 1
    if [ "$DRY_RUN" -eq 1 ]; then return 0; fi
    if ! restart_ssh; then
        warn "配置已恢复，但 SSH 服务重启失败，请手动重启。"
        return 1
    fi
    verify
    show_effective_ports
    dim "回滚完成，可用 -status 复核。"
    return 0
}

# ---------------------------------------------------------------- status -------
do_status() {
    log "系统: $OS  初始化: $INIT  套接字激活: $([ "$SOCKET_MODE" -eq 1 ] && echo yes || echo no)"
    log "配置文件: $CONFIG_FILE"
    dim "  扫描到的配置文件:"
    printf '%s\n' "$CONFIG_FILES" | while IFS= read -r _f; do
        [ -n "$_f" ] && printf '    - %s\n' "$_f"
    done
    dim "  配置中的 Port 行:"
    printf '%s\n' "$CONFIG_FILES" | while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        awk -v f="$_f" '
            { raw = $0; line = $0; sub(/^[ \t]+/, "", line) }
            line == "" || substr(line, 1, 1) == "#" { next }
            tolower(substr(line, 1, 4)) == "port" { printf "    %s: %s\n", f, raw }
        ' "$_f"
    done
    if [ "$SSHD_FOUND" -eq 1 ]; then
        dim "  sshd -T 生效端口:"
        "$SSHD_BIN" -T -f "$CONFIG_FILE" 2>/dev/null | awk 'tolower($1) == "port" {printf "    Port %s\n", $2}'
    fi
    dim "  本机监听端口:"
    listening_ports | sort -u | sed 's/^/    /'
}

# ---------------------------------------------------------------- 主流程 -------
on_abort() {
    trap - INT TERM HUP
    cleanup_tmp
    if [ "$ROLLBACK_ON_ABORT" -eq 1 ] && [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
        ROLLBACK_ON_ABORT=0
        err "收到中断信号，正在回滚配置..."
        if restore_backup "$BACKUP_DIR"; then
            restart_ssh >/dev/null 2>&1 || warn "回滚后重启 SSH 失败，请手动重启。"
            err "已回滚到修改前的配置。"
        else
            err "回滚失败，请手工恢复: $BACKUP_DIR"
        fi
    fi
    exit 130
}

main() {
    parse_args "$@"
    detect_os
    [ "$NEW_PORT" -lt 1024 ] && warn "端口 $NEW_PORT < 1024 属于特权端口，需要 root 才能监听。"
    detect_init
    detect_state_dir
    find_sshd_bin || warn "系统里没有找到 sshd 二进制，将跳过配置校验。"

    if [ "$ACTION" = status ]; then
        detect_config
        collect_config_files
        detect_socket_mode >/dev/null 2>&1 || true
        do_status
        return 0
    fi

    # 回滚不依赖当前 sshd_config（配置可能已经被改坏）
    if [ "$ACTION" = rollback ] || [ "$ACTION" = rollback-origin ]; then
        need_root
        detect_socket_mode >/dev/null 2>&1 || true
        if [ "$ACTION" = rollback-origin ]; then
            do_rollback origin
        else
            do_rollback last
        fi
        return $?
    fi

    need_root
    detect_config
    collect_config_files
    collect_old_ports
    detect_socket_mode >/dev/null 2>&1 || true

    printf '\n'
    log "系统类型      : $OS ($INIT$([ "$SOCKET_MODE" -eq 1 ] && echo ', ssh.socket 套接字激活'))"
    log "配置文件      : $CONFIG_FILE"
    log "目标端口      : $NEW_PORT$([ "$KEEP_OLD" -eq 1 ] && echo "（同时保留: $(kept_ports | tr '\n' ' ')）")"
    log "当前生效端口  : $OLD_PORTS"
    log "扫描到的文件  :"
    printf '%s\n' "$CONFIG_FILES" | while IFS= read -r _f; do
        [ -n "$_f" ] && printf '                - %s\n' "$_f"
    done

    check_port_available || return 1

    if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        printf '\n即将修改配置并重启 SSH 服务。请先确认：\n'
        printf '  1) 云厂商安全组/本机防火墙已放行 %s；\n' "$NEW_PORT"
        printf '  2) 保留当前 SSH 会话不关闭，另开一个窗口验证；\n'
        printf '  3) 配置会先备份，失败会自动回滚。\n'
        printf '继续？[y/N] '
        read -r _ans </dev/tty 2>/dev/null || _ans=n
        case "$_ans" in y|Y|yes|YES) ;; *) log "已取消。"; return 0 ;; esac
    fi

    # 先备份，再放行端口，最后才改配置
    backup_all
    trap on_abort INT TERM HUP

    handle_selinux || warn "SELinux 处理未完成（继续）。"
    handle_firewall || { warn "已中止，sshd 配置未做任何修改。"; return 1; }

    ROLLBACK_ON_ABORT=1
    if ! apply_configs; then
        warn "改写配置失败，正在回滚..."
        restore_backup "$BACKUP_DIR" >/dev/null 2>&1
        ROLLBACK_ON_ABORT=0
        return 1
    fi
    if ! validate_config; then
        warn "正在回滚..."
        restore_backup "$BACKUP_DIR" || warn "回滚失败，请手工恢复: $BACKUP_DIR"
        ROLLBACK_ON_ABORT=0
        return 1
    fi
    if ! write_socket_dropin; then
        warn "ssh.socket drop-in 写入失败，正在回滚..."
        restore_backup "$BACKUP_DIR" >/dev/null 2>&1
        ROLLBACK_ON_ABORT=0
        return 1
    fi

    if ! restart_ssh; then
        warn "重启失败，正在自动回滚配置..."
        if restore_backup "$BACKUP_DIR"; then
            restart_ssh >/dev/null 2>&1 || warn "回滚后重启仍失败，请立即手动重启 SSH！"
            err "已回滚到修改前的配置，SSH 端口保持不变。"
        else
            err "自动回滚失败，请手工恢复: $BACKUP_DIR"
        fi
        ROLLBACK_ON_ABORT=0
        return 1
    fi
    ROLLBACK_ON_ABORT=0

    _vrc=0
    verify || _vrc=1
    show_effective_ports

    printf '\n'
    if [ "$_vrc" -eq 0 ]; then
        ok "完成：SSH 端口已设为 $NEW_PORT"
    else
        warn "配置已写入且服务已重启，但本机没能确认 $NEW_PORT 在监听。"
    fi
    dim "  备份目录 : ${BACKUP_DIR:-（dry-run 未备份）}"
    dim "  新连接测试: ssh -p $NEW_PORT <user>@<host>"
    dim "  回滚      : bash $PROG -rollback（需 root；本脚本不依赖 sudo）"
    [ "$KEEP_OLD" -eq 1 ] && dim "  验证通过后，不带 -keep-old 再执行一次即可关闭旧端口。"
    [ "$NO_RESTART" -eq 1 ] && warn "本次用了 -no-restart，请手动重启 SSH 服务。"
    return "$_vrc"
}

main "$@"
