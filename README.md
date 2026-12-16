# Native XDP on veth with a kmalloced head

> [!TIP]
> This branch measures the veth follow-up to the tx_extra_headroom series. The benchmarks of the tx_extra_headroom
> series are on the [`main` branch](https://github.com/tgao-cf/tx-extra-headroom-bench/tree/main) (v2) and the
> [`v1` branch](https://github.com/tgao-cf/tx-extra-headroom-bench/tree/v1).

Native XDP on veth copies every locally generated skb into the page_pool before the program runs.
`veth_convert_skb_to_xdp_buff()` copies when `skb_head_is_locked()` is true, and a locally generated skb has a
kmalloced head. The RFC in `veth-xdp-kmalloc-head-rfc-v1.patch` copies a kmalloced head only for XDP_TX and
XDP_REDIRECT, after the program. This benchmark measures what XDP_PASS and XDP_DROP gain.

The gain needs the tx_extra_headroom series (`txhr-v4.patch`). Without it, a locally generated skb has less than
`XDP_PACKET_HEADROOM` of headroom, and veth copies it for the headroom anyway.

## Setup

```
netperf (host netns, CPU 2) -> vethB0 --veth-- vethB1 (native XDP) -> netserver (netns hrB, CPU 4)
```

- One machine. Nothing goes on the wire.
- One kernel: net-next b297340771f7 plus the 13 patches of tx_extra_headroom v4. When vethB1 has XDP, vethB0's
  locally generated skbs get `XDP_PACKET_HEADROOM`.
- Two `veth.ko`, built out of tree from the same tree and swapped in the same boot:
  - `v4`: `drivers/net/veth.c` of the v4 tree. It copies a kmalloced head before every program run.
  - `series`: the same file after `git am` of the RFC. It does not copy for XDP_PASS and XDP_DROP.
- A comparison of two kernels is not used. On the xl170, the code layout alone moved the rate of the same kernel by up
  to 13% between builds (see the `main` branch).
- Two programs on vethB1, in native mode:
  - `pass`: `xdp_dummy` from the bpf selftests. It returns XDP_PASS, and netserver receives the datagrams.
  - `drop`: `xdp_native.bpf.c` from the net selftests, in drop mode for port 9999.
- netperf `UDP_STREAM` sends 64-byte and 1400-byte datagrams to port 9999. veth_xmit() schedules vethB1's NAPI on the
  sending CPU, so netperf and the XDP program share CPU 2. The count runs check this with the `napi_poll` tracepoint.
- The rate is the rx counter of vethB1 over 15 s, and for `drop` the tx counter of vethB0. turbostat reads Busy% and
  the clock of CPUs 2 and 4 from APERF/MPERF over the same 15 s.
- Each round runs both variants, in an order that alternates every round. 5 rounds.

## Results

The run on 2026-12-16 used a CloudLab xl170: Xeon E5-2640 v4, 10 cores with SMT off, 2.4 GHz with turbo off.
`table.py` makes the table (`results/table.txt`) from `results/2026-12-16/bench-results.tsv`. Each row is one program
and one datagram size. The rates are the median of 5 rounds, with the lowest and the highest round in parentheses.
The cycles per packet are those of CPU 2. CPU 2 runs netperf and the XDP program, and it is 100% busy in every run.

| Test | Datagram | v4 kpps | series kpps | Change | v4 cycles/pkt | series cycles/pkt | Change |
|---|---|---|---|---|---|---|---|
| XDP_PASS | 64 B | 239 (238-241) | 257 (249-259) | +7.8% | 10,063 | 9,331 | -7.3% |
| XDP_PASS | 1400 B | 226 (225-227) | 251 (244-257) | +11.2% | 10,632 | 9,558 | -10.1% |
| XDP_DROP | 64 B | 412 (410-415) | 448 (436-451) | +8.6% | 5,820 | 5,358 | -7.9% |
| XDP_DROP | 1400 B | 376 (361-378) | 427 (418-431) | +13.4% | 6,381 | 5,627 | -11.8% |

- The series removes 732 and 1,074 cycles per packet for XDP_PASS, and 462 and 754 for XDP_DROP, with 64-byte and
  1400-byte datagrams. A larger datagram means a larger copy, so the gain grows with the size.
- The count runs confirm the cause. With `v4`, `skb_pp_cow_data()` runs once for every packet on vethB1. With
  `series`, it runs 8 times in a run of more than 1.5 million packets, for the setup packets. Every packet reaches
  XDP with a kmalloced head and 272 bytes of headroom, and vethB1's NAPI runs on CPU 2.
- The lowest and highest rounds of the two variants do not overlap in any row.
- The run was started with `ROUNDS=10` (the header line of `bench-results.tsv`) and stopped after round 5.
- dmesg has no warnings (`results/2026-12-16/logs/dmesg-0913.txt`).

## Run

On the machine, as root, in tmux. Requirements: an x86 machine with Ubuntu 24.04 (the build uses its kernel config
and packages).

```
./bench.sh build    # fetches net-next, applies v4, builds the kernel, both veth.ko, bpftool, turbostat, BPF objects
reboot              # into the -txhr4 kernel, with workqueue.power_efficient=0 on the command line
O=$PWD/results/<date> ./bench.sh run 2>&1 | tee run.log
```

`bench.sh run` turns SMT off, turbo off, idle states deeper than C1 off (C1E included), sets the performance governor,
energy-performance bias 0 and the uncore clock at its maximum, and stops irqbalance. The settings last until the next
reboot. When it exits, it loads the in-tree veth again.

## Files

| File | Content |
|---|---|
| `bench.sh` | `build`: kernel, both `veth.ko`, bpftool, turbostat, BPF objects. `run`: tuning, count runs, then the rounds |
| `bench.bt` | bpftrace counters on vethB1: skbs by head type and headroom, copies, the CPU of the NAPI |
| `txhr-v4.patch` | The tx_extra_headroom v4 series |
| `veth-xdp-kmalloc-head-rfc-v1.patch` | The RFC. The results come from an earlier revision. Its `drivers/net/veth.c` differs only in comments. The RFC also changes one line of `skb_pp_cow_data()`, which gives the same truesize for the `XDP_PACKET_HEADROOM` that these tests use |
| `table.py` | The results table from `bench-results.tsv` |
| `results/<date>/` | `bench-results.tsv`, `run.log`, `logs/`, `env-*.txt`, `kernel.txt` (the tree: base, v4 and the RFC; the kernel binary has base and v4), `veth-series.diff` |
