# bbrx

一键把 Debian/Ubuntu 换成最新 XanMod LTS 内核（BBRv3），并自编译一个
「硬冲版」BBRv3 模块 `bbrx`：把 BBRv3 的丢包退让阈值从 2% 抬到 60%，
去掉预留 headroom。专治白天回国线路高丢包时 BBRv3 速度塌到个位数的问题，
保留 v3 的 pacing 和带宽估计，延迟比 BBRv1 硬冲低得多。

实测（日本 VPS，IPv6 入口，VLESS+WS，白天高丢包时段）：
原版 BBRv3 下载 0.65 Mbps → bbrx 60.3 Mbps。

> ⚠️ **小机器警告**：内存小于 512MB 的机器不推荐安装。已有两台小机器
> （464MB、213MB）安装后重启 SSH 连不上、CPU 拉满的先例，原因尚未查清。
> 这类机器请稳用原版内核 + BBRv1；确要尝试，先确认服务商有 VNC 控制台
> 可选原版内核启动救机。

## 一键安装（下载脚本并打开交互面板，选 2 安装并重启）

```bash
wget -q --no-cache -O /usr/local/sbin/bbrx.sh "https://raw.githubusercontent.com/emmaforge/bbrx/main/bbrx.sh?$(date +%s)" && chmod +x /usr/local/sbin/bbrx.sh && ln -sf /usr/local/sbin/bbrx.sh /usr/local/bin/bbrx && bbrx
```

## 交互面板

安装后一键呼出：

```bash
bbrx
```

面板可安装/卸载/重启/临时切换 bbr 与 bbrx，顶部实时显示内核、算法、模块状态。

## 命令

```bash
sudo bbrx.sh install [--reboot]    # 装最新 LTS 内核 + 编译 bbrx + 持久化
sudo bbrx.sh uninstall [--reboot]  # 卸载 bbrx，切回原版内核（重启后再跑一次 purge XanMod）
bbrx.sh status                     # 查看状态
```

## 按机器自适应

- CPU 指令集等级自动选 x64v2 / x64v3 包（含 AMD `abm` 命名兼容）
- 发行版与代号自动识别（Debian / Ubuntu）
- fq 平滑 quantum 按网卡 MTU 计算，socket 缓冲按内存分档
- BBRv3 源码按装上的内核版本去 XanMod 对应分支拉取
- 编译器（clang/lld）缺失自动安装

## 持久性

GRUB 默认锁定 LTS 内核、模块装入系统模块目录开机自动加载、
开机服务自动切 cc=bbrx 并恢复 fq 平滑队列、sysctl 落盘。重启不掉。

注意：`apt upgrade` 升了新 LTS 内核后，重启前先跑一次 `sudo bbrx.sh install`
给新内核重编模块，否则回落原版 bbr（不断网，只是变慢）。

## 回滚

```bash
sudo sysctl -w net.ipv4.tcp_congestion_control=bbr   # 临时切回原版，不用重启
sudo bbrx.sh uninstall --reboot                      # 完整卸载
```

丢包阈值可调：`BBRX_LOSS_THRESH=30 sudo bbrx.sh install`（默认 60，原版 2）。
