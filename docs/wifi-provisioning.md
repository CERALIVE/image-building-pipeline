# First-boot WiFi provisioning portal

How a headless, never-configured CeraLive device is handed WiFi credentials with no
screen or keyboard. This is the end-to-end reference for Task 17 (and for anyone
debugging the portal on hardware).

The provisioning unit owns the hotspot. A separate on-demand unit tries the
submitted network. Both use systemd jobs rather than persistent setup requests.

- Subsystem summary: [`docs/agents/add-on-subsystem.md`](agents/add-on-subsystem.md) → *First-boot WiFi provisioning portal*

## Artifacts

| File (committed under `mkosi/runtime/`) | Installed to | Role |
|--------------------------------------------|--------------|------|
| `ceralive-provision.sh` | `/usr/local/sbin/ceralive-provision` | Trigger, AP bring-up, portal lifecycle, `connect` handoff worker, teardown |
| `ceralive-provision.service` | `/etc/systemd/system/` | Boot decision, retry, stop and post-stop cleanup |
| `ceralive-provision-connect.service` | `/etc/systemd/system/` | On-demand join and restart request |
| `ceralive-portal.sh` | `/usr/local/sbin/ceralive-portal` | inetd-style bash HTTP handler (the captive page) |
| `ceralive-portal.socket` | `/etc/systemd/system/` | Socket-activated listener on `192.168.42.1:80` (`Accept=yes`) |
| `ceralive-portal@.service` | `/etc/systemd/system/` | Per-connection handler instance |
| `brand/ceralive-mark-small-dark.svg` | `/usr/share/ceralive/brand/ceralive-mark-small-dark.svg` | Vendored CeraLive mark for the dark Ground Control page |

`ceralive-wifi-select.sh` is installed beside them as `/usr/local/sbin/ceralive-wifi-select`.
`setup_provisioning` in `mkosi/customize/postinst.d/networking.sh` installs these
files and enables only `ceralive-provision.service`.

## State and ownership

Only `/data/ceralive/provision/force-portal` persists as a setup control across
boots and A/B slot changes. Start retires older markers, scan and error files,
receipts and request records, including `teardown-requested`, without acting on
them. An older slot may still honor an old file if rolled back before cleanup.

Both provisioning directories are private (`0700`). The files below belong to
this boot only, under `/run/ceralive/provision/` (`0600`):

| File | Meaning |
|------|---------|
| `portal-active` | Attempt identity, written **before** AP creation: boot, interface, PHY, ifindex, permanent MAC, gateway and AP UUID. Not proof of service. Hostname selection excludes only this boot's exact interface/address pair. |
| `scan.txt` | Network names scanned before activation. Manual entry works with an empty list. |
| `submission` | Submitted UUID and AP UUID, not credentials. |
| `last-error` | Failed network and retry reason, shown on the form. |

The scripts never write WiFi passwords here. NetworkManager holds the submission
in memory until the join works, then saves it in its own `system-connections` store
(`/etc/NetworkManager/system-connections`, bind-mounted from
`/data/nm/system-connections`, mode `0700`).

## Trigger (does the portal start this boot?)

Evaluated at runtime by `ceralive-provision start` (the unit cannot express it as a
static `Condition`):

1. `force-portal` bypasses network admission, not startup cleanup, inventory
   or radio occupancy checks.
2. Else a saved WiFi profile normally keeps setup down after an OTA. The exception
   is an infrastructure WPA3-Personal (`sae`) profile pinned to `wlan0` when a
   successful physical-radio inventory and sysfs both show that `wlan0` is absent.
   The profile is left intact. Other saved stations and uplinks still count.
   A saved station normally suppresses setup even
   out of range or with autoconnect disabled. An AP named `ceralive-ap` does
   not count as a station. A station of that name does.
3. Otherwise allow 75 seconds of polling for a default route or NetworkManager
   `full`, `limited` or `portal` connectivity. Probe time adds to the wait.
   A retry banner skips the delay. Recheck both connectivity and profiles
   before opening. A failed final read means failure, not a successful skip.

The inventory uses NetworkManager's `FILENAME`, not autoconnect. Profiles with
no filename or a runtime path are not saved. Start removes temporary leftovers
with setup's two names, checking AP mode for `ceralive-ap`. This includes a
form interrupted after adding a profile but before scheduling a join. This rule
assumes other applications do not reuse these names for temporary profiles.

Before this check, `start` repairs one older profile. Images before the naming change
saved the setup network tied to `wlan0`. A profile matches when it is named `ceralive-wifi`,
is an infrastructure open or `wpa-psk` network whose SSID differs from that name, is pinned
to `wlan0`, and has no MAC pin or BSSID restriction. When exactly one profile matches, its
interface pin is cleared. Nothing else is modified. A network whose SSID is literally
`ceralive-wifi` is left alone: it cannot be told apart from one CeraUI saved.

## Bring-up (`bring_up_ap`)

Each attempt starts at the beginning of the selector's eligible list. A wrong
password does not prefer another adapter. Check occupancy before scanning and
again before activation, including for forced setup. Try the next candidate
after a radio or bind failure only after removing the old attempt. An uncertain
socket stop or pending bind prevents reuse. These checks do not reserve a radio
or cancel work NetworkManager has already accepted.

1. **Scan + cache** visible SSIDs to `scan.txt`. A single radio cannot scan while in AP
   mode, so this must happen *before* the AP is up.
2. **DNS capture**: write `address=/#/192.168.42.1` to
   `/etc/NetworkManager/dnsmasq-shared.d/ceralive-portal.conf`. NM's shared-mode dnsmasq
   reads it at activation, so every hostname resolves to the gateway → the operator's OS
   pops its captive-portal sign-in.
3. **AP up**: NM-native AP (`802-11-wireless.mode ap` + `ipv4.method shared`), SSID
   `CeraLive-Setup-<short-id>`, passphrase `ceralive-setup`, gateway `192.168.42.1/24`.
4. **Port 80**: after activation check for a default route unless forced. The
   AP's own shared-mode connectivity is not evidence of another uplink. Load
   `/run/systemd/system/ceralive-portal.socket.d/10-bind.conf` with the selected
   `BindToDevice`, reload systemd, stop CeraUI, start the socket, then check
   socket activity and the AP UUID on the radio. The socket condition checks
   for the binding file, not its validity. This is not an HTTP readiness check.

`start` succeeds only for an active listener and AP, a blocking saved network,
or connectivity. An offline device with no usable radio fails and retries.
`Restart=on-failure` starts with a 5-second delay, increases over five steps
and caps the delay at 5 minutes. There is no start-rate cutoff. A start attempt
has a 180-second limit. These are not bounds on when a phone will see the page.
The AP uses `save no`. DNS capture is slot-local and removed on close and start.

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
  WPA2). A rejected submission returns the retry form, not a progress message.

## Credential handoff (the captive-portal handoff problem)

Joining the target network means switching the radio from AP to client mode, which drops
the operator's connection to the portal. So the join must be **detached** from the HTTP
request:

1. The `POST` handler adds an in-memory, non-autoconnecting profile with a fresh
   UUID and no interface pin. `ceralive-wifi` is only its display name. The scripts
   do not replace an existing profile with the same name. Shell builtins write the
   network name and password into a keyfile named by that UUID, mode 0600 and
   owned by root, in NetworkManager's runtime directory
   `/run/NetworkManager/system-connections`. `nmcli connection load` receives
   only the file path. NetworkManager keeps profiles from that directory in
   memory, as it does for `nmcli ... save no`. It deletes the file with the
   profile and moves the profile to `/etc` when the worker saves the join.
   The worker receives only the UUID pair.
   Before queueing, the handler removes both file paths on exit, including
   SIGTERM and SIGINT. It ignores those signals while waiting for the queue
   reply. A successful reply leaves the keyfile for the worker. On refusal,
   the handler removes the file even if NetworkManager refuses deletion.
   If the handler cannot run its cleanup, the next setup start removes stale
   `.portal.*` files and unlisted keyfiles marked with the portal's UUID comment.
   The handler discards both
   output streams from `nmcli` so the HTTP status line comes first and raw
   diagnostics stay out of the journal. `nmcli` exits 0 even when
   NetworkManager rejects a file, so the save counts only if the UUID is then
   listed. If saving fails, the portal removes the keyfile, logs the
   operation and exit code, shows the retry form and starts no handoff.
2. The handler publishes the UUID pair by rename before asking systemd to start
   the fixed join unit. Only form writers share a short directory lock.
   For completed forms the last complete pair before drain is used. Publication
   precedes acknowledgment. If SIGTERM or SIGINT interrupts the rename, the
   handler restores the prior pair under the lock and does not queue the new
   join. On launch failure the handler tries to restore the prior pair
   and discard the temporary profile. Connecting is not proof of a join.
3. `connect` lets the response flush, rechecks the pair, stops the page, reads
   the submission, verifies the AP and switches only that UUID down. It checks
   the selected radio again before joining. NetworkManager gets 45 seconds
   with a 60-second outer guard. The unit has 120 seconds. A usable address,
   connectivity and the submitted UUID must belong to that radio before save.
   The saved profile has no interface pin. After a lost save reply, one live
   readback checks UUID, autoconnect, SSID and the active join. A failed check
   fails the worker. Live confirmation is not proof of durable storage.
4. `connect-done` requests a restart if a submission remains or the marked
   session is not serving. It cannot replace a pending stop.
   A failed join unit retries after two seconds. `Requisite=` and `After=` tie it
   to an active provisioning unit. It cannot reopen setup after an explicit stop.
5. Closing attempts to resolve the submission. Start must finish this before
   admission. NetworkManager reporting the submitted UUID on disk clears force
   and the error, including if the worker died after saving. Otherwise cleanup
   records the error and removes the temporary submission. A power cut between
   save and flag removal can cause one more forced setup after reboot.

The browser shows the network name on the connecting page and retry banner.
The portal and worker log the operation and outcome without network names,
profile names, connection UUIDs or passwords. Both disable shell tracing before
handling credentials and keep trace settings out of child processes.
They discard raw `nmcli` output from profile
changes and activation because it can repeat those values. The first-boot
setup page keeps the submitted network name and password out of process
arguments. Normal Wi-Fi joins in CeraUI v2026.12.2 still pass them to `nmcli`
as arguments visible in the process list. The setup hotspot's own name and
passphrase are still `nmcli` arguments. Both are public: the name is broadcast
and the passphrase is documented in [First boot](FIRST-BOOT.md).
For the plain submission and seven join outcomes, the offline suite checks
each stub called by the page for submitted values in its arguments. It also
checks the keyfile mode and the credentials at load time. It does not cover
the whole journal, and no board has loaded the keyfile yet.

The captive form still supports open and WPA2 networks only. A preserved WPA3
network is not repaired by submitting its credentials through this form.

### Recovery at job boundaries

This table applies to a setup attempt with a boot-local marker. AP means the
owned hotspot on its recorded radio. Page means an active socket with its
binding present, not a successful HTTP probe. Pair means a submission file.
Either UI state uses the same rule: a running UI does not prove setup closed.

| AP | Page | Pair | Join job | CeraUI | Action |
|---|---|---|---|---|---|
| Either | Either | Either | None | Either | On a fresh start, close the previous attempt and resolve any submission before checking admission. Open, skip for a blocking saved network or connectivity, or fail for retry. |
| Either | Either | Yes | Running | Either | After flush, drain handlers and read the pair again. Join only with verified ownership. If the pair remains, request a parent restart on exit. |
| Up | Active | No | Running | Either | Keep the working page. Do not join or restart. |
| Up | Inactive | No | Running | Either | Fail the worker and request a parent restart. |
| Down | Either | No | Running | Either | Fail the worker and request a parent restart. |

An unknown radio or socket result cannot confirm a working page. A failed
restart request fails the join unit so systemd can retry. A stop takes priority
in every row: cancel the join, close setup, and do not schedule a new opening.
Without a marker and pair the worker has no session to change. A plain start
of an already active unit does not run a new decision. This is not a monitor.

A lost launch reply can make the handler withdraw a pair after the worker
has seen it. The worker checks again before stopping the page. If withdrawal
happens during drain, the post-stop hook checks the page and AP even though
the pair is gone. A retry cannot declare an unserved hotspot idle.

## Stopping and restoring CeraUI

- `systemctl start ceralive-provision.service` does nothing if already active,
  even after a skipped start. Use `systemctl restart ceralive-provision.service`
  for a fresh decision. Do not run its internal hooks by hand.
- `ceralive-provision stop` delegates to `systemctl stop ceralive-provision.service`.
  It cancels retries and preserves force unless resolving a saved submission.
  `ceralive-provision teardown` clears force **before** asking for that stop, even if refused. Both
  commands require the marker to be gone before reporting success. Neither
  disconnects a whole device. Manual `shutdown` and `settle` are gone.
- Systemd propagates the stop to the listener even if both cleanup commands die.
  `service-stop` runs at stop and again after stop, including after an interrupted
  start that skipped the first hook. A clean skipped start has nothing to close.
  The hook queues listener and handler stops, removes the binding and DNS capture,
  and checks the temporary AP's UUID and mode before deletion. An ambiguous
  operation or refused request leaves the marker for another pass.
- Manager output `stopping`, even with nonzero status, suppresses the CeraUI
  request. Otherwise, including an empty or failed read, the hook clears the
  restart limit with `reset-failed`, then queues a restart if the binding was
  present or a start otherwise. `OnFailure` provides a fallback without replacing
  a pending shutdown. Restoration can replace an ordinary queued UI stop, not
  a pending provisioning stop. If both cleanup commands die while CeraUI is
  rate-limited, the fallback alone cannot clear the limit. No later verifier
  confirms UI startup. The 10-second stop timeout applies to each command, not
  to the whole shutdown. A timeout can interrupt cleanup.

**Outside shutdown, cleanup requests CeraUI even if the AP stays up.** If CeraUI
starts, anyone nearby with the documented setup password may reach it while
the AP remains active. Reboot and verify closure.

The socket and handlers are ordered before CeraUI. If port 80 is still occupied,
CeraUI can exit instead of falling back to 8080. An accepted job is not proof of
an HTTP response. The nginx front on 443 can return 502 until its upstream on
`127.0.0.1:80` returns, including over a forced or late uplink. A cable connected
after the page opens does not automatically close it. Finish setup or stop it.
A radio unplug, NetworkManager crash or listener loss after successful startup
is not monitored. Restart provisioning or reboot. If CeraUI itself fails after
job acceptance, inspect its journal and confirm port 80 is free before restarting.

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

`tests/provision-portal.test.sh` drives the real scripts with simulated jobs,
NetworkManager, radios, timeouts and routes. It checks GET, POST, form errors,
boot-local permissions, private worker output and manager metadata, stop ordering,
manager uncertainty, rejected requests and a handler held until both stop
commands return. A FIFO blocks the hung join under a real timeout.
It is gated in `tests/postinst-wiring.bats`
(*"provision portal: offline harness proves the 4-condition teardown + handoff"*).
Its GET scenarios also compare the embedded mark's SHA-256 to the vendored file,
reject the retired page colors, and prove the form still serves without artwork.
`tests/brand-assets-integrity.test.sh` runs in the default shell gate and checks
the lock, notice and installer wiring, including tamper, orphan and missing-notice
non-vacuity probes.

The recovery cases cover changed boot IDs, interrupted joins, wrong passwords,
reselection, ownership, lost save replies and a refused restart. Injected failures
and kills check the surviving cleanup steps against unrelated station data.
The fixture drives unit commands and models the queue. It cannot certify real
manager timing, NetworkManager persistence or a phone's connection.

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
for the staged graph are compared. The default suite submits no real jobs.

For a separate, opt-in loopback check on a host with a user systemd manager,
`curl` and delegated scopes, run `tests/provision-portal.test.sh --private-manager`
with `entry`, `flush` or `drain` as the next argument. A FIFO holds the worker
at that boundary until a real HTTP POST receives the failed-launch response.
After jobs finish, check that the withdrawn network was not joined and either
GET returns the form or the AP is gone and the UI stand-in is active. The
radio and NetworkManager are still simulated.

Before release build an image and check Rock onboard, M.2 and USB and Orange
M.2 and USB with a phone. Test the first candidate failing, a late radio, a bad
then good password, stop during join, shutdown, reboot during setup and upgrade
and rollback. Confirm all four results after a successful join:

1. The hotspot and owned AP profile disappear.
2. The submitted UUID is active on the selected radio. Check the saved filename
   and reconnect after reboot, not only a successful live readback.
3. The portal socket is inactive. Check `ss -ltn` and the unit journals.
4. Verify CeraUI locally with `curl -f http://127.0.0.1/` and on the phone via
   the new IP or selected `.local` name. A queued or active unit is not enough.
