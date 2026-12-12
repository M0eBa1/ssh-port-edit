# ssh-port-522：一键把 SSH 端口改成 522 并重启

一个 POSIX sh 脚本，兼容各主流 Linux 发行版（systemd / SysV / OpenRC / runit，含 Ubuntu 22.10+ 的
`ssh.socket` 套接字激活）以及 FreeBSD / OpenBSD / NetBSD。

核心目标是**改端口但绝不把自己锁在外面**：先备份、先放行端口、`sshd -t` 校验通过才重启，
任何一步失败都自动还原。

```
ssh-port-522/
├── set-ssh-port.sh      # 主脚本（POSIX sh，无 bash 专有语法）
└── tests/
    └── run-tests.sh     # 自测：用假 sshd + 假根目录，不需要 root、不动真实系统
```

> Windows 与 macOS 不在支持范围：Windows 的 OpenSSH 是另一套服务管理方式；macOS 的 sshd 由
> launchd 的 `SockServiceName` 决定（`sshd -i` 模式），改 `sshd_config` 里的 `Port` 根本不生效。
> 这两类系统请用各自的方式处理，脚本不会“假装成功”。

## 快速开始

```sh
# 0) 上传后先预演（不需要 root，只要能读配置）
bash set-ssh-port.sh -port 522 -dry-run

# 1) 正式改：已是 root 就直接跑；非 root 用 sudo / doas / su -c 提权
bash set-ssh-port.sh -port 522

# 2) 另开一个终端验证（不要关掉当前会话）
ssh -p 522 用户名@主机

# 3) 确认没问题即完成；想先双端口并存可以用：
bash set-ssh-port.sh -port 522 -keep-old   # 522 与 22 同时监听
bash set-ssh-port.sh -port 522            # 验证后再执行一次，关掉旧端口
```

> 脚本本身**从不调用 sudo**：能提权就提权，没有 sudo 的机器（Alpine/精简镜像/容器）用 root
> 直接跑即可。参数用**单横线**，大小写不敏感（`-port` / `-Port` 都行），也兼容双横线（`--port 522`）。

## 没有 sudo / 非 root 环境

| 场景 | 命令 |
| --- | --- |
| 已经是 root（容器、`su -`、云主机默认 root） | `bash set-ssh-port.sh -port 522` |
| 有 sudo 且免密 | `sudo -n bash set-ssh-port.sh -port 522` |
| 有 sudo 但需要密码 | `sudo bash set-ssh-port.sh -port 522` |
| 只有 doas（OpenBSD、部分精简系统） | `doas bash set-ssh-port.sh -port 522` |
| 只有 su，没有 sudo/doas | `su -c 'bash /tmp/set-ssh-port.sh -port 522'` |
| Docker 容器内（已知容器名） | `docker exec -u 0 <容器名> sh -c 'bash /tmp/set-ssh-port.sh -port 522'` |
| 只想看现状 / 预演 | `bash set-ssh-port.sh -status`、`bash set-ssh-port.sh -dry-run`（不需要 root） |

非 root 执行正式修改时，脚本会直接报错并列出本机可用的提权方式（sudo / doas / su -c），
不会拿半截权限去改配置。

## 支持矩阵

| 系统 | 服务管理 | 重启方式 |
| --- | --- | --- |
| Ubuntu / Debian | systemd（`ssh.service`） | `systemctl restart ssh` |
| Ubuntu 22.10+ / Debian 13 | systemd 套接字激活（`ssh.socket`） | 写 `ssh.socket.d` drop-in 后 `systemctl restart ssh.socket` |
| RHEL / CentOS / Rocky / Alma / Fedora | systemd（`sshd.service`） | `systemctl restart sshd` |
| Arch / Manjaro / openSUSE | systemd（`sshd.service`） | `systemctl restart sshd` |
| Alpine / Gentoo | OpenRC | `rc-service sshd restart` |
| Void | runit | `sv restart sshd` |
| Devuan / 各种容器 | SysV init | `/etc/init.d/ssh restart` |
| FreeBSD / OpenBSD / NetBSD / DragonFly | rc.d | `service sshd restart` |

检测顺序：`/run/systemd/system` → `rc-service` → `sv` → `/etc/init.d`，BSD 直接走 rc.d。
识别不到时还有最后一招：读 `/run/sshd.pid` 并校验进程名后发 `SIGHUP`（只重读配置并重新 bind，不会断开已建立连接）。

## 参数

| 参数 | 说明 |
| --- | --- |
| `-port N` | 目标端口，默认 `522` |
| `-keep-old` | 保留原端口一起监听（过渡期用；验证成功后不带此参数再跑一次即可关闭） |
| `-close-old` | 移除旧端口的防火墙放行（默认保留；会自动跳过当前 SSH 会话正在用的端口） |
| `-dry-run` | 只预演：输出 diff，不写文件、不改防火墙、不重启 |
| `-yes` / `-y` | 跳过交互确认（适合放进自动化） |
| `-no-restart` | 只改配置，不重启 |
| `-no-firewall` / `-no-selinux` | 跳过对应处理 |
| `-rollback` | 恢复到**最近一次**修改前的配置并重启 |
| `-rollback-origin` | 恢复到**第一次运行前**的原始配置并重启 |
| `-status` | 查看当前配置端口、`sshd -T` 生效端口、实际监听 |
| `-config PATH` | 手动指定 `sshd_config` |
| `-root DIR` | 测试用：把所有路径前缀到 DIR，跳过防火墙/SELinux/服务操作 |

所有参数都同时接受 `--port` 这种双横线写法，也支持 `-port=522`。

## 它到底改了什么

1. 定位 `sshd_config`：优先取运行中 sshd 的 `-f` 参数，其次 `/etc/ssh/sshd_config`、
   `/usr/local/etc/ssh/sshd_config` 等常见路径。
2. 解析 `Include`（按 sshd 规则：相对路径以 `/etc/ssh` 为基准）与 `sshd_config.d/*.conf`，
   把所有会生效的配置文件都纳入管理（云镜像常见的 `50-cloud-init.conf` 里藏着 `Port 22`，不改它 22 会继续监听）。
3. 收集当前生效端口：用 `sshd -T` 拿真实值（因此“配置里没写 Port、默认 22”这种情况也能识别）。
4. 备份这些文件到 `/var/lib/ssh-port-522/backup-<时间戳>/`（FreeBSD 在 `/var/db/`），写好清单与原始端口。
5. SELinux（Enforcing）下先 `semanage port -a -t ssh_port_t -p tcp 522`。
6. 防火墙先放行新端口：firewalld / ufw / nftables / iptables（检测到启用中的防火墙但放行失败会**直接中止**，不改配置）。
7. 注释掉所有旧的 `Port` 行，把显式写了端口的 `ListenAddress 0.0.0.0:22` 改成不带端口的形式，
   再在**第一个 `Match` 块之前**插入托管块：

   ```
   # BEGIN ssh-port-522-managed (由 set-ssh-port.sh 生成，请勿手工编辑)
   Port 522
   # END ssh-port-522-managed
   ```

   （`Port` 不允许出现在 `Match` 块里，位置放错会让 sshd 启动失败。）
8. `sshd -t` 校验；失败立即还原。
9. 重启服务（socket 激活环境下改为更新 `ssh.socket` 的 `ListenStream` 并重启 socket）。
10. 轮询确认新端口在监听，并打印生效端口与回滚命令。

重复执行是**幂等**的：托管块会先删后插，不会出现两个 `Port 522`。

## 为什么不会把自己锁死

- **先改防火墙再改配置**：端口先放行，配置后生效；放行失败直接中止，配置一个字都不改。
- **改前必备份**：清单记录每个文件的原路径，回滚按清单还原。
- **两处校验**：写入前后各有自检（`Port 522` 必须恰好写入、`sshd -t` 必须通过）。
- **重启失败自动回滚**：`systemctl restart` 是“先停再起”，若 522 被占用等原因起不来，
  脚本会把配置还原并重启回原端口，而不是留一个已经停掉的 sshd。
- **中断保护**：备份完成到重启成功之间收到 `Ctrl-C` / `TERM` / `HUP`，会自动回滚并清理临时文件。
- **托管块损坏则拒绝执行**：如果 `BEGIN`/`END` 标记被手工改坏，脚本报错退出，绝不按“删到文件末尾”的方式误删配置。
- **端口占用预检**：522 已被别的进程占用时，直接报错退出，不做任何修改。

> 仍然建议：操作时**保留一个已登录的 SSH 会话不关闭**，并确认有控制台/VNC 兜底。

## 回滚

```sh
bash set-ssh-port.sh -port 522 -rollback          # 回到上一次修改前（需 root）
bash set-ssh-port.sh -port 522 -rollback-origin   # 回到第一次运行前的原始配置
```

备份目录（可手工 `cp` 回来）：

```
/var/lib/ssh-port-522/
├── last-backup          # 最近一次备份目录
├── origin-backup        # 第一次运行前的备份目录
└── backup-20261212-111500/
    ├── manifest.tsv     # 备份文件 <TAB> 原路径
    ├── created.tsv      # 本次新建的文件（如 ssh.socket drop-in）
    └── 001-sshd_config ...
```

## 改完连不上？按顺序排查

```sh
# 以下命令都需 root；没有 sudo 就直接用 root 执行（去掉 sudo）
# 1) 配置是否真的生效
sshd -T | grep -i '^port'
ss -ltnp | grep -E ':(22|522)\b'

# 2) 本机防火墙
firewall-cmd --list-ports        # firewalld
ufw status verbose               # ufw
nft list ruleset | grep 522      # nftables
iptables -S | grep 522           # iptables

# 3) SELinux
getenforce
semanage port -l | grep ssh_port_t

# 4) 云厂商安全组 / 网络 ACL（脚本管不到，必须自己放行 522）

# 5) Ubuntu 22.10+ 套接字激活：端口由 ssh.socket 决定
systemctl status ssh.socket
systemctl show ssh.socket -p Listen
cat /etc/systemd/system/ssh.socket.d/10-ssh-port.conf 2>/dev/null

# 6) 云镜像自带的 drop-in 又写回了 22
grep -rn '^[[:space:]]*Port' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/
```

实在不行就回滚，回到原来的 22 端口：

```sh
bash set-ssh-port.sh -port 522 -rollback
```

## 运行自测

不需要 root，也不会碰真实配置（用 `-root` 指到临时目录 + 假 `sshd`）：

```sh
sh tests/run-tests.sh
```

覆盖：基本改写、幂等、`-keep-old`、`-dry-run` 无副作用、`sshd -t` 失败自动回滚、
`-rollback` / `-rollback-origin`、隐式 22、`ListenAddress host:port`、损坏托管块拒绝、
单横线/双横线参数解析、`-status`。

## 备注

- 脚本用 POSIX sh 编写（`bash` / `dash` / `ash` / busybox 均可），没有数组、`local`、`[[ ]]`。
- 参数单横线、大小写不敏感，`--port` 之类的双横线写法也兼容。
- 需要 root，但**不依赖 sudo**：root 直接跑、`su -c`、`doas`、`docker exec -u 0` 都行。
- 容器里若没有 systemd、sshd 由 entrypoint 直接拉起来，重启可能落到 `SIGHUP` 分支；
  这种情况更推荐 `-no-restart` 后自行重启容器。
- `-close-old` 默认不会动 22 端口，也不会动你当前会话正在使用的端口，防止断线即失联。
