# First-boot WiFi provisioning portal

How a headless, never-configured CeraLive device is handed WiFi credentials with no
screen or keyboard. This is the end-to-end reference for Task 17 (and for anyone
debugging the portal on hardware).

- **Trigger + AP bring-up** — Task 11 (`ceralive-provision.sh` part 1)
- **Captive page + credential handoff + teardown** — Task 14 (`ceralive-provision.sh`
  part 2 + `ceralive-portal.sh`)
- Subsystem summary: [`docs/agents/add-on-subsystem.md`](agents/add-on-subsystem.md) → *First-boot WiFi provisioning portal*

## Artifacts

| File (committed under `mkosi/runtime/`) | Installed to | Role |
|--------------------------------------------|--------------|------|
| `ceralive-provision.sh` | `/usr/local/sbin/ceralive-provision` | Trigger, AP bring-up, portal lifecycle, `connect` handoff worker, teardown |
| `ceralive-provision.service` | `/etc/systemd/system/` | Runs `ceralive-provision start` once at boot |
| `ceralive-portal.sh` | `/usr/local/sbin/ceralive-portal` | inetd-style bash HTTP handler (the captive page) |
| `ceralive-portal.socket` | `/etc/systemd/system/` | Socket-activated listener on `192.168.42.1:80` (`Accept=yes`) |
| `ceralive-portal@.service` | `/etc/systemd/system/` | Per-connection handler instance |
| `brand/ceralive-mark-small-dark.svg` | `/usr/share/ceralive/brand/ceralive-mark-small-dark.svg` | Vendored CeraLive mark for the dark Ground Control page |

`ceralive-wifi-select.sh` is installed beside them as `/usr/local/sbin/ceralive-wifi-select`.
All are installed by `customize/postinst-lib.sh::setup_provisioning` (single
source of truth — no inline twin in `mkosi.postinst.chroot`). Only
`ceralive-provision.service` is enabled at boot; the portal socket + template are
started/stopped imperatively by `ceralive-provision`.

## State on `/data` (survives reboots and A/B OTA slot swaps)

All under `/data/ceralive/provision/`:

| File | Meaning |
|------|---------|
| `force-portal` | Factory-reset re-trigger flag — start the portal even when profiles exist |
| `teardown-requested` | Teardown still owed (teardown verb, verified join or another uplink); finished by the settle service or the next start |
| `intent/record` | Single owner-only record of the verb, generation, boot, request ID and completion state. |
| `scan.txt` | Cached visible SSIDs (one per line), scanned **before** the AP came up |
| `last-error` | After a failed join: `ssid=<name>` + `reason=auth_or_timeout` — shown by the portal |

The `portal-active` marker is boot-local, at `/run/ceralive/provision/portal-active`: it
names a live radio. It is written while the AP is up as `key=value`. In addition to
the interface and boot ID, it records the PHY path, ifindex and permanent MAC for
the join and retry checks. Hostname selection excludes only the marker's interface
and address pair for this boot.

Every provisioning invocation makes the persistent directory owner-only (`0700`)
and protects the scan list, retry banner, AP UUID receipt and active marker (`0600`).
This includes the obsolete `portal-active` file on `/data`, even when an existing
connection skips setup. Only the marker on `/run` identifies a live session.
The scripts never write WiFi passwords here. NetworkManager holds the submission
in memory until the join works, then saves it in its own `system-connections` store
(`/etc/NetworkManager/system-connections`, bind-mounted from
`/data/nm/system-connections`, mode `0700`).

## Trigger (does the portal start this boot?)

Evaluated at runtime by `ceralive-provision start` (the unit cannot express it as a
static `Condition`):

1. `force-portal` flag present → **start** (factory-reset hook).
2. Else a saved WiFi profile normally keeps setup down after an OTA. The exception
   is an infrastructure WPA3-Personal (`sae`) profile pinned to `wlan0` when a
   successful physical-radio inventory and sysfs both show that `wlan0` is absent.
   The profile is left intact. Any other non-setup profile or a present `wlan0`
   keeps setup down. Unreadable profile or radio evidence keeps it down only if
   it is still unreadable at the deadline below; it does not skip the grace window,
   and a deadline read that fails keeps an earlier successful one.
3. Else wait a **60–90 s grace window** (default 75 s): if NM reports connectivity
   (`full`/`limited`/`portal`) or a default route appears, an uplink exists → **do not
   start**. Recheck connectivity and profiles at the deadline before opening setup.
   On a repeat `start`, unreadable admission evidence does not tear down setup
   with a current-boot marker.

The device's own `ceralive-ap` profile is excluded from the stored-profile count.

Before this check, `start` repairs one older profile. Images before the naming change
saved the setup network tied to `wlan0`. A profile matches when it is named `ceralive-wifi`,
is an infrastructure open or `wpa-psk` network whose SSID differs from that name, is pinned
to `wlan0`, and has no MAC pin or BSSID restriction. When exactly one profile matches, its
interface pin is cleared. Nothing else is modified. A network whose SSID is literally
`ceralive-wifi` is left alone: it cannot be told apart from one CeraUI saved.

## Bring-up (`bring_up_ap`)

**Radio:** cold setup makes one activation attempt on the first radio that
passes its checks. A failed activation or socket bind does not try a second
radio on that boot.
After a failed join it takes a fresh list and prefers an eligible radio on a
different PHY. It falls back to the previous radio only when its identity still
matches and no alternate passed the checks. The script checks occupancy before a
radio-specific scan and immediately before AP activation. After AP-up, automatic
setup and retry check other interfaces for a default route or positive
NetworkManager connectivity before stopping CeraUI. The setup AP's own
shared-mode state does not count. Forced cold start still bypasses the uplink check.

After a retry AP activation or socket bind failure, another PHY may be tried only
if the listener and handlers have stopped, the socket has no queued job, the
binding and DNS capture are removed, and the attempt's AP UUID is no longer
saved or attached to a device. Uncertain cleanup or exhausted work time stops
the search. The worker reserves 38 seconds of its 120-second limit for cleanup
and CeraUI recovery, including margin for local work and exit. Cleanup or a
CeraUI restoration it cannot confirm, for example while the service manager is
unresponsive, is finished by the settle service (see the setup session
invariant below). `last-error` and any force flag survive a failed retry.

1. **Scan + cache** visible SSIDs to `scan.txt`. A single radio cannot scan while in AP
   mode, so this must happen *before* the AP is up.
2. **DNS capture**: write `address=/#/192.168.42.1` to
   `/etc/NetworkManager/dnsmasq-shared.d/ceralive-portal.conf`. NM's shared-mode dnsmasq
   reads it at activation, so every hostname resolves to the gateway → the operator's OS
   pops its captive-portal sign-in.
3. **AP up**: NM-native AP (`802-11-wireless.mode ap` + `ipv4.method shared`), SSID
   `CeraLive-Setup-<short-id>`, passphrase `ceralive-setup`, gateway `192.168.42.1/24`.
4. **Port-80 handoff**: `systemctl stop ceralive.service` (frees `0.0.0.0:80`) →
   write `/run/systemd/system/ceralive-portal.socket.d/10-bind.conf` with
   `BindToDevice=<radio>`, `daemon-reload`, then `systemctl start ceralive-portal.socket`
   (binds `192.168.42.1:80` on that radio only). The socket unit has no static device and
   does not start without the drop-in.

If creating or activating the AP fails, or the socket is not active afterwards, the script
removes the AP, drop-in and DNS capture, asks CeraUI to start and only then drops the
marker and receipt. Anything it cannot confirm stays recorded for the settle service.

The DNS capture file is slot-local. The saved AP and its UUID receipt live on
`/data`. Startup can remove an inactive AP identified by that receipt after a
crash. A display name alone never authorizes a change to a saved profile. The
boot-local marker is published by rename; it describes one radio and AP UUID,
but is not proof that the AP is still active. Repeating `start` keeps a verified
serving AP open unless another uplink is detected (or teardown was requested).

Radio checks are observations, not reservations. They do not make NetworkManager's
later activation atomic with inventory or occupancy. A start, stop or worker that is
killed is closed by its unit's post-stop hook and, failing that, by the settle
service. Concurrent administrative changes remain outside the retry contract.

## The captive page (`ceralive-portal.sh`)

Served by systemd socket activation: `ceralive-portal.socket` (`Accept=yes`) accepts
each TCP connection and hands the socket to a fresh `ceralive-portal@<peer>.service`
instance as **stdin + stdout** (the classic inetd model). The bash handler reads one
HTTP request from stdin and writes the response to stdout.

**Why bash + socket activation:** the image ships no `busybox httpd` / `python3` /
`socat` / `nc` (socat and netcat were moved to the debug add-on — see
`manifests/packages/removed.md`). systemd + bash is the lightest HTTP server already
present — zero extra packages. The page is standalone plain HTML/CSS with no JS
framework and no build step (SC2).

**Portal branding [EXISTS in source; next image release]:** every page shows the
CeraLive mark from `/usr/share/ceralive/brand/` above its heading, embedded as an
SVG data URI. The page uses the dark Ground Control palette. If the mark is
missing, unreadable, larger than 65,536 bytes, or cannot be encoded, the handler
logs the reason and serves the page without an image. Artwork never blocks the
setup form.

`brand-assets.lock.json` pins the vendored release and SHA-256;
`BRAND-ASSETS-NOTICE.md` records the brand license and refresh command. Maintainers
with access to the brand repository run
`bun <ceralive-brand checkout>/consumer-kit/sync-brand-assets.ts --tag v2026.10.0`
from this repository's root to refresh it. No TypeScript sync script or Bun
toolchain is shipped here. Devices receive the change only with the next image
release; source tests do not qualify a built or booted image.

- **`GET` (any path)** → the provisioning form. The SSID field is an `<input list>` +
  `<datalist>` populated from `scan.txt`, so the operator can pick a scanned network or
  type a hidden/new one. If `last-error` exists, an error banner is shown.
- **`POST /`** → validate `ssid` (1–32 chars) and `psk` (empty for open, else 8–63 for
  WPA2); write the profile; answer with a "connecting…" page; trigger the handoff.

## Credential handoff (the captive-portal handoff problem)

Joining the target network means switching the radio from AP to client mode, which drops
the operator's connection to the portal. So the join must be **detached** from the HTTP
request:

1. The `POST` handler adds an in-memory, non-autoconnecting profile with a fresh
   UUID and `ifname '*'`. `ceralive-wifi` is only its display name. The scripts
   do not replace an existing profile with the same name. The PSK is passed in
   quoted argv to NetworkManager, never to the worker or to a file.
   The handler discards both
   output streams from `nmcli` so the HTTP status line comes first and raw
   diagnostics stay out of the journal. If saving fails, the portal logs the
   operation and exit code, shows the retry form and starts no handoff.
2. It answers the browser, then writes the submission and AP UUIDs to a unique
   `0600` receipt in the `0700` provisioning directory. The transient unit
   `ceralive-provision-connect` has a fixed description, `CeraLive Wi-Fi setup`,
   and a 120-second runtime limit. Only the random receipt basename goes to
   `connect` and its `recover-worker` post-stop hook. The hook reads and removes
   the receipt even if the worker was killed. If queueing fails, the handler
   removes its own receipt instead. If the handler dies before queueing,
   `start` and `settle` remove orphan receipts older than the worker runtime
   limit. They defer cleanup while the unit is loaded, a launch holds the
   directory lock, or the manager cannot confirm the unit is absent. A start
   reads the current generation before state repair or receipt cleanup so
   a stop or shutdown recorded during either step still wins. The transient
   unit outlives the per-connection portal service (which dies when the AP is torn down).
   An overlapping submission may get a progress page even if the fixed worker
   unit rejects it. When a failed submission is identifiable, cleanup removes
   only its UUID. An interrupted handler or unresolved add can leave an unsaved
   submission in NetworkManager memory until the daemon restarts.
3. The worker:
   - sleeps briefly so the HTTP response flushes,
   - checks the setup AP's UUID, AP mode and interface before disturbing it;
     if those reads cannot identify the AP, it removes only the submission,
   - stops the portal socket and brings the AP connection down (freeing the radio — it
     does **not** `device disconnect`, which would block the client activation),
   - activates the submitted UUID on the selected radio with the existing hard
     and soft timeouts, verifies that UUID on that device, and checks connectivity,
   - **success**: saves the profile with autoconnect, without persisting an
     interface-name pin, and tears down setup without dropping the client link,
   - **failure / timeout**: deletes only that submission UUID, writes `last-error`,
     and reopens the AP on a safe radio if possible.
     A completed AP-down error skips the station join. An alternate retry is
     still possible after independent cleanup checks; unresolved operations
     or residue block it.

The browser shows the network name on the connecting page and retry banner.
The portal and worker log the operation and outcome without network names,
profile names, connection UUIDs or passwords. Both disable shell tracing before
handling credentials and keep trace settings out of child processes.
They discard raw `nmcli` output from profile
changes and activation because it can repeat those values.

The captive form still supports open and WPA2 networks only. A preserved WPA3
network is not repaired by submitting its credentials through this form.

## Teardown — MAC6 end-state (all four)

### Setup session invariant

Only one setup session owns the AP profile and portal listener. After any
single failed query or command, or a killed process, the device ends in one of
two states on its own: AP and setup page both serving, or both gone and CeraUI
running.

- Stop, shutdown and explicit teardown publish one pending record by atomic
  rename under the intent lock, before waiting for the session or changing
  the teardown flag. Issuance order decides which command wins, not which
  process was invoked first. A later-issued stop can restore CeraUI after
  shutdown. A delayed manager reply can upgrade only its own service stop
  to shutdown without taking a new generation.
- A command that times out waiting for the session leaves its request
  published and requests the existing settle service. Start and settlement
  recheck the record before reporting success. An unfinished request makes
  the service retry, even if the last manager read showed a working portal.
  A shutdown does not start CeraUI or stop an already running CeraUI.
- Completion is part of the same record and names the generation and request
  ID. A start can consume only a completion it saw at entry. A new boot keeps
  the number but does not carry forward a completed shutdown. A missing or
  damaged record in an initialized store triggers a new pending stop above
  surviving generation evidence. With no surviving number, recovery uses a
  fresh numeric starting point and request ID, not a recycled snapshot.
  The portal accepts submissions only for a valid open record.
- If the final save returns an error or times out, the worker reads the profile
  back once within its remaining time limit. NetworkManager must report the
  submitted UUID and network name with autoconnect enabled. The worker also
  verifies that the same radio still uses that UUID and has connectivity.
  Otherwise the failure path keeps `force-portal` armed if it was set.
  This readback confirms live NetworkManager state. It does not prove the
  profile will survive a reboot. If it does not survive and there is no other
  saved network or working uplink, automatic setup reopens on the next boot
  after the normal grace period, provided an eligible radio is available.
- A teardown (the verb, a verified join, or another uplink taking over) also
  writes `teardown-requested` on `/data`. It stays owed until the teardown
  completes. Before clearing `force-portal` and `teardown-requested`, cleanup
  checks the original request identity under the intent lock. A newer stop or
  shutdown, even during the final CeraUI status check, leaves both flags intact
  for the next start. A stop cannot restore an AP profile already deleted.
  A start finishes owed teardown first, even one left from before a reboot,
  then decides on setup as any start does, so an offline device still gets
  its hotspot. If that cleanup fails, the start closes the owned session once
  more, serving or not, as the released portal would, and only then clears the
  teardown's flags and decides on setup. If that fails too, the start fails and
  the recovery route finishes the teardown.
- A start or a submitted join that finds the session busy waits for it. A
  start's connectivity grace counts from when it began, so the wait comes out
  of the grace. The unit's 225-second start limit covers the longest wait
  (120 seconds, which includes the grace) plus the 105 seconds of bring-up
  the released portal allowed. Stops and hooks only try briefly, because the
  settle service retries them.
- One closing routine (`close_setup`) takes the AP down by its recorded UUID
  first. The UUID only counts as our hotspot while its profile is still in AP
  mode; that is checked right before each deactivation or deletion, and a
  stop or shutdown recorded before the deletion keeps the profile. A profile
  now in another known mode, such as `infrastructure`, is repurposed: it is
  left alone and not retried. An empty or unrecognised reply proves nothing,
  so the cleanup stays owed, as does a device list without the radio's own
  row. While the AP cannot be confirmed down, the setup
  page stays or is reopened unless a shutdown is recorded. Then it stops the
  listener, removes the binding and DNS capture, and restarts CeraUI unless a
  shutdown is recorded or under way. The page reopen and the CeraUI start check
  for a recorded shutdown and submit their job under the lock that records one,
  so a shutdown recorded before the job keeps it from starting; CeraUI then
  stays owed. The first bind during bring-up is not covered. That start uses
  job mode `fail`, so it never replaces a stop queued after those checks, and
  CeraUI stays owed until the manager reports it active. The AP UUID receipt, marker and pending
  record are dropped last, so whatever is still owed stays recorded. Failed
  reads change nothing.
- The same reconcile step (`ceralive-provision settle`) runs in the post-stop
  hooks of the provisioning unit and of the credential worker, and anything it
  cannot confirm there is handed to `ceralive-provision-settle.service`. That
  unit is also started by `OnFailure=` with job mode `fail`, so it never
  displaces a pending shutdown, and `Restart=on-failure` repeats it, backing
  off to five minutes, until it succeeds. The `stop` and `teardown` commands
  queue it themselves. Profiles that the stop modes retain are removed by the
  next start.

| # | Condition | How |
|---|-----------|-----|
| a | AP mode disabled | Deactivate or delete only the verified setup connection UUID |
| b | Device joined target | Submitted UUID active on the selected radio + connectivity verified |
| c | Portal no longer reachable | `systemctl stop ceralive-portal.socket` → port 80 freed |
| d | CeraUI reachable on new IP | `systemctl start ceralive.service` → re-binds port 80 |

Two teardown entry points:

- **`connect` success** → bounded cleanup of the portal and its AP UUID. It does
  not disconnect the radio carrying the freshly joined client connection.
- **`ceralive-provision teardown`** (verb) or a `teardown-requested` flag → `close_setup teardown`,
  unless a newer stop or shutdown is recorded. It removes the owned setup profile, never disconnects the device, and clears the
  marker and force flag only after cleanup succeeds.

The unit remains active after a successful start, even if boot skipped the
portal. At stop it runs `ExecStop=/usr/local/sbin/ceralive-provision service-stop`.
Both paths deactivate only the owned AP UUID without deleting its saved
profile or clearing provisioning flags. They release the listener, binding,
and portal DNS snippet after the AP is confirmed down.

* **Manual unit stop:** verifies the AP is down, queues the listener and
  handler stops, removes the setup binding and DNS, then queues CeraUI
  startup without waiting. The portal
  stops replace any reversible pending portal starts. Systemd runs the
  accepted stop jobs before CeraUI starts, even after `ExecStop` returns.
  If the manager rejects a job, `ExecStop` reports the failure and still
  attempts the remaining jobs unless shutdown intervenes. A stop command
  returning does not mean CeraUI is ready yet; the post-stop settle checks
  that it became active. The explicit
  `ceralive-provision stop` still waits for portal stops before requesting CeraUI.
* **Shutdown cleanup:** the explicit `shutdown` verb or manager state
  `stopping` selects this path. It never waits for portal stop jobs or
  requests a CeraUI start. An unconfirmed AP down leaves the binding intact
  and reports failure. A rejected stop request retains the cleanup record.
  An unreadable manager state does not authorize CeraUI restoration; the
  restoration stays owed and the settle service retries it on a running system.

## Port-80 / 443 coexistence

Three actors want HTTP ports in production:

- **CeraUI backend** (`ceralive.service`) binds `[80, 8080, 81]`, trying 80 first.
- **nginx TLS front** (Task 15) binds **443** and reverse-proxies to the backend on
  `127.0.0.1:80`.
- **The captive portal** needs `192.168.42.1:80` for captive UX.

`0.0.0.0:80` (the backend) conflicts with `192.168.42.1:80` (the portal), so provisioning
stops the backend for the AP window and restarts it on teardown — `Restart=always` does
**not** re-fire on an explicit `systemctl stop`, so the backend stays down until teardown.
nginx on 443 is unaffected; while there is no uplink there is no 443 client, and its
`127.0.0.1:80` upstream simply returns 502 until the backend restarts. After teardown the
backend re-binds 80, nginx's upstream recovers, and the device is reachable at
its selected mDNS hostname on the new network (`https://ceralive.local`,
`https://ceralive2.local`, and so on).

## Hardware qualification (`[PARTIAL]` overall)

Both RK3588 boards passed the 2026-09-25 Todo-48 force-portal → NM-native AP →
out-of-band teardown drill on their current production images. On each board
`nmcli -g WIFI-PROPERTIES.AP device show wlan0` returned `yes`; the `ceralive-ap`
connection reached `GENERAL.STATE:activated` and `802-11-wireless.mode:ap`,
`wlan0` held `192.168.42.1/24`, NetworkManager spawned a dnsmasq DHCP child,
and no `hostapd` process ran. After `/usr/local/sbin/ceralive-provision teardown`,
both boards returned to disconnected wlan0, inactive portal socket, active CeraUI,
absent force/active flags, and no AP profile. Both SSH connections used `eth0`
throughout. `iw` was absent on these production images, so the independent
corroboration was the actual kernel gateway address and NM dnsmasq process rather
than `iw dev`'s interface-type display. The named four-file Todo-48 transcript
set and its digests are recorded in `manifests/packages/removed.md`.

This closes the AP-capability gate for removing `hostapd` from **future builds**.
The boards were not re-imaged without it, and the operator's physical client join,
credential POST and automatic credential-handoff path were not exercised by this
drill. The provisioning subsystem remains `[PARTIAL]` for those separate paths;
its routed summary is in [`docs/agents/add-on-subsystem.md`](agents/add-on-subsystem.md).

## Verification

`tests/provision-portal.test.sh` runs offline with no radio or live systemd
manager. It stubs `nmcli` / `ip` / `systemctl` / `systemd-run` / `timeout` and drives the
real scripts through bring-up, the `GET`/`POST` page, the credential handoff, all four
MAC6 conditions, the wrong-passphrase retry, the hard-timeout return-to-AP, and the
out-of-band teardown verb. On both successful and failed joins it checks the
worker's stdout, stderr and `logger` output, plus the simulated manager's start
message, arguments, unit properties and environment for network names, connection UUIDs
and passwords with shell tracing inherited. It checks preserved state permissions
on connected boots, hotspot startup and failed joins.
It also drives the unit's configured `ExecStop` after
a simulated uplink start that skips the portal, with an AP deactivation timeout,
with a rejected asynchronous portal stop request, and for manual stops. In the
manual case it checks scoped DNS removal. Rejection retains the DNS snippet
for cleanup. Both preserve the markers. The stop ledger checks every `timeout`
and `nmcli` call in order, including manager queries, active UUID and mode
checks and one bounded deactivation for an owned AP. Without ownership there
are no NetworkManager calls. After shutdown rejection it forbids any start
and any blocking stop.
In the manual case it observes DNS removal and the AP request before the
CeraUI start request. A fake manager holds a handler past the effective
unit deadline and checks that CeraUI becomes active after the drain; native
unit verification checks the ordering edges separately.
It is gated in `tests/postinst-wiring.bats`
(*"provision portal: offline harness proves the 4-condition teardown + handoff"*).
Its GET scenarios also compare the embedded mark's SHA-256 to the vendored file,
reject the retired page colors, and prove the form still serves without artwork.
`tests/brand-assets-integrity.test.sh` runs in the default shell gate and checks
the lock, notice and installer wiring, including tamper, orphan and missing-notice
non-vacuity probes.

The recovery fixture checks simulated NetworkManager state, active radio, socket and CeraUI
state through isolated files. It covers alternate activation and bind failures,
incomplete cleanup, deadline exhaustion, unrelated versus AP-only connectivity,
unknown admission with and without a serving portal, wrong-radio join, and actual
POST/retry alongside a prior `ceralive-wifi` profile. The fake records the save
request; NetworkManager `Filename`, `Unsaved` and reboot reconnect are still
R6/O6 board checks. R5b and O5d also remain board checks.

The settlement checks inject one failed or killed `nmcli`/`systemctl` call at
each step of a teardown and of a manual unit stop. They then run the
unit's post-stop hook and the settle service the way the manager would, and
require the settled end state with the user's saved profile and station
untouched. Separate cases cover a failed manager read during cleanup, a failed
deletion after a killed start, CeraUI restoration after a verified join while
the manager is unreadable, a stop issued after a start began, a revoked portal
POST with a late AP deactivation, and a worker that never took the lock. Others
cover a start and a join that meet a busy session, a join finishing after a
shutdown, a CeraUI stop queued after the manager read, a CeraUI start accepted
and then failing, a repurposed setup profile, and an AP that will not go down
after the handoff drained its page. The
fake manager runs hooks only when the test calls them; real `OnFailure=` and
`Restart=` timing is a board check.

The unit check uses native `systemctl --root` and `systemd-analyze verify` in
scratch roots with generators disabled. It compares the installed and preset
links, dependency edges on the four guarded units and three boot and shutdown
targets, ordered commands, selected lifecycle settings, conditions, assertions,
and selected execution context against a separate expected fixture. The
execution context projection includes environment directives, `ExecSearchPath`,
user and group settings, root and working directories, and reported filesystem
protection, path restrictions and mounts. It checks
the handler template through a representative accepted TCP connection name
and discovers other instance names present in the staged unit files or drop ins.
It rejects differences in these reported fields rather than reproducing a
running manager's environment, credentials or mount namespace in the script test.

This is a comparison of the staged repository inputs, not the built image. It
does not load package units or presets, run image or host generators, evaluate
conditions on a device, or verify values from live environment files. The
native debug dump is not a stable API. Command comparisons cover the ordered
argv that the dump exposes, not execution flags it omits. Only edges reported
for the staged graph are compared. No real jobs are submitted.

On hardware, after submitting credentials, confirm: the `CeraLive-Setup-*` hotspot
disappears, `journalctl -t ceralive-provision -t ceralive-portal` shows the join +
teardown, and CeraUI answers on the device's new IP or selected `.local`
hostname (`ceralive.local`, `ceralive2.local`, and so on).

### Shutdown cleanup

`service-stop` dispatches on the output of `systemctl is-system-running`,
regardless of its exit status. `stopping` selects shutdown cleanup even on a
nonzero exit. Any other output, including empty output from a failed query,
selects manual cleanup. The explicit `stop` and `teardown` commands request
CeraUI startup once the manager reports a running system, and queue the settle
service in case they cannot finish.

Both unit paths attempt AP deactivation with `timeout --kill-after=1 5` and
`nmcli --wait 3`. The manual unit path rechecks the manager after cleanup and
won't replace a conflicting shutdown job when queuing restoration.
The portal requests still require manager communication: `--no-block`
does not wait for job completion but does not remove all waits.
`TimeoutStopSec=10` sets the deadline for entering timeout handling. It is not
evidence of successful cleanup, a clean board shutdown, or a bound on reboot time.
