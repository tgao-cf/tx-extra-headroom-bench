#!/bin/bash
# bench.sh: native XDP on veth with a kmalloced head, on one machine. The kernel runs net-next $BASE plus the
# tx_extra_headroom v4 series (txhr-v4.patch), so a locally generated skb has XDP_PACKET_HEADROOM when the veth peer has
# XDP. Two veth.ko from the same tree, swapped in the same boot:
#   v4:     drivers/net/veth.c of the v4 tree. It copies a kmalloced head before every XDP program run.
#   series: the same file plus veth-xdp-kmalloc-head-rfc-v1.patch. It copies only for XDP_TX and XDP_REDIRECT.
# UDP from a host socket -> vethB0 -> vethB1 (native XDP, netns hrB): XDP_PASS to netserver, or XDP_DROP.
# Run as root, in tmux:
#   ./bench.sh build                       # kernel, both veth.ko, bpftool, turbostat, BPF objects; then reboot
#   ./bench.sh run 2>&1 | tee run.log      # tuning, count runs, then the rounds
# Env: ROUNDS=5 DUR=15 CS=2 CR=4 MSGS="64 1400" T=<kernel tree> O=<results dir> VARIANTS= TESTS=
export LC_ALL=C
D=$(cd "$(dirname "$0")" && pwd) U=${SUDO_USER:-$USER}; H=$(getent passwd $U | cut -d: -f6)
BASE=b297340771f71d758b5106dddfdcf7e19a21e6a0 NETNEXT=https://git.kernel.org/pub/scm/linux/kernel/git/netdev/net-next.git
T=${T:-$H/net-next-txhr4} M=$D/mods O=${O:-$D/results/$(hostname -s)-$(date +%m%d)}
ROUNDS=${ROUNDS:-5} DUR=${DUR:-15} CS=${CS:-2} CR=${CR:-4}   # CS: netperf and vethB1's NAPI, CR: netserver in hrB
VARIANTS=${VARIANTS:-"v4 series"} TESTS=${TESTS:-"pass drop"} MSGS=${MSGS:-"64 1400"}
BPFTOOL=$T/tools/bpf/bpftool/bpftool TURBOSTAT=$T/tools/power/x86/turbostat/turbostat
PORT=9999   # the UDP port that xdp_native.bpf.c drops

log() { echo "$(date +%T) $*"; }
die() { log "FATAL: $*"; exit 2; }
[ $EUID -eq 0 ] || die "run as root"
G() { runuser -u $U -- git -c user.name=bench -c user.email=bench@localhost -C $T "$@"; }

build() {
  apt-get update -q && apt-get install -yq git build-essential bc bison flex libssl-dev libelf-dev libdw-dev dwarves zstd \
    clang llvm libbpf-dev libcap-dev netperf bpftrace sysstat jq ethtool || die "apt"
  if [ ! -d $T ]; then runuser -u $U -- git init -q $T && G fetch -q --depth 1 $NETNEXT $BASE && G checkout -q --detach FETCH_HEAD &&
    G am -q $D/txhr-v4.patch || die "fetch $BASE and git am of v4"; fi
  cd $T || die "cd $T"; [ "$(git rev-parse HEAD~13)" = $BASE ] || die "$T is not $BASE plus the 13 patches of v4"
  mkdir -p $O; { echo "$BASE net-next base"; git log --format='%H %s' $BASE..HEAD; } | tee $O/kernel.txt
  # the distro config cut to the loaded modules; veth stays a module
  modprobe veth; cp /boot/config-$(uname -r) .config; make olddefconfig
  yes '' | make localmodconfig > /dev/null; scripts/config --set-str SYSTEM_TRUSTED_KEYS '' --set-str SYSTEM_REVOCATION_KEYS '' \
    --set-str LOCALVERSION -txhr4; make olddefconfig
  for c in VETH=m NET_XGRESS=y DEBUG_INFO_BTF=y; do grep -qx CONFIG_$c .config || die "CONFIG_$c"; done
  make -j$(nproc) > $O/kernel-build.log 2>&1 || die "make, see $O/kernel-build.log"
  make modules_install install > /dev/null || die "install"
  make -C tools/bpf/bpftool -j$(nproc) > /dev/null 2>&1 || die "bpftool"
  make -C tools/power/x86/turbostat > /dev/null 2>&1 || die "turbostat"
  # series = v4 + the RFC via git am; both veth.ko are built out of tree against this tree
  for v in v4 series; do mkdir -p $M/$v; echo 'obj-m := veth.o' > $M/$v/Makefile; done
  cp drivers/net/veth.c $M/v4/veth.c
  G am -q $D/veth-xdp-kmalloc-head-rfc-v1.patch || die "git am of the RFC"
  git log --format='%H %s' -3 | tee -a $O/kernel.txt
  cp drivers/net/veth.c $M/series/veth.c; diff -u $M/v4/veth.c $M/series/veth.c > $O/veth-series.diff
  for v in v4 series; do make -C $T M=$M/$v modules > /dev/null || die "veth.ko $v"
    [ -f certs/signing_key.pem ] && scripts/sign-file sha512 certs/signing_key.pem certs/signing_key.x509 $M/$v/veth.ko; done
  for f in tools/testing/selftests/bpf/progs/xdp_dummy.c tools/testing/selftests/net/lib/xdp_native.bpf.c; do
    clang -O2 -g -target bpf -I/usr/include/$(uname -m)-linux-gnu -c $f -o $D/$(basename $f .c).o || die "clang $f"; done
  mv $D/xdp_native.bpf.o $D/xdp_native.o
  log "built $(make -s kernelrelease); add workqueue.power_efficient=0 to the kernel command line, reboot into it, then run"; }

[ "$1" = build ] && { build; exit; }
[ "$1" = run ] || die "usage: $0 build|run"

R=$O/bench-results.tsv L=$O/logs
res() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$(uname -r)" "$6" >> $R; log "RESULT $*"; }
state() { echo "== $(hostname) $(date -Is)"; uname -r; cat /proc/cmdline
  lscpu | grep -E '^(Model name|CPU\(s\)|On-line|Thread|Socket|NUMA node)'
  echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) driver: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver) no_turbo: $(cat /sys/devices/system/cpu/intel_pstate/no_turbo)"
  echo "energy_perf_bias: $(cat /sys/devices/system/cpu/cpu0/power/energy_perf_bias) MHz: $(grep -m1 MHz /proc/cpuinfo | cut -d: -f2)"
  for i in /sys/devices/system/cpu/cpu0/cpuidle/state*; do echo "idle $(cat $i/name) disable=$(cat $i/disable)"; done
  echo "uncore kHz: $(cat /sys/devices/system/cpu/intel_uncore_frequency/package_*/{min,max}_freq_khz | tr '\n' ' ')wq power_efficient: $(cat /sys/module/workqueue/parameters/power_efficient)"
  echo "smt: $(cat /sys/devices/system/cpu/smt/control) irqbalance: $(systemctl is-active irqbalance)"
  sysctl net.core.default_qdisc net.core.netdev_budget net.core.netdev_max_backlog net.core.rmem_default net.core.wmem_default \
    net.core.bpf_jit_enable net.core.busy_poll; }

# preflight, before the trap: an abort here changes nothing
for t in netperf netserver mpstat jq bpftrace taskset $BPFTOOL $TURBOSTAT; do command -v $t > /dev/null || die "missing $t"; done
for v in $VARIANTS; do [ -f $M/$v/veth.ko ] || die "no $M/$v/veth.ko, run build"; done
for f in xdp_dummy xdp_native; do [ -f $D/$f.o ] || die "no $f.o"; done
case $(uname -r) in *-txhr4*) ;; *) die "running $(uname -r), not the -txhr4 kernel";; esac
[ -z "$(ip netns list)" ] || die "netns exist: $(ip netns list | tr '\n' ' ')"
[ -z "$(ip -br link show type veth)" ] || die "veth devices exist"
mkdir -p $L; [ -s $O/kernel.txt ] || { echo "$BASE net-next base"; git -C $T log --format='%H %s' $BASE..HEAD; } > $O/kernel.txt

down() { ip netns pids hrB 2>/dev/null | xargs -r kill 2>/dev/null; sleep 0.3; ip netns pids hrB 2>/dev/null | xargs -r kill -9 2>/dev/null
  ip netns del hrB 2>/dev/null; }
restore() { log "restore"; down; rmmod veth 2>/dev/null; modprobe veth
  dmesg | tail -n +$((DM0 + 1)) > $L/dmesg-$(date +%H%M).txt; log EXIT; }
DM0=$(dmesg | wc -l); trap restore EXIT; trap 'exit 130' INT TERM HUP; trap '' PIPE

# SMT off, performance governor and energy bias, turbo off, idle states deeper than C1 off (C1E included), uncore at its
# maximum; until reboot. workqueue.power_efficient=0 is on the kernel command line. The BIOS owns ASPM.
[ "$(cat /sys/devices/system/cpu/smt/control)" = off ] || echo off > /sys/devices/system/cpu/smt/control
echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo
for c in /sys/devices/system/cpu/cpu[0-9]*; do [ "$(cat $c/online 2>/dev/null)" = 0 ] && continue  # SMT siblings, now offline
  echo performance > $c/cpufreq/scaling_governor
  echo 0 > $c/power/energy_perf_bias; for i in $c/cpuidle/state[2-9]*; do echo 1 > $i/disable; done; done
for u in /sys/devices/system/cpu/intel_uncore_frequency/package_*; do cat $u/initial_max_freq_khz > $u/min_freq_khz; done
systemctl stop irqbalance 2>/dev/null
sleep 3; state > $O/env-$(uname -r).txt 2>&1
[ -s $R ] || printf 'test\tvariant\tround\tmetric\tvalue\tkernel\textra\n' > $R
echo "# $(date -Is) $(uname -r) VARIANTS=$VARIANTS TESTS=$TESTS MSGS=$MSGS ROUNDS=$ROUNDS DUR=$DUR CS=$CS CR=$CR" >> $R
log "start: $(uname -r), variants $VARIANTS, tests $TESTS, sizes $MSGS, results $R"

# up <pass|drop>: vethB0 (host) / vethB1 (hrB) with native XDP on vethB1, netserver in hrB on CPU $CR. No IPv6 on
# either end, so no timer sends packets from another CPU.
up() { down; ip netns add hrB; ip netns exec hrB sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1
  ip -n hrB link set lo up; ip link add vethB0 type veth peer name vethB1 netns hrB; sysctl -qw net.ipv6.conf.vethB0.disable_ipv6=1
  ip addr add 10.77.2.1/24 dev vethB0; ip -n hrB addr add 10.77.2.2/24 dev vethB1; ip link set vethB0 up; ip -n hrB link set vethB1 up
  if [ $1 = pass ]; then ip -n hrB link set dev vethB1 xdpdrv obj $D/xdp_dummy.o sec xdp program xdp_dummy_prog || die "xdp_dummy"
  else ip -n hrB link set dev vethB1 xdpdrv obj $D/xdp_native.o sec xdp program xdp_prog || die "xdp_native"
    ip netns exec hrB $BPFTOOL map update name map_xdp_setup key 0 0 0 0 value 1 0 0 0 &&
      ip netns exec hrB $BPFTOOL map update name map_xdp_setup key 1 0 0 0 value $((PORT & 255)) $((PORT >> 8)) 0 0 || die "xdp_native setup"; fi
  ping -c1 -W1 10.77.2.2 > /dev/null || die "topology"
  ip netns exec hrB taskset -c $CR netserver -4 > /dev/null 2>&1 || die "netserver"
  [ -n "$BTF" ] && { bpftrace -q $D/bench.bt > $BTF 2>&1 & BT=$!; sleep 8; }; }
swap() { down; local i; for i in $(seq 30); do lsmod | grep -q '^veth ' || break; rmmod veth 2>/dev/null && break; sleep 1; done
  lsmod | grep -q '^veth ' && die "rmmod veth"
  insmod $M/$1/veth.ko || die "insmod $1"
  [ "$(cat /sys/module/veth/srcversion)" = "$(modinfo -F srcversion $M/$1/veth.ko)" ] || die "srcversion $1"; log "veth = $1"; }
# counters "t vethB0(rx tx txdrop) vethB1(rx rxdrop)": vethB0 fields 2-4, vethB1 5-6
snap() { echo "$(date +%s.%N) $(ip -j -s link show dev vethB0 | jq -r '.[0].stats64|"\(.rx.packets) \(.tx.packets) \(.tx.dropped)"') $(ip -n hrB -j -s link show dev vethB1 | jq -r '.[0].stats64|"\(.rx.packets) \(.rx.dropped)"')"; }
delta() { awk -v a="$1" -v b="$2" 'BEGIN{split(a,x," "); split(b,y," "); split("vethB0_rx vethB0_tx vethB0_txdrop vethB1_rx vethB1_rxdrop",n," ")
  printf "dt=%.2f", y[1]-x[1]; for (i = 2; i <= 6; i++) printf " %s=%d", n[i-1], y[i]-x[i] }'; }
rate() { awk -v a="$1" -v b="$2" -v k=$3 'BEGIN{split(a,x," "); split(b,y," "); printf "%.0f", (y[k]-x[k])/(y[1]-x[1])}'; }
# turbostat over $1 s: Busy% and Bzy_MHz of CPUs $CS and $CR, from APERF/MPERF
ts() { $TURBOSTAT --quiet --cpu $CS,$CR --show CPU,Busy%,Bzy_MHz --interval $1 --num_iterations 1 > $2 2>&1 & }
tsget() { local i; for i in $(seq 50); do [ -s $1 ] && grep -qE "^ *$CR[[:space:]]" $1 && break; sleep 0.2; done
  awk -v a=$CS -v b=$CR '$1==a || $1==b {printf " cpu%s_busy=%s cpu%s_mhz=%s", $1, $2, $1, $3}' $1; }

# udp <test> <log> <msg>: netperf UDP_STREAM of <msg>-byte datagrams to port $PORT on CPU $CS (vethB1's NAPI runs there
# too: veth_xmit() schedules it on the sending CPU). The rate is vethB1's rx counter over $DUR after 2 s (XDP_DROP: vethB0's
# tx counter). XDP_DROP leaves netserver without data, so netperf may wait for its report: stop it after the window.
udp() { local t=$1 lg=$2 m=$3 k=5 p a b c; [ $t = drop ] && k=3
  timeout -s INT $((DUR + 10)) taskset -c $CS netperf -4 -H 10.77.2.2 -t UDP_STREAM -l $((DUR + 4)) -P 0 -- -m $m -P ,$PORT \
    > $lg.netperf 2>&1 & p=$!
  if [ -n "$CNT" ]; then wait $p; return; fi
  sleep 2; a=$(snap); ts $DUR $lg.turbostat; sleep $DUR; b=$(snap); c=$(tsget $lg.turbostat); wait $p
  res $t-$m $v $r pps $(rate "$a" "$b" $k) "$c $(delta "$a" "$b")"; }
run_test() { local t=$1 m=$2; up $t; udp $t $3 $m; }

# count runs: bpftrace on, 3 s of traffic, no result line
for v in $VARIANTS; do swap $v
  for t in $TESTS; do for m in $MSGS; do log "count $v $t $m"; BTF=$L/count-$t-$m-$v.bt
    CNT=1 DUR=3 run_test $t $m $L/count-$t-$m-$v; kill -INT $BT; wait $BT; BTF=; done; done
done
# rounds: every variant per round, order rotated every round; fresh topology per test
set -- $VARIANTS; NV=$#
for r in $(seq $ROUNDS); do
  order=$(for i in $(seq 0 $((NV - 1))); do echo $VARIANTS | cut -d' ' -f$(( (i + r - 1) % NV + 1 )); done)
  for v in $order; do swap $v
    for t in $TESTS; do for m in $MSGS; do log "round $r $v $t $m"; run_test $t $m $L/$t-$m-$v-r$r; done; done
  done
done
log "DONE: $(grep -vc -e '^#' -e '^test' $R) result lines in $R"
