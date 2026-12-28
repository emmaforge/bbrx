# bbrx

一键把 Debian/Ubuntu 换成最新 XanMod LTS 内核（BBRv3），并自编译一个
「硬冲版」BBRv3 模块 `bbrx`：把 BBRv3 的丢包退让阈值从 2% 抬高，
去掉预留 headroom。专治白天回国线路高丢包时 BBRv3 速度塌到个位数的问题，
保留 v3 的 pacing 和带宽估计，延迟比 BBRv1 硬冲低得多。

实测（日本 VPS，IPv6 入口，VLESS+WS，白天高丢包时段）：
原版 BBRv3 下载 0.65 Mbps → bbrx 60.3 Mbps。

> ⚠️ **小机器警告**：内存小于 512MB 的机器不推荐安装。已有两台小机器
> （464MB、213MB）安装后重启 SSH 连不上、CPU 拉满的先例，原因尚未查清。
> 这类机器请稳用原版内核 + BBRv1；确要尝试，先确认服务商有 VNC 控制台
> 可选原版内核启动救机。

## 一键安装（下载脚本并打开交互面板）

```bash
wget -q --no-cache -O /usr/local/sbin/bbrx.sh "https://raw.githubusercontent.com/emmaforge/bbrx/main/bbrx.sh?$(date +%s)" && chmod +x /usr/local/sbin/bbrx.sh && ln -sf /usr/local/sbin/bbrx.sh /usr/local/bin/bbrx && bbrx
```

## 交互面板

安装后一键呼出：

```bash
bbrx
```

新机器直接选 `1` 一键调优即可：未安装会自动先装，需要重启会提示，重启后再选 `1`。选 `2` 是只安装不调优。

面板共 7 项：

1. 一键调优（实测丢包 + 生成最优参数）
2. 安装/更新 LTS 内核 + bbrx
3. 修改丢包阈值（即时生效）
4. 瘦身清理
5. 更新脚本
6. 回滚调优参数
7. 卸载 bbrx 切回原版

## 一键调优

全速实测：选 2–3 个对端节点（默认大陆节点，并自动附带同地区延迟最低的 iperf3 服务器，手动输序号选），每节点全速跑 20 秒，按重传算出丢包率，直接生成参数：阈值 = 丢包率 + 12（夹在 15–45%）、beta = 0、补偿增益 = 100 + 丢包率/2（封顶 125%）。应用后立刻复测，确认保存才落盘，不保存自动恢复原参数。参数经测试机人为丢包网格验证，10%/20% 丢包下这组比例最稳。

## 运行时参数

v1.12 起阈值、beta、pacing 增益都是模块运行时参数，改完即时生效、不用重编，落盘到 `/etc/modprobe.d/tcp_bbrx.conf` 重启保持。`bbrx thresh 35` 改阈值即时生效。

## 命令

```bash
sudo bbrx.sh install [--reboot]    # 装最新 LTS 内核 + 编译 bbrx + 持久化
sudo bbrx.sh uninstall [--reboot]  # 卸载 bbrx，切回原版内核（重启后再跑一次 purge XanMod）
bbrx.sh status                     # 查看状态
bbrx.sh thresh [2-90]              # 改丢包阈值，即时生效
bbrx.sh slim                       # 瘦身清理
bbrx.sh update                     # 更新脚本本身
```

## 按机器自适应

- CPU 指令集等级自动选 x64v2 / x64v3 包（含 AMD `abm` 命名兼容）
- 发行版与代号自动识别（Debian / Ubuntu）
- fq 平滑 quantum 按网卡 MTU 计算，socket 缓冲按 BDP 公式并按内存封顶
- BBRv3 源码按装上的内核版本去 XanMod 对应分支拉取
- 编译器（clang/lld）缺失自动安装，装完自动瘦身删除（约省 2G 硬盘）

## 持久性

GRUB 默认锁定 LTS 内核、模块装入系统模块目录开机自动加载、
开机服务自动切 cc=bbrx 并恢复 fq 平滑队列、sysctl 落盘。重启不掉。

`apt upgrade` 升了新 LTS 内核后有钩子自动重编模块（撞 apt 锁时延迟重编），不用手动处理。

## 回滚

```bash
sudo sysctl -w net.ipv4.tcp_congestion_control=bbr   # 临时切回原版，不用重启
sudo bbrx.sh uninstall --reboot                      # 完整卸载
```

面板选 `6` 可回滚到调优前的参数。
