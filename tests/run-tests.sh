#!/bin/sh
# ============================================================================
# run-tests.sh —— set-ssh-port.sh 的自测（不需要真实 sshd / root）
#
# 用 --root 把脚本的“根目录”指向临时目录，用假 sshd 代替真实校验，
# Linux / macOS / Git Bash 下都能跑：  sh tests/run-tests.sh
# ============================================================================
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$HERE/../set-ssh-port.sh
WORK=$HERE/.tmp
R=$WORK/root
FAKE=$WORK/bin/fake-sshd
PASS=0
FAIL=0

[ -f "$SCRIPT" ] || { echo "找不到脚本: $SCRIPT"; exit 1; }
rm -rf "$WORK"
mkdir -p "$WORK/bin" "$WORK/orig" "$R/var/lib"

# ---------------------------------------------------------------- 断言工具 ----
ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$*"; }
no()  { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$*"; }

assert_file_has()   { if grep -qE -- "$2" "$1"; then ok "$3"; else no "$3  [文件 $1 缺少 /$2/]"; fi; }
assert_file_lacks() { if grep -qE -- "$2" "$1"; then no "$3  [文件 $1 仍含 /$2/]"; else ok "$3"; fi; }
assert_eq()         { if [ "$1" = "$2" ]; then ok "$3"; else no "$3  [期望 '$2' 实得 '$1']"; fi; }
assert_cmd_fail()   { desc=$1; shift; if "$@" >/dev/null 2>&1; then no "$desc"; else ok "$desc"; fi; }

# ---------------------------------------------------------------- 假环境 ------
mk_fake_sshd() { # $1 = sshd -t 的退出码
    cat > "$FAKE" <<EOF
#!/bin/sh
# 假 sshd：-t 返回指定退出码；-T 按配置输出生效端口（没有 Port 时输出默认 22）
if [ "\${1:-}" = "-t" ]; then exit ${1:-0}; fi
if [ "\${1:-}" = "-T" ]; then
    awk '
        { line = \$0; sub(/^[ \t]+/, "", line) }
        line == "" || substr(line, 1, 1) == "#" { next }
        tolower(substr(line, 1, 4)) == "port" {
            rest = substr(line, 5)
            if (rest == "" || rest ~ /^[ \t]/) {
                sub(/^[ \t]+/, "", rest); split(rest, a, /[ \t]+/); print "port", a[1]; n++
            }
            next
        }
        tolower(substr(line, 1, 13)) == "listenaddress" {
            rest = substr(line, 14)
            if (rest ~ /:[0-9]+[ \t]*\$/) { sub(/^.*:/, "", rest); print "port", rest; n++ }
        }
        END { if (n == 0) print "port 22" }
    ' "\${3:-/dev/null}"
    exit 0
fi
exit 0
EOF
    chmod +x "$FAKE"
}

new_root() {
    rm -rf "$R"
    mkdir -p "$R/etc/ssh/sshd_config.d" "$R/var/lib"
    cat > "$R/etc/ssh/sshd_config" <<'EOF'
# 测试用 sshd_config
Port 22
Port 2222
PermitRootLogin no
Include /etc/ssh/sshd_config.d/*.conf
Match User bob
    X11Forwarding no
EOF
    cat > "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" <<'EOF'
# cloud-init 生成的片段
PasswordAuthentication no
port 22
EOF
    cp -p "$R/etc/ssh/sshd_config" "$WORK/orig/sshd_config"
    cp -p "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" "$WORK/orig/50-cloud-init.conf"
}

run_main() {
    SSH_PORT_MANAGER_OS=linux \
    SSH_PORT_MANAGER_INIT=systemd \
    SSH_PORT_MANAGER_SSHD="$FAKE" \
    NO_COLOR=1 \
        sh "$SCRIPT" --root "$R" "$@"
}

# ---------------------------------------------------------------- 用例 --------
echo "== 准备环境"
mk_fake_sshd 0
new_root
ok "临时根目录: $R"

echo
echo "== 用例 1: 基本改写（22/2222 → 522）"
run_main --yes > "$WORK/run1.log" 2>&1
assert_eq "$?" 0 "退出码 0"
assert_file_has   "$R/etc/ssh/sshd_config" '^Port 522$'                     "主配置含 Port 522"
assert_file_has   "$R/etc/ssh/sshd_config" '#ssh-port-522# Port 22'         "旧 Port 22 已注释"
assert_file_has   "$R/etc/ssh/sshd_config" '#ssh-port-522# Port 2222'       "旧 Port 2222 已注释"
assert_file_lacks "$R/etc/ssh/sshd_config" '^Port (22|2222)$'               "主配置无旧端口监听"
assert_file_lacks "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" '^port 22$' "片段中的旧端口已注释"
assert_file_has   "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" '#ssh-port-522# port 22' "片段注释保留标记"
assert_file_has   "$R/etc/ssh/sshd_config" '^# BEGIN ssh-port-522-managed'  "托管块已写入"
assert_file_has   "$R/etc/ssh/sshd_config" '^# END ssh-port-522-managed'    "托管块结束标记存在"

ln_port=$(awk '/^Port 522$/{print NR; exit}' "$R/etc/ssh/sshd_config")
ln_match=$(awk '/^Match /{print NR; exit}' "$R/etc/ssh/sshd_config")
if [ -n "$ln_port" ] && [ -n "$ln_match" ] && [ "$ln_port" -lt "$ln_match" ]; then
    ok "托管块位于第一个 Match 之前（Port=$ln_port, Match=$ln_match）"
else
    no "托管块位置错误（Port=$ln_port, Match=$ln_match）"
fi

bk=$(cat "$R/var/lib/ssh-port-522/last-backup" 2>/dev/null)
if [ -n "${bk:-}" ] && [ -f "$bk/manifest.tsv" ]; then
    ok "备份目录与清单已生成"
    assert_eq "$(grep -c . "$bk/manifest.tsv")" "2" "备份清单包含 2 个文件"
    assert_file_has "$bk/001-sshd_config" '^Port 22$' "备份内容为原始配置"
else
    no "没有生成备份"
fi

echo
echo "== 用例 2: 幂等（重复执行不重复插入）"
run_main --yes > "$WORK/run2.log" 2>&1
assert_eq "$?" 0 "第二次执行退出码 0"
assert_eq "$(grep -c '^# BEGIN ssh-port-522-managed' "$R/etc/ssh/sshd_config")" "1" "托管块只有 1 个"
assert_eq "$(grep -c '^Port 522$' "$R/etc/ssh/sshd_config")" "1" "Port 522 只有 1 行"

echo
echo "== 用例 3: --keep-old 保留旧端口，再执行一次可去掉"
new_root
run_main --yes --keep-old > "$WORK/run3.log" 2>&1
assert_eq "$?" 0 "keep-old 退出码 0"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 22$'   "过渡期仍监听 22"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 2222$' "过渡期仍监听 2222"
run_main --yes > "$WORK/run3b.log" 2>&1
assert_file_lacks "$R/etc/ssh/sshd_config" '^Port 22$'   "再次执行后 22 已移除"
assert_file_lacks "$R/etc/ssh/sshd_config" '^Port 2222$' "再次执行后 2222 已移除"

echo
echo "== 用例 4: --dry-run 不落盘、不留临时文件"
new_root
run_main --dry-run --yes > "$WORK/run4.log" 2>&1
assert_eq "$?" 0 "dry-run 退出码 0"
if diff -q "$WORK/orig/sshd_config" "$R/etc/ssh/sshd_config" >/dev/null 2>&1; then
    ok "dry-run 未修改主配置"
else
    no "dry-run 竟然修改了主配置"
fi
if [ -z "$(find "$R/etc/ssh" -name '*sshport*' 2>/dev/null)" ]; then
    ok "dry-run 未在配置目录留下临时文件"
else
    no "dry-run 在配置目录留下了临时文件"
fi
assert_file_has "$WORK/run4.log" '^\+Port 522' "dry-run 输出包含变更预览"

echo
echo "== 用例 5: 校验失败自动回滚"
new_root
mk_fake_sshd 1
run_main --yes > "$WORK/run5.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok "sshd -t 失败时脚本返回非 0（rc=$rc）"; else no "sshd -t 失败时脚本仍返回 0"; fi
assert_file_has "$WORK/run5.log" '校验失败' "输出提示校验失败"
if diff -q "$WORK/orig/sshd_config" "$R/etc/ssh/sshd_config" >/dev/null 2>&1 && \
   diff -q "$WORK/orig/50-cloud-init.conf" "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" >/dev/null 2>&1; then
    ok "校验失败后配置文件已还原"
else
    no "校验失败后配置文件未还原"
fi
mk_fake_sshd 0

echo
echo "== 用例 6: --rollback / --rollback-origin"
new_root
run_main --yes > "$WORK/run6a.log" 2>&1
run_main --rollback > "$WORK/run6.log" 2>&1
assert_eq "$?" 0 "rollback 退出码 0"
if diff -q "$WORK/orig/sshd_config" "$R/etc/ssh/sshd_config" >/dev/null 2>&1; then
    ok "主配置已还原"
else
    no "主配置未还原"
fi
if diff -q "$WORK/orig/50-cloud-init.conf" "$R/etc/ssh/sshd_config.d/50-cloud-init.conf" >/dev/null 2>&1; then
    ok "片段配置已还原"
else
    no "片段配置未还原"
fi

# 连续改两次后：--rollback 回到上一次，--rollback-origin 回到最初
new_root
run_main --yes > /dev/null 2>&1
run_main --yes --port 2222 > /dev/null 2>&1
run_main --rollback > "$WORK/run6b.log" 2>&1
assert_eq "$?" 0 "第二次 rollback 退出码 0"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 522$' "rollback 回到上一次修改（522）"
run_main --rollback-origin > "$WORK/run6c.log" 2>&1
assert_eq "$?" 0 "rollback-origin 退出码 0"
assert_file_lacks "$R/etc/ssh/sshd_config" '^Port 522$' "rollback-origin 已清除 522"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 22$'   "rollback-origin 恢复到最初 22"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 2222$' "rollback-origin 恢复到最初 2222"

echo
echo "== 用例 7: 隐式 22 端口（配置里没有 Port 行）"
new_root
printf '# 完全没写 Port\nPermitRootLogin no\n' > "$R/etc/ssh/sshd_config"
: > "$R/etc/ssh/sshd_config.d/50-cloud-init.conf"
run_main --yes --keep-old > "$WORK/run7.log" 2>&1
assert_eq "$?" 0 "隐式 22 + keep-old 退出码 0"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 22$'   "keep-old 时补上隐式的 22"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 522$'  "新端口 522 已写入"
run_main --yes > "$WORK/run7b.log" 2>&1
assert_file_lacks "$R/etc/ssh/sshd_config" '^Port 22$' "不带 keep-old 后关闭 22"

echo
echo "== 用例 8: ListenAddress host:port 也会被改写"
new_root
cat > "$R/etc/ssh/sshd_config" <<'EOF'
PermitRootLogin no
ListenAddress 0.0.0.0:22
Include /etc/ssh/sshd_config.d/*.conf
EOF
: > "$R/etc/ssh/sshd_config.d/50-cloud-init.conf"
run_main --yes > "$WORK/run8.log" 2>&1
assert_eq "$?" 0 "ListenAddress 场景退出码 0"
assert_file_has   "$R/etc/ssh/sshd_config" '^ListenAddress 0.0.0.0$'               "ListenAddress 去掉端口"
assert_file_has   "$R/etc/ssh/sshd_config" '#ssh-port-522# ListenAddress 0.0.0.0:22' "原行被注释保留"
assert_file_has   "$R/etc/ssh/sshd_config" '^Port 522$'                            "写入 Port 522"
assert_file_lacks "$R/etc/ssh/sshd_config" '^ListenAddress .*:22$'                 "不再有显式 22 端口监听"

echo
echo "== 用例 9: 损坏的托管块会被拒绝而不是误删配置"
new_root
printf '# BEGIN ssh-port-522-managed\nPort 22\n' > "$R/etc/ssh/sshd_config"
cp -p "$R/etc/ssh/sshd_config" "$WORK/broken.before"
run_main --yes > "$WORK/run9.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok "损坏托管块时返回非 0（rc=$rc）"; else no "损坏托管块时仍返回 0"; fi
assert_file_has "$WORK/run9.log" '不完整' "输出提示托管块损坏"
if diff -q "$WORK/broken.before" "$R/etc/ssh/sshd_config" >/dev/null 2>&1; then
    ok "损坏时配置文件未被改动"
else
    no "损坏时配置文件被改动了"
fi

echo
echo "== 用例 10: 端口写法与参数校验"
new_root
run_main -yes -port 0522 > "$WORK/run10.log" 2>&1
assert_eq "$?" 0 "-port 0522 可用"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 522$' "前导 0 被规范化"
assert_cmd_fail "-port abc 被拒绝" run_main -port abc
assert_cmd_fail "-port 70000 被拒绝" run_main -port 70000
assert_cmd_fail "-port 0 被拒绝" run_main -port 0
assert_cmd_fail "未知参数被拒绝" run_main -port
if sh "$SCRIPT" -help > /dev/null 2>&1; then ok "-help 可用"; else no "-help 失败"; fi

echo
echo "== 用例 10b: 单横线短选项与大小写不敏感"
new_root
run_main -yes -Port 522 -keep-old > "$WORK/run10b.log" 2>&1
assert_eq "$?" 0 "-Port / -keep-old 可用"
assert_file_has "$R/etc/ssh/sshd_config" '^Port 22$' "短选项 keep-old 生效"
run_main -yes -port=5220 > "$WORK/run10c.log" 2>&1
assert_file_has "$R/etc/ssh/sshd_config" '^Port 5220$' "-port=5220 可用"
run_main -dry-run > "$WORK/run10d.log" 2>&1
assert_eq "$?" 0 "-dry-run 可用"
run_main -status > "$WORK/run10e.log" 2>&1
assert_eq "$?" 0 "-status 可用"
assert_cmd_fail "-port -5 被拒绝" run_main -port -5

echo
echo "== 用例 11: --status"
new_root
run_main --status > "$WORK/run11.log" 2>&1
assert_eq "$?" 0 "status 退出码 0"
assert_file_has "$WORK/run11.log" 'Port 22' "status 显示当前配置端口"

echo
echo "== 用例 12: 非 root 时给出可执行的提权提示"
if [ "$(id -u 2>/dev/null || echo 0)" -ne 0 ]; then
    _out=$(SSH_PORT_MANAGER_OS=linux SSH_PORT_MANAGER_INIT=systemd SSH_PORT_MANAGER_SSHD="$FAKE" NO_COLOR=1 \
        sh "$SCRIPT" -port 522 -yes 2>&1)
    _rc=$?
    if [ "$_rc" -ne 0 ]; then ok "非 root 直接执行返回非 0"; else no "非 root 直接执行竟然返回 0"; fi
    case "$_out" in *"root 权限"*) ok "输出说明需要 root 权限" ;; *) no "缺少 root 权限提示" ;; esac
    case "$_out" in
        *"su -c"*|*"sudo"*|*"doas"*) ok "输出给出具体提权方式" ;;
        *) no "输出没有给出提权方式" ;;
    esac
else
    ok "当前已是 root，跳过该用例"
fi

echo
echo "============================================================"
printf '通过: %s   失败: %s\n' "$PASS" "$FAIL"
if [ "$FAIL" -eq 0 ]; then
    printf '\033[32m全部通过\033[0m\n'
    rm -rf "$WORK"
    exit 0
fi
printf '\033[31m有失败用例，临时目录保留在 %s\033[0m\n' "$WORK"
exit 1
