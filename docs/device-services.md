# Network sharing, cooling and audio

[Image builder](../README.md) · [Host requirements](../README.md#build-requirements-at-a-glance) · [Safe preview](../README.md#quick-start)

## Firewall-mark classifier — now in-tree

The uplink shaper needs `NET_CLS_FW`, the `tc filter … handle <fwmark> fw
classid` classifier that maps the skb mark nftables sets onto a qdisc class.

The production kernel is built from source with `CONFIG_NET_CLS_FW=y`
([`manifests/kernel/rk3588-edge.fragment`](../manifests/kernel/rk3588-edge.fragment),
pinned in `manifests/kernel/required-symbols.list`), so the classifier is
built into the kernel image — no module to load, no `modules-load.d` entry, no
vermagic to match.

It used to be an out-of-tree module. The prebuilt Armbian vendor kernel omitted
the symbol entirely, so the image carried `ceralive-cls-fw`, a separately built
ABI-matched `cls_fw.ko`. That package, its pins, its builder image and the whole
`kernel_extension_packages` mechanism are **retired**;
`tests/packaging-hygiene.bats` fails the build if any half reappears.

The vendor
kernel track itself is retired too, so there is no longer any kernel this
pipeline builds that lacks the classifier. History and the remaining
hardware-gated traffic check are in
[`docs/notes/sharing-kernel-capability.md`](notes/sharing-kernel-capability.md).

## Uplink Sharing — carrier, packages and network posture

The device can share its bonded internet with hotspot and LAN clients. CeraUI is
the decider: its backend renders a complete desired-state nftables ruleset to
`/run/ceralive/share.nft` and drives `tc` for the egress shaper. This repo ships
the parts that make those decisions land on a real board.

`ceralive-share.service` is the **carrier**: a `Type=oneshot` +
`RemainAfterExit=yes` unit whose two ordered `ExecStart=` lines validate the
ruleset (`nft -c -f`) and then apply it (`nft -f`). They are two lines rather than
one because systemd is not a shell — an `&&` between them would be passed to `nft`
as an argument.

`ExecReload=` repeats exactly those two steps, so an ordinary
reweight is delivered as `systemctl reload` and never as a restart, which would
run the teardown first and open a window with client traffic unsteered.
`ExecStop=` runs a committed teardown script that deletes only the
`inet ceralive_share` table, removes only our own `ip rule` band, drops only the
shaper's reserved root qdisc, and restores `ip_forward` **only from a value it
observed** — an unconditional zero there would cut every NetworkManager
shared-mode client off the internet the moment sharing stopped.

The unit is deliberately **not enabled** and carries no `[Install]` section: the
ruleset lives on tmpfs and is authored at runtime, so there is nothing to apply at
boot, and an `[Install]` section would be picked up by systemd's first-boot
`preset-all` on every freshly flashed board.

Two packages back it. `nftables` was already present for the LAN-ingest firewall
and now has a second, independent consumer using a separate table.
The Debian binary `conntrack` (source `conntrack-tools`) is required: a hard-DOWN uplink needs a
**mark-scoped** `conntrack -D` to release the flows pinned to it, and `nft`
removes rules, never conntrack state.

### Firewall and forwarding

NetworkManager is pinned to `firewall-backend=nftables` — not `none`, so NM's own
shared-mode NAT stays as a working floor beneath the per-uplink masquerade even
when the steering layer is degraded.

`ip_forward` is never baked into the image. It is toggled at runtime, only on
client-zone transitions. That is a deliberate posture: the image already runs a
loose reverse-path filter (`rp_filter = 2`) so multi-WAN modem return traffic is
not dropped, and loose RPF on a box that *can* forward is a different security
posture from loose RPF on one that never does — so forwarding stays off unless an
operator turns sharing on.

When Ethernet and Wi-Fi share a subnet, `60-ceralive-arp.conf` keeps Wi-Fi
from answering ARP for the wired address. Outgoing ARP requests prefer an
address on the sending interface. This keeps peers from associating the wired
dashboard address with the Wi-Fi MAC. The policy also covers late USB links.

### Verification limits

Which queueing disciplines and netfilter objects each kernel track actually
carries is measured, not assumed:
[`docs/notes/sharing-qdisc-matrix.md`](notes/sharing-qdisc-matrix.md). The
production `edge` fragment declares the whole closure — `sch_cake`, `sch_htb`,
`sch_fq_codel`, `sch_prio` and `NET_CLS_FW` — in-tree. That note also retains, as
a clearly-marked historical section, the same measurement taken on the retired
vendor kernel: it had the four qdiscs as modules and no `NET_CLS_FW`, which is
what the out-of-tree `ceralive-cls-fw` package described above existed for.

Everything CI asserts here is static — package presence, config text, kernel
symbol declarations and unit-file content. On-device apply/reload/teardown is a labelled
hardware gate ([`docs/DEFERRED.md`](DEFERRED.md) item 11).

## Fan Curve

The RK3588 package thermal zone ships from the device tree with its first `active`
trip at 55 °C (plus a second at 65 °C and a `critical` trip at 115 °C), while the
board idles at 46-52 °C. The fan is therefore silent through the entire normal
operating range and only becomes audible once heat has already built up. The
`pwm-fan` cooling device itself is healthy — its `cooling-levels` range reliably
spins the fan — it is simply never asked to run.

`ceralive-fan-curve.service` (a boot oneshot) lowers exactly one value: the
temperature of the **first `active` trip** in the thermal zone bound to the
`pwm-fan` cooling device, from 55 °C to **45 °C**. The threshold is one named,
documented constant (`CERALIVE_FAN_TRIP_MILLIC`), with values outside the 20-90 °C band rejected.

It never writes `thermal_zone*/mode` (that would also disable the 115 °C critical
trip), never writes `cur_state` or the hwmon PWM node, never touches any non-`active`
trip, and runs no monitoring loop. The kernel's `step_wise` governor keeps doing all
of the actual fan control.

Discovery is fully generic — it matches `cooling_device*/type == pwm-fan`, resolves
each zone's `cdevN` symlinks to find the binding zone, and walks trip points in
numeric order. No zone or cooling-device index is hardcoded, because both are
registration-order artefacts that differ per board and per kernel tree. A board with
no such device (x86-minipc) logs the absence and exits 0.

## Fan Kick-Start

The fan curve above fixed *when* the fan is asked to spin. This fixes the fact that
the state it is asked *into* cannot start it from a dead stop. On an Orange Pi 5 Plus
the `pwm-fan` cooling device declares `cooling-levels = <0 70 75 80 100>` out of 255,
so the first active state is only **~27.5 % duty** — enough to keep a turning rotor
turning, not enough to break static friction on a stopped one. The fan sits energised
and stalled until someone nudges it by hand, which is exactly the long-standing
operator complaint that the fan "gets stuck and needs a push".

`ceralive-fan-kickstart.service` watches `cur_state`. When a stopped fan enters a state below
maximum but above zero, it tries to write that fan's `max_state`, then waits about one second.
The design adapts Linux's `fan-stop-to-start-percent` and `fan-stop-to-start-us` in `pwm-fan.c`
to userspace. Those device-tree properties were absent on the historical v6.1 and v6.6 paths.
This does not establish their status on edge 7.2. A jump straight to maximum needs no kick.
The timer bounds the wait, not the actual time the fan spends at maximum.

**The final readback decides whether to restore.** Even if the kick write fails, the service checks
`cur_state` after the wait. If it reads `max_state`, the service tries to restore the state saved at the edge.
A different or missing reading skips the write. The service does not monitor changes during the wait.

If restoration fails, it warns and the fan may stay at maximum. On the measured kernel a userspace write
is *sticky*: the sysfs store does not clear the cooling device's `updated` flag. The thermal core skips
reassertion while that flag is set, and `step_wise` clears it only when its computed target changes.
Waiting for the next poll alone could therefore leave the fan at full speed throughout a trip band.

Unlike every other unit in this family it is **resident**, not a boot oneshot, because
the fan returns to state 0 and re-enters an active state many times over a device's
uptime and each re-entry is a fresh dead start. It never fires on `nonzero → nonzero`
or on `anything → 0`, never writes the hwmon PWM nodes, `thermal_zone*/mode` or any
trip point, and takes its kick value from the discovered device's own `max_state` —
never a hardcoded index and never a hand-invented "100 %".

A board with no `pwm-fan`,
or one whose only active state is already `max_state` (nothing to kick above), logs
the condition and exits 0.

## Audio — system-mode PipeWire (and why BlueALSA is gone)

The device shares ONE capture card between the always-on audio meter and the live
program-audio leg. ALSA hands out exactly one capture handle per card, so the
streaming engine has to arbitrate the two with an ownership lease. PipeWire
multiplexes the device instead, so both hold it at the same time — which is the
whole reason the image now ships it. The decision, its compatibility contract and
its rollback hatch are cerastream's
[`ADR-0010`](https://github.com/CERALIVE/cerastream/blob/main/docs/adr/ADR-0010-pipewire-capture.md);
this repository supplies the runtime.

Capture clocking belongs to the engine: cerastream sets
`node.group = pipewire.dummy` on every PipeWire capture stream, including the meter,
through `pipewiresrc` stream properties (ADR-0010). The image keeps the graph at
48000 Hz and uses the packaged `Dummy-Driver`; its two configuration fragments
create no objects and set no clock, driver or resampler overrides.
`tests/runtime-services.bats` guards that boundary and checks the packaged driver's
group when a built rootfs is present. The HDMI-RX profile rule selects a profile
independently of capture clocking.

### Service ownership

The image installs trixie's own `pipewire` 1.4.2-1, `wireplumber` **0.5.8-2**,
`pipewire-alsa`, `gstreamer1.0-pipewire` (the `pipewiresrc` the engine builds its
capture source from) and `libspa-0.2-bluetooth`.

**Debian ships no system unit for any of it** — `pipewire` and `wireplumber` carry
`/usr/lib/systemd/user/*` and nothing else — and this board has no login session, no
seat and no `XDG_RUNTIME_DIR`. So the system instances are first-party artifacts in
`mkosi/runtime/pipewire/`, installed and enabled by
`postinst-lib.sh::setup_pipewire_system_mode`:

- a **dedicated non-root `pipewire` system user** (the Debian postinst creates only
  the matching group), reaching `/dev/snd` through `SupplementaryGroups=audio` rather
  than any capability. The build FAILS if that user ever resolves to uid 0.
- a socket at a fixed **`/run/pipewire/pipewire-0`**, in a `0750` directory declared
  once in `tmpfiles.d`, with `SocketMode=0660` and group `pipewire`. The root-run
  `cerastream.service` is admitted by construction; nothing else unprivileged on the
  board can reach the graph.
- **real-time scheduling without rtkit**, granted by the units' own `LimitRTPRIO=88`
  / `LimitRTTIME=200000` / `LimitMEMLOCK=infinity` / `LimitNICE=-11`. Note that the
  packaged `/etc/security/limits.d/25-pw-rlimits.conf` grants the same values through
  pam_limits and is **inert for a systemd service** — those unit directives are what
  actually apply.
- **no network or zeroconf modules**, enforced structurally as well as by omission:
  `RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_BLUETOOTH` plus `IPAddressDeny=any`
  mean such a module could not open a socket even if a future config loaded one.
  `AF_BLUETOOTH` is required, not optional — the BlueZ backend's SCO/A2DP transports
  are `PF_BLUETOOTH` sockets.
- a **headless WirePlumber profile** that disables the session bus, logind seat
  monitoring, device reservation and the portal permission store, on upstream's own
  advice for system-wide deployments. The ALSA and BlueZ device monitors stay on.
- the packaged **user units masked**, so exactly one PipeWire exists on the box.

### Bluetooth audio

**`bluez-alsa-utils` and `libasound2-plugin-bluez` were removed in the same
release**, and that pairing is mandatory rather than tidy: BlueZ permits exactly one
service to provide a given Bluetooth audio profile, so the two managers are mutually
exclusive by construction, and ADR-0010 states there is no supported "both installed,
one disabled" arrangement — a masked unit is one `apt` upgrade away from unmasking
itself.

`bluez` stays; the adapter still needs `bluetoothd`. `pulseaudio` also left
the debug package delta, because `pipewire-alsa` declares `Conflicts: pulseaudio` and
the runtime layer installs both lists in one transaction.

Measured cost: **+20.9 MiB net** (18 packages added, 2 removed) — see
[`docs/size-notes.md`](size-notes.md) §15.

### HDMI input profile

**The HDMI-RX card's profile rule names `input:stereo-fallback` and nothing else.**
WirePlumber picks that profile deterministically whenever the card enumerated one,
which is the case on any board probed with HDMI audio present. When the card was
probed with no signal at all, ACP can describe no input profile, the card parks at
`off`, and `hw:CARD=HDMIIN` is absent from the engine's device list until the card
is re-enumerated.

On images with `/dev/hdmirx`, WirePlumber pulls in `ceralive-hdmi-audio.service`.
It checks for receiver lock every two seconds and checks again a second later.
If the receiver is parked at `off` without an input profile or capture node
and its PCM is closed, it requests a reprobe of `HDMIIN`. This lets the real
source appear in the audio picker before Start. The service exits when it
sees an input profile or source. It never selects a profile.

The image installs the root-owned, mode-0755 helper
`/usr/libexec/ceralive/ceralive-audio-reprobe`. The engine also calls it when
the operator selects a kernel card with no PipeWire node. It sends remove, add
and then change for that exact ALSA card. A passive attempt cannot spend the
operator's 30-second retry budget. If Start arrives during a passive reprobe,
the engine waits for the real node instead of triggering a second removal.

Video lock does not prove audio is present. The watcher keeps checking for
loss every two seconds during its 30-second cooldown. It allows one retry per
continuous lock. An observed disconnect resets the attempt count, not the
cooldown. A disconnect shorter than the sampling interval can go unseen.

The change is required: udev
marks a card `SOUND_INITIALIZED` only on a change event, and PipeWire skips a card
without it, so remove and add alone take the card out of PipeWire until its next
change event, normally the next boot. Each udev command has a one-second limit.

The engine must still observe a usable node; helper success alone proves no audio.
Host tests cover the helper and installation; boot-without-signal recovery on a
physical receiver remains unqualified. The `pro-audio` floor that
used to cover that case is removed: it published a capture node whose PCM cannot
start without a signal (`set_hw_params: Link has been severed`), and the engine's
always-on meter then leaked one PipeWire capture pipeline every 30 s against it —
measured +15.6 fds/min idle on a Rock 5B+, exhausting the engine's 1024-descriptor
limit and SIGABRT-ing it after about 66 minutes.

The conditions for restoring it are
written down in `docs/agents/key-facts.md` and in the config file itself.

### Hardware evidence

**Hardware validation passed on the released stack.** Todo 31 passed on the exact
Trixie/mainline/PipeWire image, and the release chain shipped cerastream v2026.8.4
and ceralive-device v2026.8.8. Both bench boards OTA-booted that image healthy; the
Orange Pi also completed the deliberate-failure fallback and restoration drill.
On that stack the engine defaulted to `[audio] backend = "pipewire"`; `[audio] backend =
"alsa"` was the documented one-release rollback hatch. Bluetooth B4 hardware
validation remains independently hardware-gated and is not implied by this result.
