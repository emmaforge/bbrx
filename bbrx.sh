#!/bin/bash
# bbrx.sh - one-command XanMod LTS (BBRv3) kernel + hard-charge bbrx module
# Adapts to the machine: CPU x86-64 level, distro, MTU, RAM, running kernel.
# Usage:
#   sudo ./bbrx.sh install [--reboot]    install latest LTS + build bbrx
#   sudo ./bbrx.sh uninstall [--reboot]  remove bbrx, back to stock kernel
#   ./bbrx.sh status                     show current state
set -u
BBRX_VERSION="1.11"

LOSS_THRESH_PCT="${BBRX_LOSS_THRESH:-60}"   # stock BBRv3: 2%
STATE_DIR=/var/lib/bbrx
BUILD_DIR=/root/bbrx-build
MODULES_LOAD=/etc/modules-load.d/tcp_bbrx.conf
TUNE_SCRIPT=/usr/local/sbin/muse-bbr-tune.sh
SYSCTL_FILE=/etc/sysctl.d/99-zz-muse-bbr.conf

log()  { echo "[bbrx] $*"; }
die()  { echo "[bbrx] ERROR: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root (sudo)"; }

# ---------- machine detection ----------
detect_cpu_level() {
    local flags; flags=$(grep -m1 '^flags' /proc/cpuinfo)
    grep -qw abm <<<"$flags" && flags="$flags lzcnt"  # AMD names lzcnt as abm
    local v3="avx avx2 bmi1 bmi2 f16c fma lzcnt movbe xsave"
    local v2="cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3"
    local ok=1 f
    for f in $v3; do grep -qw "$f" <<<"$flags" || ok=0; done
    if [ $ok = 1 ]; then echo x64v3; return; fi
    ok=1
    for f in $v2; do grep -qw "$f" <<<"$flags" || ok=0; done
    if [ $ok = 1 ]; then echo x64v2; return; fi
    echo x64v1
}

detect_distro() {
    . /etc/os-release 2>/dev/null || die "no /etc/os-release"
    case "$ID" in
        debian|ubuntu) echo "$ID $VERSION_CODENAME" ;;
        *) die "unsupported distro: $ID (need debian/ubuntu)" ;;
    esac
}

detect_iface() {
    ip -o -4 route show default 2>/dev/null | head -1 |
        awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_quantum() {  # fq quantum ~= one packet on this link
    local iface mtu
    iface=$(detect_iface); iface=${iface:-eth0}
    mtu=$(cat "/sys/class/net/$iface/mtu" 2>/dev/null || echo 1500)
    local q=$((mtu - 200))
    [ "$q" -lt 576 ] && q=576
    echo "$q"
}

detect_ram_mb() { awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo; }

# Bandwidth for BDP: env > saved state > NIC link speed (capped) > 500
detect_bw_mbps() {
    if [ -n "${BBRX_BW_MBPS:-}" ]; then echo "$BBRX_BW_MBPS"; return; fi
    if [ -f "$STATE_DIR/bw_mbps" ]; then cat "$STATE_DIR/bw_mbps"; return; fi
    local iface speed
    iface=$(detect_iface); iface=${iface:-eth0}
    speed=$(cat "/sys/class/net/$iface/speed" 2>/dev/null)
    case "$speed" in ''|*[!0-9]*) echo 500; return;; esac
    [ "$speed" -gt 1000 ] && speed=1000
    [ "$speed" -lt 10 ] && speed=500
    echo "$speed"
}

# BDP buffer sizing (borrowed from tcpfit's derivation, MIT):
#   buf_max = min(2*BDP + 2MiB, RAM/32, 256MiB), floor 4MiB
# RAM/32 = tcp_mem max (RAM/4) / 8, so >=8 full-rate flows fit the budget.
# RTT assumed 150ms (cross-border proxy paths); override BBRX_RTT_MS.
calc_buf_bytes() {  # <bw_mbps> <ram_mb> [rtt_ms]
    awk -v bw="$1" -v ram="$2" -v rtt="${3:-150}" 'BEGIN{
        bdp = bw*1000000/8*(rtt/1000)
        v = bdp*2 + 2097152
        cap = ram*32768
        if (cap > 268435456) cap = 268435456
        if (v > cap) v = cap
        if (v < 4194304) v = 4194304
        printf "%d", v
    }'
}

calc_tcp_mem() {  # <ram_mb> -> "low pressure max" in pages (RAM/16, /8, /4)
    awk -v m="$1" 'BEGIN{
        pg=m*1024/4
        low=int(pg/16); pres=int(pg/8); max=int(pg/4)
        if(low<4096) low=4096; if(pres<8192) pres=8192; if(max<16384) max=16384
        printf "%d %d %d", low, pres, max
    }'
}

detect_buf_mb() {  # display helper: computed buf cap in MB (1 decimal)
    local bytes; bytes=$(calc_buf_bytes "$(detect_bw_mbps)" "$(detect_ram_mb)" "${BBRX_RTT_MS:-150}")
    awk -v b="$bytes" 'BEGIN{printf "%.1f", b/1048576}'
}

stock_kernel() {  # newest installed non-xanmod kernel, if any
    ls /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' |
        grep -v xanmod | sort -V | tail -1
}

grub_set_default() {  # $1 = kernel version string; returns 1 if not validated
    local distro_name="Debian GNU/Linux"
    [ -f /etc/os-release ] && distro_name=$(. /etc/os-release; echo "${NAME:-Debian GNU/Linux}")
    local entry="Advanced options for $distro_name>$distro_name, with Linux $1"
    if [ ! -f /etc/default/grub ]; then
        log "no /etc/default/grub, set boot default manually to $1"
        return 1
    fi
    mkdir -p "$STATE_DIR"
    cp -n /etc/default/grub "$STATE_DIR/grub.default.bak" 2>/dev/null
    if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
        sed -i "s|^GRUB_DEFAULT=.*|GRUB_DEFAULT=\"$entry\"|" /etc/default/grub
    else
        echo "GRUB_DEFAULT=\"$entry\"" >> /etc/default/grub
    fi
    update-grub >/dev/null 2>&1 || grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1
    # validate: generated menu must actually contain this kernel
    if [ -f /boot/grub/grub.cfg ] && grep -q "with Linux $1" /boot/grub/grub.cfg; then
        log "GRUB default -> $1 (validated in grub.cfg)"
        return 0
    fi
    log "WARNING: GRUB menu does not contain $1, boot default NOT trusted"
    return 1
}

# ---------- install ----------
# build + install tcp_bbrx.ko for kernel $1 with loss thresh $2%
build_bbrx_module() {
    local kver=$1 pct=$2
    mkdir -p "$BUILD_DIR" "$STATE_DIR"
    # fetch BBRv3 source matching this kernel's branch (e.g. 6.18)
    local branch; branch=$(echo "$kver" | cut -d. -f1,2)
    log "fetching tcp_bbr.c from XanMod branch $branch"
    cd "$BUILD_DIR" || die "cannot cd $BUILD_DIR"
    local base="https://gitlab.com/xanmod/linux/-/raw/$branch/net/ipv4"
    curl -fsSL --max-time 60 -o tcp_bbr.c   "$base/tcp_bbr.c"   || die "download tcp_bbr.c failed"
    curl -fsSL --max-time 60 -o tcp_dctcp.h "$base/tcp_dctcp.h" || die "download tcp_dctcp.h failed"
    grep -q 'bbr_loss_thresh' tcp_bbr.c || die "source does not look like BBRv3"

    # patch: raise loss bound, drop headroom, rename to bbrx
    cp tcp_bbr.c tcp_bbrx.c
    python3 - "$pct" <<'PY' || die "patch failed"
import re, sys
pct = sys.argv[1]
s = open('tcp_bbrx.c').read()
s, n = re.subn(r'bbr_loss_thresh = BBR_UNIT \* \d+ / 100',
               f'bbr_loss_thresh = BBR_UNIT * {pct} / 100', s)
assert n == 1, 'loss_thresh not found'
s, n = re.subn(r'bbr_inflight_headroom = BBR_UNIT \* \d+ / 100',
               'bbr_inflight_headroom = 0', s)
assert n == 1, 'headroom not found'
s = s.replace('.name\t\t= "bbr",', '.name\t\t= "bbrx",')
assert '"bbrx"' in s
s = s.replace('MODULE_DESCRIPTION("TCP BBR (Bottleneck Bandwidth and RTT)");',
              'MODULE_DESCRIPTION("TCP BBRx (BBRv3 hard-charge, loss bound raised)");')
# drop BTF kfunc registration: duplicates the builtin bbr registration
s = re.sub(r'BTF_KFUNCS_START\(tcp_bbr_check_kfunc_ids\).*?tcp_bbr_kfunc_set = \{\n.*?\n\};\n',
           '', s, flags=re.S)
s = s.replace('\tret = register_btf_kfunc_id_set(BPF_PROG_TYPE_STRUCT_OPS, &tcp_bbr_kfunc_set);\n'
              '\tif (ret < 0)\n\t\treturn ret;\n', '')
open('tcp_bbrx.c', 'w').write(s)
print('[bbrx] source patched: loss_thresh=%s%% headroom=0 name=bbrx' % pct)
PY

    echo 'obj-m += tcp_bbrx.o' > Makefile
    log "compiling tcp_bbrx.ko against $kver"
    make -C "/lib/modules/$kver/build" M="$PWD" LLVM=1 modules >/dev/null 2>&1 \
        || { make -C "/lib/modules/$kver/build" M="$PWD" LLVM=1 modules; die "module build failed"; }
    [ -f tcp_bbrx.ko ] || die "tcp_bbrx.ko not produced"

    mkdir -p "/lib/modules/$kver/extra"
    cp tcp_bbrx.ko "/lib/modules/$kver/extra/"
    depmod -a "$kver"
    echo tcp_bbrx > "$MODULES_LOAD"
    echo "$pct" > "$STATE_DIR/loss_thresh"
}

cmd_install() {
    need_root
    local reboot=0; [ "${1:-}" = "--reboot" ] && reboot=1
    [ "$(uname -m)" = x86_64 ] || die "only x86_64 supported"
    local level distro codename
    level=$(detect_cpu_level)
    [ "$level" = x64v1 ] && die "CPU below x86-64-v2, XanMod has no build for it"
    read -r distro codename <<<"$(detect_distro)"
    local quantum bw_mbps rtt_ms ram_mb buf_bytes
    quantum=$(detect_quantum)
    bw_mbps=$(detect_bw_mbps); rtt_ms="${BBRX_RTT_MS:-150}"; ram_mb=$(detect_ram_mb)
    if [ -t 0 ] && [ -z "${BBRX_BW_MBPS:-}" ]; then
        local bw_in
        read -rp "机器带宽 Mbps (用于 BDP 缓冲推导, 回车=$bw_mbps): " bw_in
        case "$bw_in" in ''|*[!0-9]*) ;; *) bw_mbps=$bw_in;; esac
    fi
    buf_bytes=$(calc_buf_bytes "$bw_mbps" "$ram_mb" "$rtt_ms")
    log "machine: $distro/$codename cpu=$level fq_quantum=$quantum bw=${bw_mbps}Mbps rtt=${rtt_ms}ms buf=$(awk -v b="$buf_bytes" 'BEGIN{printf "%.1fMB", b/1048576}') ram=${ram_mb}MB"
    mkdir -p "$STATE_DIR" "$BUILD_DIR"
    echo "$bw_mbps" > "$STATE_DIR/bw_mbps"
    echo "$rtt_ms" > "$STATE_DIR/rtt_ms"

    # XanMod apt repo (only if not already configured)
    if ! grep -Rqs xanmod /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null \
        || ! gpg --show-keys /usr/share/keyrings/xanmod-archive-keyring.gpg >/dev/null 2>&1; then
        log "adding XanMod apt repository"
        apt-get update -qq && apt-get install -y -qq wget curl gnupg >/dev/null
        local key_ok=0 try
        for try in 1 2 3; do
            if curl -fsSL --max-time 30 https://dl.xanmod.org/archive.key -o /tmp/xanmod.key 2>/dev/null \
                || wget -q -O /tmp/xanmod.key https://dl.xanmod.org/archive.key; then
                if grep -q 'BEGIN PGP PUBLIC KEY BLOCK' /tmp/xanmod.key \
                    && gpg --batch --yes --dearmor -o /usr/share/keyrings/xanmod-archive-keyring.gpg /tmp/xanmod.key 2>/dev/null \
                    && gpg --show-keys /usr/share/keyrings/xanmod-archive-keyring.gpg >/dev/null 2>&1; then
                    key_ok=1; break
                fi
            fi
            log "XanMod key download failed (try $try/3), retrying"
            sleep 2
        done
        if [ $key_ok = 0 ]; then
            # dl.xanmod.org unreachable on some networks: use embedded public key
            log "key download blocked, using embedded XanMod public key"
            base64 -d > /usr/share/keyrings/xanmod-archive-keyring.gpg <<'KEYEOF'
mQENBFhxW04BCAC61HuxBVf1XJiQjXu/DSAtVcnuK38geDoDjcqFtHskFy32NgJGX118EFNym6no
F+oibaSftI9yjHthWvMnYZ/+DPwd7YZhbAjBvxMIQCsP6cFVxrgcVV8g+uh4TCfbpalDBFoncRhQ
CgkmDN9Vd4kIWRh6BHJuzpKB/h2KxUHZVEKgWlK2dR1xUtbrc+kp8gLwPbxTgC3tZ4x2uMMMlnby
CMSRa5oJ/AvoW4W1XphKL9ivsFHMPSQkUBDvgv2RPw+0XBxPy8SYE0r0onx0ZIpjJRTODt3bSV6/
0owwlpNogV9bT8HYkl3+w3mTwax6S1akHZuJtLkZS0uUBz1BHt5bABEBAAG0IVhhbk1vZCBLZXJu
ZWwgPGtlcm5lbEB4YW5tb2Qub3JnPokBNwQTAQgAIQUCWHFbTgIbAwULCQgHAgYVCAkKCwIEFgID
AQIeAQIXgAAKCRCG99Ce5zTmIwTmB/9/S4rmwU6efDgEaBDwBDbOfLBAP2+kDpabjG4K+V4NSvDq
lPN49KrI7C21jHghAa2VuTPbSZVQ9ziUd5DjX9OuXov8CYVG+rrlG1UadHS8SBpgw0gNylEvo9/U
6u0hl8mrbVOlpzu+eE+e4cMTHax2y580fC2xmnM8wKgyRFEyVc6ilWU+UNTAeUFlg0YfU3cV1Ut4
DzVFfamtNYg0p7Q/9MSyVgFpt5C2U5prk4wi++51OgrtaNhMrUhzYXLINWVF6IrXhQ+mkI/FWXUZ
0oyVo55v+dQzuds/gos90q+tKyE514pYAmwQSftSjf+RmHOMpPQyMZZKSywrz4vlfveDuQENBFhx
W04BCACs5bXq73MDb2+AsvNL2XkkbnzmE4K3k0gejB9OxrO+puAZn3wWyYIkb0Op8qVUh+/FIiW/
uFfmdFD8BypC3YkCNfg6e74f5TT3qQciccpMGy62teo3jfhTT8E1OL1i76ALq7eNbByJKiKLBrTU
DM6BDIeRZBWXQMase4+aqUAP47Kd/ByPsmCh/pzb6yPdDPKwkspELssdPXYI7enddjQsCPoBko0j
8CTPgKqMTeCuKMXCtD2gtRBNeoVj4cbjZoZvBh8oJktzbYA8FX8eKdxIXhSP9MoVOPSWhxIQdwzk
zUPK+0vUV8jANBTnGOkrRJPOHGPJWFWnTUGrzvcwi7czABEBAAGJAR8EGAEIAAkFAlhxW04CGwwA
CgkQhvfQnuc05iMIswgAmzSpCHFGKdkFLdC673FidJcL8adKFTO5Mpyholc5N8vGROJbpso+Dpss
F14NKoBfBWqPRgHxYzHakxHiNf0R2+EEwXH3rblzpx3PXzB0OgNeT9T0UStrGgc9nZ8nZVURHZZ2
z5zakEWS+rB2TiSxz3YArR3wiTHQW49G09uZvfp65Mim2w+eUxbQ689eT0DlDI1d2eDP/j5lrv1e
lsg3kBE2Awzdvi8DdGUpMFrSsYJwWS85uZrwbeAs/nPO62wNIvAbbRsWnDg3AV3vc02eRvy52tTB
Y1W/67N02M4AxgPdukDDFZMifwa03yTHD/a57O4dFOnzsEVojBnbzQ7W7w==
KEYEOF
            gpg --show-keys /usr/share/keyrings/xanmod-archive-keyring.gpg >/dev/null 2>&1 \
                || die "embedded XanMod key invalid"
        fi
        echo "deb [signed-by=/usr/share/keyrings/xanmod-archive-keyring.gpg] http://deb.xanmod.org $codename main" \
            > /etc/apt/sources.list.d/xanmod-release.list
    fi
    apt-get update -qq || die "apt update failed"

    local pkg="linux-xanmod-lts-$level"
    local candidate
    candidate=$(apt-cache policy "$pkg" | awk '/Candidate:/{print $2}')
    [ -n "$candidate" ] && [ "$candidate" != "(none)" ] || die "no candidate for $pkg"
    log "installing $pkg ($candidate)"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" >/dev/null \
        || die "kernel install failed"

    local kver
    # pick the LTS kernel just installed, NOT the highest xanmod in /boot
    # (an EDGE kernel may also be present and sort higher)
    local cand_base=${candidate%-*}
    kver=$(ls /boot/vmlinuz-${cand_base%%-xanmod*}-*-xanmod* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)
    [ -n "$kver" ] || kver=$(ls /boot/vmlinuz-*xanmod* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)
    [ -n "$kver" ] || die "xanmod kernel image not found in /boot"
    log "target kernel: $kver"
    echo "$kver" > "$STATE_DIR/kernel"

    ensure_toolchain
    [ -d "/lib/modules/$kver/build" ] || die "headers missing for $kver"

    build_bbrx_module "$kver" "$LOSS_THRESH_PCT"

    # persistence: boot tune script (fq smoothing sized to this link + bbrx)
    cat > "$TUNE_SCRIPT" <<EOS
#!/bin/bash
# bbrx boot tune (generated by bbrx.sh): load module, select bbrx, smooth fq
modprobe tcp_bbrx 2>/dev/null
sysctl -w net.ipv4.tcp_congestion_control=bbrx >/dev/null 2>&1
IF=\$(ip -o -4 route show default 2>/dev/null | head -1 | awk '{for(i=1;i<NF;i++) if(\$i=="dev"){print \$(i+1); exit}}')
[ -n "\$IF" ] || IF=eth0
tc qdisc replace dev \$IF root fq limit 40960 flow_limit 8192 buckets 1024 quantum $quantum initial_quantum $quantum
# route tune with safety: keep original flags (onlink only if it was there),
# verify reachability after change, roll back to original on failure
tune_route() {
    local fam=\$1 probe=\$2 orig gw onlink=""
    orig=\$(ip \$fam route show default 2>/dev/null | head -1)
    [ -n "\$orig" ] || return 0
    gw=\$(echo "\$orig" | awk '{for(i=1;i<NF;i++) if(\$i=="via"){print \$(i+1); exit}}')
    [ -n "\$gw" ] || return 0
    case "\$orig" in *onlink*) onlink="onlink";; esac
    if ip \$fam route change default via \$gw dev \$IF \$onlink initcwnd 32 initrwnd 32 rto_min 300ms quickack 1 2>/dev/null; then
        if ! ip \$fam route get \$probe >/dev/null 2>&1; then
            ip \$fam route replace \$orig 2>/dev/null
            logger -t bbrx-tune "route change broke \$fam reachability, rolled back"
        fi
    fi
}
tune_route "" 1.1.1.1
tune_route "-6" 2606:4700:4700::1111
EOS
    chmod +x "$TUNE_SCRIPT"
    if [ ! -f /etc/systemd/system/muse-bbr-tune.service ]; then
        cat > /etc/systemd/system/muse-bbr-tune.service <<'EOS'
[Unit]
Description=bbrx boot tune
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/muse-bbr-tune.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOS
        systemctl daemon-reload
    fi
    systemctl enable muse-bbr-tune >/dev/null 2>&1

    local tcp_mem; tcp_mem=$(calc_tcp_mem "$ram_mb")
    cat > "$SYSCTL_FILE" <<EOS
# bbrx tune (generated by bbrx.sh for this machine)
net.core.default_qdisc = fq
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_ecn_fallback = 1
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_limit_output_bytes = 131072
net.ipv4.tcp_reordering = 10
net.core.rmem_max = $buf_bytes
net.core.wmem_max = $buf_bytes
net.ipv4.tcp_rmem = 4096 131072 $buf_bytes
net.ipv4.tcp_wmem = 4096 65536 $buf_bytes
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_mem = $tcp_mem
EOS

    ensure_kernel_hook
    # one-word panel command: bbrx
    local self; self=$(readlink -f "$0")
    if [ "$self" != /usr/local/sbin/bbrx.sh ]; then
        cp "$self" /usr/local/sbin/bbrx.sh && chmod +x /usr/local/sbin/bbrx.sh
    fi
    ln -sf /usr/local/sbin/bbrx.sh /usr/local/bin/bbrx
    log "panel command installed: bbrx"

    local grub_ok=1
    grub_set_default "$kver" || grub_ok=0
    log "installed: kernel $kver + bbrx module (loss_thresh ${LOSS_THRESH_PCT}%)"
    slim_cleanup "$kver"
    if [ "$(uname -r)" = "$kver" ]; then
        modprobe tcp_bbrx 2>/dev/null
        sysctl -w net.ipv4.tcp_congestion_control=bbrx
        "$TUNE_SCRIPT"
        log "already on target kernel, bbrx active now"
    elif [ $reboot = 1 ] && [ $grub_ok = 0 ]; then
        die "GRUB default not validated, refusing to reboot. Check boot menu manually, then reboot."
    elif [ $reboot = 1 ]; then
        log "rebooting into $kver ..."
        sync; reboot
    else
        log "reboot to activate: sudo reboot   (or rerun with --reboot)"
    fi
}

# ---------- uninstall ----------
cmd_uninstall() {
    need_root
    local reboot=0; [ "${1:-}" = "--reboot" ] && reboot=1
    log "removing bbrx module and persistence"
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1
    rmmod tcp_bbrx 2>/dev/null
    rm -f "$MODULES_LOAD"
    for d in /lib/modules/*/extra/tcp_bbrx.ko; do
        [ -e "$d" ] && rm -f "$d" && depmod -a "$(echo "$d" | cut -d/ -f4)"
    done
    systemctl disable muse-bbr-tune >/dev/null 2>&1
    rm -f /etc/systemd/system/muse-bbr-tune.service "$TUNE_SCRIPT" "$SYSCTL_FILE" /usr/local/bin/bbrx /etc/kernel/postinst.d/bbrx
    systemctl daemon-reload 2>/dev/null

    local stock; stock=$(stock_kernel)
    if [ -z "$stock" ]; then
        log "no stock kernel installed; keeping XanMod kernel, bbrx removed only"
        log "install one first: apt install linux-image-cloud-amd64 (debian) / linux-image-generic (ubuntu)"
        return
    fi
    mkdir -p "$STATE_DIR"
    grub_set_default "$stock"
    if uname -r | grep -q xanmod; then
        log "running XanMod now; reboot into stock $stock, then rerun uninstall to purge XanMod packages"
        if [ $reboot = 1 ]; then sync; reboot; fi
        return
    fi
    log "purging XanMod kernel packages"
    DEBIAN_FRONTEND=noninteractive apt-get purge -y 'linux-xanmod*' 'linux-image-*xanmod*' 'linux-headers-*xanmod*' >/dev/null 2>&1
    apt-get autoremove -y >/dev/null 2>&1
    update-grub >/dev/null 2>&1
    log "done: stock kernel $stock, cc=$(sysctl -n net.ipv4.tcp_congestion_control)"
}

cmd_status() {
    echo "bbrx.sh:   v$BBRX_VERSION"
    [ -f "$STATE_DIR/loss_thresh" ] && echo "loss_thresh: $(cat "$STATE_DIR/loss_thresh")%"
    echo "kernel:    $(uname -r)"
    echo "cc:        $(sysctl -n net.ipv4.tcp_congestion_control) (available: $(sysctl -n net.ipv4.tcp_available_congestion_control))"
    echo "cpu level: $(detect_cpu_level)  fq quantum: $(detect_quantum)  bw: $(detect_bw_mbps)Mbps  buf: $(detect_buf_mb)MB  ram: $(detect_ram_mb)MB"
    lsmod | grep -q tcp_bbrx && echo "module:    tcp_bbrx loaded" || echo "module:    tcp_bbrx not loaded"
    [ -f "$STATE_DIR/kernel" ] && echo "target:    $(cat "$STATE_DIR/kernel")"
    echo "stock:     $(stock_kernel || echo none)"
    tc qdisc show dev "$(detect_iface)" 2>/dev/null | head -1
}




# ---------- slim: keep install footprint small ----------
# Toolchain (clang/lld/llvm ~600MB) is only needed to compile the module.
# If WE installed it, remove it after building; thresh/hook reinstall on
# demand. A pre-existing toolchain is never touched.
ensure_toolchain() {
    if command -v clang >/dev/null && command -v ld.lld >/dev/null \
        && command -v make >/dev/null && command -v curl >/dev/null \
        && command -v python3 >/dev/null; then return 0; fi
    log "installing build toolchain (make/clang/lld/llvm/curl/python3)"
    mkdir -p "$STATE_DIR"
    DEBIAN_FRONTEND=noninteractive apt-get install -y make clang lld llvm curl python3 libelf-dev >/dev/null \
        || die "toolchain install failed"
    touch "$STATE_DIR/toolchain_installed_by_bbrx"
}

slim_cleanup() {  # <keep_kver> : apt cache, journal cap, old xanmod, toolchain
    local keep=${1:-$(uname -r)} running; running=$(uname -r)
    apt-get clean 2>/dev/null
    mkdir -p /etc/systemd/journald.conf.d
    printf '[Journal]\nSystemMaxUse=200M\n' > /etc/systemd/journald.conf.d/bbrx.conf
    journalctl --vacuum-size=200M >/dev/null 2>&1
    local p v
    for p in $(dpkg-query -W -f='${Package}\n' 'linux-image-*xanmod*' 'linux-headers-*xanmod*' 2>/dev/null); do
        v=${p#linux-image-}; v=${v#linux-headers-}
        [ "$v" = "$keep" ] || [ "$v" = "$running" ] && continue
        log "slim: removing old kernel package $p"
        DEBIAN_FRONTEND=noninteractive apt-get purge -y "$p" >/dev/null 2>&1
        rm -rf "/lib/modules/$v" 2>/dev/null
    done
    if [ -f "$STATE_DIR/toolchain_installed_by_bbrx" ]; then
        log "slim: removing build toolchain (reinstalled on demand)"
        DEBIAN_FRONTEND=noninteractive apt-get purge -y clang lld llvm libelf-dev >/dev/null 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >/dev/null 2>&1
        rm -f "$STATE_DIR/toolchain_installed_by_bbrx"
        apt-get clean 2>/dev/null
    fi
    log "slim: done, disk: $(df -h / | awk 'NR==2{print $3" used, "$4" free ("$5")"}')"
}

cmd_slim() {
    need_root
    local keep; keep=$(cat "$STATE_DIR/kernel" 2>/dev/null || uname -r)
    # explicit slim: also drop toolchain left by pre-v1.11 installs
    mkdir -p "$STATE_DIR"; touch "$STATE_DIR/toolchain_installed_by_bbrx"
    slim_cleanup "$keep"
}

# ---------- set loss threshold (rebuild module) ----------
cmd_thresh() {
    need_root
    local cur="(unknown)"; [ -f "$STATE_DIR/loss_thresh" ] && cur=$(cat "$STATE_DIR/loss_thresh")
    local pct=${1:-}
    if [ -z "$pct" ]; then
        echo "当前丢包阈值: ${cur}% (原版 BBRv3 = 2%, bbrx 默认 = 60%)"
        read -rp "输入新阈值 (2-90 的整数, 回车取消): " pct
        [ -n "$pct" ] || { log "cancelled"; return; }
    fi
    case "$pct" in (*[!0-9]*|'') die "必须是数字";; esac
    [ "$pct" -ge 2 ] && [ "$pct" -le 90 ] || die "范围 2-90"
    local kver; kver=$(uname -r)
    case "$kver" in *xanmod*) ;; *) die "当前不是 XanMod 内核, 先安装再改阈值";; esac
    [ -d "/lib/modules/$kver/build" ] || die "headers missing for $kver"
    ensure_kernel_hook
    ensure_toolchain
    log "rebuilding bbrx with loss_thresh=${pct}%"
    build_bbrx_module "$kver" "$pct"
    # reload module live: switch away, unload, load new, switch back
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null
    rmmod tcp_bbrx 2>/dev/null
    modprobe tcp_bbrx || die "modprobe failed"
    sysctl -w net.ipv4.tcp_congestion_control=bbrx >/dev/null
    slim_cleanup "$kver"
    log "done: loss_thresh=${pct}% active now, persists across reboot"
}


# ---------- auto-rebuild on kernel upgrade ----------
# apt runs /etc/kernel/postinst.d/* with $1 = new kernel version.
# Rebuild bbrx for the new XanMod kernel and point GRUB at it, so an
# apt upgrade never silently drops back to stock bbr. Never fail apt.
ensure_kernel_hook() {
    cat > /etc/kernel/postinst.d/bbrx <<'EOS'
#!/bin/bash
[ -x /usr/local/sbin/bbrx.sh ] && /usr/local/sbin/bbrx.sh kernel-hook "$1" >>/var/log/bbrx-hook.log 2>&1
exit 0
EOS
    chmod +x /etc/kernel/postinst.d/bbrx
}

cmd_kernel_hook() {
    local kver=${1:-}
    case "$kver" in *xanmod*) ;; *) return 0;; esac
    [ -d "/lib/modules/$kver/build" ] || { log "hook: headers missing for $kver, skip"; return 0; }
    local pct=60; [ -f "$STATE_DIR/loss_thresh" ] && pct=$(cat "$STATE_DIR/loss_thresh")
    log "hook: rebuilding bbrx for new kernel $kver (loss_thresh=${pct}%)"
    ensure_toolchain || { log "hook: toolchain install failed, skip"; return 0; }
    build_bbrx_module "$kver" "$pct" || { log "hook: build failed for $kver"; return 0; }
    echo "$kver" > "$STATE_DIR/kernel"
    grub_set_default "$kver"
    log "hook: bbrx ready for $kver, GRUB default updated"
}

# ---------- self update ----------
cmd_update() {
    need_root
    local ts; ts=$(date +%s)
    local urls="https://raw.githubusercontent.com/emmaforge/bbrx/main/bbrx.sh?$ts https://cdn.jsdelivr.net/gh/emmaforge/bbrx@main/bbrx.sh?$ts"
    local tmp best="" bestver="" url ver
    tmp=$(mktemp)
    log "downloading latest bbrx.sh (current v$BBRX_VERSION)"
    # try every channel: a cached stale copy must not win just by succeeding
    for url in $urls; do
        if { command -v wget >/dev/null && wget -q --no-cache -O "$tmp" "$url"; } \
            || { command -v curl >/dev/null && curl -fsSL -H 'Cache-Control: no-cache' "$url" -o "$tmp"; }; then
            ver=$(grep -m1 BBRX_VERSION "$tmp" 2>/dev/null | cut -d'"' -f2)
            [ -n "$ver" ] || continue
            log "channel $(echo "$url" | cut -d/ -f3): v$ver"
            if [ -z "$bestver" ] || [ "$(printf '%s\n%s\n' "$bestver" "$ver" | sort -V | tail -1)" = "$ver" ]; then
                bestver=$ver; cp "$tmp" "$tmp.best"
            fi
        fi
    done
    rm -f "$tmp"
    [ -n "$bestver" ] || die "download failed (GitHub raw and jsdelivr both unreachable)"
    if [ "$bestver" = "$BBRX_VERSION" ]; then
        rm -f "$tmp.best"
        log "already latest: v$BBRX_VERSION (both channels agree)"
        return 0
    fi
    cp "$tmp.best" /usr/local/sbin/bbrx.sh && chmod +x /usr/local/sbin/bbrx.sh
    ln -sf /usr/local/sbin/bbrx.sh /usr/local/bin/bbrx
    rm -f "$tmp.best"
    ensure_kernel_hook
    log "updated: v$BBRX_VERSION -> v$bestver"
}

# ---------- interactive panel ----------
cmd_panel() {
    local C='\033[36m' G='\033[32m' Y='\033[33m' R='\033[31m' B='\033[1m' N='\033[0m'
    while true; do
        clear 2>/dev/null
        local cc mod
        cc=$(sysctl -n net.ipv4.tcp_congestion_control)
        lsmod | grep -q tcp_bbrx && mod="${G}已加载${N}" || mod="${R}未加载${N}"
        echo -e "${C}╔══════════════════════════════════════════════╗${N}"
        echo -e "${C}║${N}  ${B}bbrx 面板 v$BBRX_VERSION${N}  XanMod LTS BBRv3 硬冲版          ${C}║${N}"
        echo -e "${C}╠══════════════════════════════════════════════╣${N}"
        printf "${C}║${N}  内核: %-38s ${C}║${N}\n" "$(uname -r)"
        printf "${C}║${N}  算法: %-10s 模块: " "$cc"; echo -e "$mod                    ${C}║${N}"
        printf "${C}║${N}  机器: cpu=%-6s quantum=%-6s buf=%sMB      ${C}║${N}\n" \
            "$(detect_cpu_level)" "$(detect_quantum)" "$(detect_buf_mb)"
        local thresh_cur="未知"; [ -f "$STATE_DIR/loss_thresh" ] && thresh_cur="$(cat "$STATE_DIR/loss_thresh")%"
        printf "${C}║${N}  丢包阈值: %-34s ${C}║${N}\n" "$thresh_cur"
        printf "${C}║${N}  原版内核: %-34s ${C}║${N}\n" "$(stock_kernel || echo 无)"
        echo -e "${C}╠══════════════════════════════════════════════╣${N}"
        echo -e "${C}║${N}  ${G}1${N}) 安装/更新 LTS 内核 + 编译 bbrx          ${C}║${N}"
        echo -e "${C}║${N}  ${G}2${N}) 安装并立即重启生效                      ${C}║${N}"
        echo -e "${C}║${N}  ${Y}3${N}) 卸载 bbrx + 切回原版内核                ${C}║${N}"
        echo -e "${C}║${N}  ${Y}4${N}) 卸载并立即重启                          ${C}║${N}"
        echo -e "${C}║${N}  ${G}5${N}) 刷新状态                                ${C}║${N}"
        echo -e "${C}║${N}  ${G}6${N}) 切换算法 bbr <-> bbrx (临时)            ${C}║${N}"
        echo -e "${C}║${N}  ${G}7${N}) 更新脚本到 GitHub 最新版                ${C}║${N}"
        echo -e "${C}║${N}  ${G}8${N}) 修改丢包阈值 (手动填数字)               ${C}║${N}"
        echo -e "${C}║${N}  ${G}9${N}) 瘦身清理 (缓存/日志/旧内核/工具链)     ${C}║${N}"
        echo -e "${C}║${N}  ${R}0${N}) 退出                                    ${C}║${N}"
        echo -e "${C}╚══════════════════════════════════════════════╝${N}"
        local choice
        read -rp "请选择 [0-9]: " choice || break
        case "$choice" in
            1) cmd_install; read -rp "回车继续..." _ ;;
            2) read -rp "确认安装并重启? [y/N] " a; [ "$a" = y ] && cmd_install --reboot ;;
            3) read -rp "确认卸载? [y/N] " a; [ "$a" = y ] && cmd_uninstall; read -rp "回车继续..." _ ;;
            4) read -rp "确认卸载并重启? [y/N] " a; [ "$a" = y ] && cmd_uninstall --reboot ;;
            5) ;;
            6) need_root
               if [ "$cc" = bbrx ]; then sysctl -w net.ipv4.tcp_congestion_control=bbr
               else modprobe tcp_bbrx 2>/dev/null; sysctl -w net.ipv4.tcp_congestion_control=bbrx; fi
               read -rp "回车继续..." _ ;;
            8) cmd_thresh; read -rp "回车继续..." _ ;;
            9) cmd_slim; read -rp "回车继续..." _ ;;
            7) cmd_update; log "reloading panel"; exec /usr/local/sbin/bbrx.sh panel ;;
            0) break ;;
            *) echo "无效选择"; sleep 1 ;;
        esac
    done
}

case "${1:-panel}" in
    install)   shift; cmd_install "${1:-}" ;;
    uninstall) shift; cmd_uninstall "${1:-}" ;;
    status)    cmd_status ;;
    panel)     cmd_panel ;;
    update)    cmd_update ;;
    thresh)    shift; cmd_thresh "${1:-}" ;;
    slim)      cmd_slim ;;
    kernel-hook) shift; cmd_kernel_hook "${1:-}" ;;
    *) echo "usage: $0 [panel] | install [--reboot] | uninstall [--reboot] | status | update | thresh [2-90] | slim"; exit 1 ;;
esac
