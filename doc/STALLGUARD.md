# stallguard: a node that stood still must not go on

`ocf:heartbeat:stallguard`, new after 1.8.7. Status: tested in the lab (below), not in production.

## The problem

A machine can stand still for a while and not notice: an overcommitted host, a paused virtual machine, a long
live migration, a starved system. If that takes longer than the cluster waits, others take over. When the node
goes on, it still believes it is primary and still has the VIP. With `rep_mode=sync` it cannot confirm commits
(they wait for the standby), but it answers reads with outdated data, and clients that reach it hang on writes.

A real fence device (hypervisor, BMC) stops such a node. `fence_pgtwin` does not: it only states that nobody
answers.

## How it works

- nftables rules at the network devices let packets through only while a set element with a timeout exists: the
  permission to operate. A small real-time process renews it every `interval` seconds.
- After a stall the kernel finds the permission expired. The network is cut without any process having to act.
  An expired permission cannot be renewed (delete and add in one transaction; the delete fails).
- Ten times per second the process compares its own clock with one from outside: the clock of the host
  (`ptp_kvm`, on s390x the "s390 Physical Clock") or the hardware clock. While a VM is paused, its own clocks and the kernel timeout stand still too;
  only the outside clock shows the pause.
- After a stall of `timeout` or longer: cut the network, then `action`.

## Configuration

```bash
crm configure primitive stallguard stallguard params timeout=10 action=reset \
    op start timeout=20s interval=0 op stop timeout=20s interval=0 op monitor interval=5s timeout=20s
crm configure clone stallguard-clone stallguard meta interleave=true
crm configure order stallguard-before-postgres Mandatory: stallguard-clone postgres-clone
```

| Parameter | Default | Meaning |
|---|---|---|
| `timeout` | 10 | longest stall (s) after which the node may go on |
| `interval` | 1 | renewal interval (s), at most a third of `timeout` |
| `interfaces` | all physical | interfaces to cut |
| `action` | `reset` | `reset` (at once, sysrq) or `none` (stay cut off) |
| `clock_tolerance` | 2 | ignored difference between outside and own clock (s) |
| `clock_backward` | `warn` | outside clock went backward: `ignore`, `warn`, `act` |
| `clock_source` | `auto` | `ptp`, `rtc`, `auto` (ptp, otherwise rtc) or `none`; without a clock only `none` starts |

**`timeout` must be shorter than the time after which others take over without having stopped the node.**
`fence_pgtwin` reads `timeout` from the cluster configuration and confirms not before `timeout` + 2 s. With the
defaults its own checks take longer than that (14 s in the lab), so it costs nothing. With a long `timeout`,
raise Pacemaker's `fencing-timeout` as well.

**There is no orderly reboot.** It was tried (2026-12-27): the cut-off node keeps a running Pacemaker, which
misses the other node and fenced it 45 s after the resume, when that one had long been primary. A fence device
on a path that is not cut (SBD, BMC) would have reset the healthy node. The shutdown itself did not finish
within 60 s either. A reset has neither problem; PostgreSQL recovers from it like from a power cut.

**`action=none`** is for looking at the machine afterwards. Leave a maintenance interface out of `interfaces`;
it must not carry a corosync ring (the agent refuses that). After a stall Pacemaker and corosync are killed and
masked until the next boot, and the maintenance interface accepts only incoming ssh (port 22), so the node cannot
fence the others over it. PostgreSQL keeps running without network. Only a reboot brings the node back. Do not
combine it with SBD, which resets the node when corosync is gone.

The reason for a cut is in the journal (`journalctl -t stallguard`), in `/var/lib/stallguard/last`, and is
logged again at the next start.

## Limits

- **A wrong value in the configuration stops PostgreSQL**, on all nodes: the guard does not start, and
  PostgreSQL is ordered after it. No node is fenced for it. Change parameters with care.
- **A cut connection is not a stall.** Both nodes are awake and renew. What happens then is decided by
  fencing, see QUICKSTART "When no fence device can confirm".
- **Paused VM: up to about 0.1 s** passes until the process sees the pause.
- **A stall longer than `timeout` resets the node even if nobody took over.**
- **Hosts need synchronized clocks (NTP).** After a live migration a host that is ahead looks like a stall, and
  one that is behind hides that much of a stall. A forward step of the host's clock looks like a stall, too.
- Without an outside clock a pause of the VM is not seen. The agent then does not start, unless
  `clock_source=none` says that this is accepted.
- **s390x is not tested.** There is no `ptp_kvm` and no hardware clock; the agent uses "s390 Physical Clock"
  (`ptp_s390`). Check first that it goes on while the VM is paused ("s390 STCKE Clock" does not).
- Pod networks: traffic between nodes is cut with the physical interface. Not tested with Cilium, whose eBPF
  programs see incoming packets before nftables does.
- If the guard process dies, Pacemaker must restart it within `timeout`; otherwise the node is cut off, and
  reset by the next `start` or `stop`.
- A reset loses what was not yet written to disk, like a power cut.
- Needs python3, libnftables and netdev egress hooks (kernel 5.16 or newer).

Recommended with it: `meta multiple-active=stop_unexpected` on the VIPs. If a VIP is ever found on two nodes,
Pacemaker then stops only the wrong one instead of both. (Not tested here.)

## Lab results (2026-12-22)

PostgreSQL 17 pair, Pacemaker 3.0.3, token 3000, `fence_virsh` taken out so that only `fence_pgtwin` confirms.
Primary paused by the hypervisor, one insert every 0.1 s through the VIP, reads directly from both nodes. One
run each.

| | without | with stallguard, clock checked every 1 s | every 0.1 s (as released) |
|---|---|---|---|
| pause | 50 s | 45 s | 40 s |
| other node primary after | 26.9 s | 28.1 s | 25.7 s |
| woken node answers reads as primary | 0.5 to 2.6 s after the resume | 0.2 to 0.9 s | never |
| VIP on the survivor | about 4 s of errors after the resume | gone for about 30 s | not interrupted |
| woken node | demoted by Pacemaker | reset | reset |
| acknowledged rows missing | 0 of 174 | 0 of 75 | 0 of 165 |

The middle column shows why the check is that fast: in 0.9 s the node rejoined the membership with its VIP, and
its reset then made a second fence necessary before the VIP could start again.

Repeated on 2026-12-27 as a two-node cluster (quorum ignored), reads polled about every 0.05 s, 32 s pause,
`action=reset`, five runs: the woken node never answered as primary, 0 of 581 acknowledged rows were missing,
and it never fenced the survivor. With `fence_pgtwin` the other node was primary after 31 to 33 s, so about
when the paused node went on; longest gap between two writes 34 to 36 s.

Also tested on one node: 5 s pause (tolerated, logged), 14 s pause (reset), the same with the hardware clock
only (reset), guard process frozen (the kernel cut the network after 10 s without it), guard process killed
(noticed by the monitor), nftables table removed by somebody else (restored), `action=none` (cluster stack gone,
outgoing connections blocked, ssh in works, `start` and `stop` do not reopen it).

Not tested: a real live migration (needs a second host), bonds and bridges, bare metal.
