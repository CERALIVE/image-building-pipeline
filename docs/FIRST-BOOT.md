# CeraLive First-Boot Guide

Getting from a freshly-flashed card to a live stream. Every step here is
verifiable against the runtime scripts under `mkosi/runtime/`; integration-branch
changes are not a claim that a new image has completed boot qualification.

---

## Table of Contents

1. [Flash the image](#1-flash-the-image)
2. [Power on and wait](#2-power-on-and-wait)
3. [WiFi provisioning portal](#3-wifi-provisioning-portal)
4. [Finding the device on your network](#4-finding-the-device-on-your-network)
5. [First SSH login](#5-first-ssh-login)
6. [Accessing CeraUI](#6-accessing-ceraui)
7. [First stream](#7-first-stream)

---

## 1. Flash the image

Build the image first (see [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §2),
then write it to a microSD card or eMMC. Both release downloads and local builds
produce `.raw.xz` transport artifacts. Local builds also retain the uncompressed,
sparse `.raw` under `images/<board>/` for direct flashing. OTA uses a signed `.raucb`, not the raw disk.

Flashing overwrites the target. Verify the target and [preflash checks](DEVICE-BRINGUP.md#3-pre-flash-verification) first.
For a **published** channel release, download the flash image from this checkout
with `curl`, `openssl`, `python3`, `sha256sum`, and `xz` installed:

```bash
tools/flash-download.sh --board rock-5b-plus --channel beta \
  --out images --jobs 8 --keyring /path/to/ota-manifest-root.pem --decompress
# Verified output: images/rock-5b-plus/<version>/flash.raw
```

The default channel is `stable`. If the channel manifest returns `HTTP 404`,
choose a channel that has an image for your board with `--channel`.

The tool verifies the detached CMS signature against the supplied **manifest**
root, checks the publisher's two-file `index.json` and `SHA256SUMS`, downloads
only the flash parts (not the RAUC bundle) in bounded parallel, and checks each
part and the assembled `flash.raw.xz` against SHA-256. `--decompress` additionally
checks the decompressed `flash.raw` against the manifest's `raw_sha256`; omit it
to keep only the compressed artifact. Re-running the same command reuses verified
parts; incomplete parts resume with HTTP Range and mismatches are re-fetched up
to three times. An absent `--keyring` emits a warning: SHA-256 alone detects
accidental corruption but **does not authenticate who published the metadata**.
Use the dedicated OTA manifest root, not a device TLS key or a private signing
key. **Validation [PARTIAL]:** signed drill-channel flash downloads, interruption
and resume passed for Rock 5B+ and Orange Pi 5+ in the 2026-10-19 drills. Those
used bench trust, not production-release qualification. A full override-free
candidate boot with the newly pinned packages remains pending; no stable OS
image publication is implied by the CeraUI package release.

If you already know and trust the exact published release URL and SHA-256 from a
verified channel manifest, `aria2c -x8 -s8` can instead range-download the
logical file through the images Worker. It does **not** perform CMS or checksum
verification for you:

```bash
aria2c -c -x8 -s8 -d images \
  'https://images.ceralive.tv/releases/<board>/<version>/flash.raw.xz'
# Compare the resulting file's sha256sum with the signed manifest's flash.sha256;
# after xz -dk, compare the raw file with flash.raw_sha256 before flashing.
```

**microSD (dd):**

```bash
BOARD_DIR="images/rock-5b-plus"
IMAGE="${BOARD_DIR}/$(ls -t "${BOARD_DIR}"/*.raw | head -1 | xargs basename)"

sudo dd if="${IMAGE}" of=/dev/sdX bs=4M status=progress conv=fsync
sudo sync
```

For either a local build or a downloaded release candidate, verify the compressed
transport before decompressing, then flash the resulting raw bytes:

```bash
sha256sum -c <timestamp>.raw.xz.sha256
xz -dk <timestamp>.raw.xz
sudo dd if=<timestamp>.raw of=/dev/sdX bs=4M status=progress conv=fsync
sudo sync
```

The candidate also includes `raw.sha256`, which identifies the decompressed bytes.
The production bench tool verifies both digests automatically and compares the
whole-media readback with that decompressed raw digest.

Replace `/dev/sdX` with your card's device node. Double-check with `lsblk`
before running — dd to the wrong device is destructive.

**eMMC (rkdeveloptool):** see [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §4
for the maskrom-mode procedure.

Insert the card and apply power. Do not hold the maskrom button during a normal
boot.

---

## 2. Power on and wait

The board boots U-Boot from the `boot` partition, selects slot A, and starts
the Debian kernel. Several one-shot first-boot services run before the device
is reachable:

| Service | What it does | Source |
|---------|-------------|--------|
| `ceralive-hostname.service` | Establishes one exact Avahi-owned identity: `ceralive.local`, then `ceralive2.local`, `ceralive3.local`, ... | `mkosi/customize/postinst-lib.sh` |
| `ceralive-ssh-firstboot.service` | Regenerates per-device SSH host keys, disables root password login, arms forced password change | `mkosi/runtime/ceralive-ssh-firstboot.sh` |
| `ceralive-tls-firstboot.service` | Keeps a per-device self-signed TLS cert aligned with the committed hostname | `mkosi/runtime/ceralive-tls-firstboot.sh` |
| `ceralive-provision.service` | Opens and closes setup and retries failed starts | `mkosi/runtime/ceralive-provision.sh` |
| `ceralive-provision-connect.service` | Tries the submitted network on demand | `mkosi/runtime/ceralive-provision.sh` |
| `ceralive.service` | Starts the CeraUI backend (binds port 80) | CeraUI `.deb` |
| `nginx.service` | Starts the TLS front (binds port 443) | `mkosi/runtime/ceralive-tls.nginx.conf` |

**Timing:** Allow about 75 seconds for an uplink on an offline first boot,
plus the time for network checks and hotspot activation. Forced setup and
retries after a failed join skip the wait.

---

## 3. WiFi provisioning portal

Use this when the device has no saved Wi-Fi or working uplink. Either normally
skips setup. Forced setup overrides both. A saved WPA3 profile pinned to a
confirmed missing `wlan0` does not by itself prevent setup. For a connected
device, skip to [§4](#4-finding-the-device-on-your-network).

### 3.1 Connect to the setup hotspot

Setup uses the first eligible radio that works. If activation or binding
fails and cleanup succeeds, it can try the next adapter. If none works,
plug in a supported adapter. The service retries with delays starting at
5 seconds and increasing to 5 minutes. You can also connect Ethernet before
setup starts and use CeraUI.

The device broadcasts a WPA2 hotspot:

| Parameter | Value |
|-----------|-------|
| SSID | `CeraLive-Setup-<short-id>` (last 4 hex digits of the machine-id) |
| Passphrase | `ceralive-setup` |
| Gateway / portal address | `192.168.42.1` |

Source: `ceralive-provision.sh` (`AP_PASSPHRASE`, `ap_ssid()`).

Connect your phone or laptop to this network. Most operating systems detect the
captive portal automatically and open a sign-in page. If yours does not, open a
browser and navigate to `http://192.168.42.1/`.

### 3.2 Submit your WiFi credentials

The portal page shows a network picker pre-populated with SSIDs the device
scanned before switching to AP mode (a single radio cannot scan while in AP
mode, so the list was cached beforehand). You can also type a network name
manually.

Fill in the network name and password, then tap **Connect**.

- SSID: 1-32 characters (required)
- Password: leave empty for an open network, or 8-63 characters for WPA2

Source: `ceralive-portal.sh` `handle_post()` (validation and profile write via
`nmcli`).

### 3.3 What happens next

If the form reports an error, check the details and submit again. “Connecting”
means the device accepted the request, not that it joined. The device stops
the page, switches the selected radio to client mode and checks the connection
before saving it. On success it requests CeraUI on the new network.

If setup returns, reconnect to `CeraLive-Setup-*` and try again. A wrong
password, timeout or interrupted join can all bring the page back. The first
radio that works may be the same one as before.

Source: `ceralive-provision.sh` (`connect_target`, `finish_submission`, `service_stop`).

### 3.4 OTA updates preserve your credentials

NetworkManager stores saved networks on `/data`. A RAUC A/B update preserves
them. Even an out-of-range network or one with automatic connection disabled
normally prevents setup. A saved profile does not guarantee a connection.

---

## 4. Finding the device on your network

The device first tries to register itself as `ceralive.local` via mDNS
(Avahi). If another CeraLive device already owns that name on the LAN, it tries
the next predictable name: `ceralive2.local`, then `ceralive3.local`, and so on.
There is no `ceralive-2`, random-number, or random-suffix fallback. Avahi is the
claim authority, so devices powered on together are resolved by the same mDNS
probing that controls the name actually published on the LAN.

If no publishable LAN address exists yet, the service first commits `ceralive`
(or the already-selected deterministic index) as a **provisional local identity**
to the runtime hostname, `/etc/hostname`, `/etc/hosts`, and `/data`, then exits
successfully. It does not ask Avahi to claim a name across a collision domain that
does not exist. This lets CeraUI and the rest of the appliance start normally on
an offline board.

Once a publishable address exists, the service accepts a final claim only after
Avahi repeatedly reports that exact name in the running state. The 30-second
reconciliation timer reuses the provisional index rather than allocating a new
one. If another live device already owns it, the ordinary deterministic sequence
advances to `ceralive2`, `ceralive3`, and so on; consumers restart only after every
identity surface commits the replacement name. Only the selected index is
persistent identity state; the local allocation lock stays under `/run`.

A claim attempt waits for at most 120 seconds, with each Avahi command bounded to
3 seconds; systemd caps the full attempt at 150 seconds. Once a shared collision
domain exists, unavailable or malformed Avahi responses fail closed rather than
guessing ownership. The local allocation lock is bounded to 10 seconds. The
private setup-hotspot address is deliberately excluded because separate devices
cannot arbitrate ownership across isolated APs; Ethernet IPv4 link-local is still
accepted as a real shared collision domain. After reconciliation succeeds,
systemd requeues CeraUI, TLS/nginx, hawkBit enrollment, and the boot healthcheck.

The periodic check detects a conflict within 30 seconds after Avahi exposes it.
Any resulting re-claim uses the same 120-second global budget and 3-second call
timeouts. Malformed or unavailable snapshots cause no identity mutation and are
retried by the next timer activation.

```bash
# Resolve the selected mDNS name (from any machine on the same LAN)
avahi-resolve-host-name <selected-hostname>.local

# Or ping it
ping <selected-hostname>.local

# On the device, all four values should agree (index 1 maps to ceralive,
# index 2 maps to ceralive2, and so on)
hostname
cat /etc/hostname
cat /data/ceralive/host_index
busctl --system call org.freedesktop.Avahi / \
  org.freedesktop.Avahi.Server GetHostName
```

If mDNS is not working on your network (some enterprise or cellular networks
block multicast), find the device's IP from your router's DHCP lease table, or
check the device's HDMI/serial console output.

The boot healthcheck logs a warning with IP-fallback guidance if mDNS
self-resolution fails — it does not mark the boot unhealthy or trigger a RAUC
rollback.

Source: `ceralive-healthcheck.sh` `check_mdns_resolution()`.

---

## 5. First SSH login

### 5.1 Default user

The provisioned user is `ceralive`. It is a member of `sudo` and the streaming
hardware groups.

**There is no default password.** The account ships password-locked (`passwd
-l`). Root is also password-locked.

Source: `mkosi/customize/users.sh` (password-lock); `docs/ssh-hardening.md`.

### 5.2 Connecting

```bash
ssh ceralive@<selected-hostname>.local
```

Because the account is password-locked, password SSH login is not possible
until you set a password. The intended first-access paths are:

- **Console** (HDMI or serial getty): log in as `ceralive` and set a password
  with `passwd`.
- **Key-based SSH**: add your public key to `/home/ceralive/.ssh/authorized_keys`
  via the console, then SSH in normally. This path is a symlink to
  `/data/ceralive/ssh/authorized_keys`, so operator keys survive A/B updates.
- **Root key-based SSH**: root retains key-based access for recovery
  (`PermitRootLogin prohibit-password`).

Source: `ceralive-ssh-firstboot.sh` lines 56-64 (hardening drop-in).

### 5.3 Forced password change

On the very first boot, `ceralive-ssh-firstboot.service` runs `chage -d 0
ceralive` exactly once (flag-guarded at `/data/ceralive/ssh/ssh-firstboot.done`).
This marks the account's password as expired. The moment you set any password
via console or out-of-band provisioning, the system immediately prompts you to
choose a new one.

Source: `ceralive-ssh-firstboot.sh` lines 171-184.

### 5.4 SSH host key fingerprint

The image bakes shared host keys at build time. On first boot,
`ceralive-ssh-firstboot.service` regenerates unique per-device keys with
`ssh-keygen -A` and persists them under `/data/ceralive/ssh/host-keys/`. The
fingerprint is stable across reboots and A/B OTA slot swaps.

If your SSH client warns about a changed host key after an OTA update, that is
unexpected — the persisted keys should be restored onto the new slot. Check
`journalctl -u ceralive-ssh-firstboot` for details.

Source: `ceralive-ssh-firstboot.sh` `ensure_host_keys()`.

---

## 6. Accessing CeraUI

CeraUI is the on-device control plane. It is reachable on two ports:

| Port | URL | Notes |
|------|-----|-------|
| 80 | `http://<selected-hostname>.local/` | Direct from the CeraUI backend |
| 443 | `https://<selected-hostname>.local/` | nginx TLS front, reverse-proxies to port 80 |

Both ports are real, supported entry points. There is no redirect from 80 to
443.

Source: `ceralive-tls.nginx.conf` and `ceralive-provision.sh` (`start_portal_socket`).

### 6.1 The self-signed certificate warning

The first time you open `https://<selected-hostname>.local/` (for example
`https://ceralive.local/` or `https://ceralive2.local/`), your browser
shows a "self-signed / not secure" warning. This is expected.

The device mints a per-device self-signed certificate on first boot. It cannot
use a CA-signed certificate because it is a headless appliance on a private LAN
with no public DNS name and no inbound path for an ACME challenge.

To proceed: click through the browser's "Advanced" or "Proceed anyway" option.
The cert is stable across reboots and OTA updates while the selected hostname is
unchanged. If a later network merge forces the device from (for example)
`ceralive.local` to `ceralive2.local`, the device replaces the certificate with
one for the committed name and the browser may ask you to accept it once more.

The certificate's CN and SAN are set to `<hostname>.local` plus the device's
IPv4 at the time of generation.

Source: `ceralive-tls-firstboot.sh` (`certificate_matches_identity` and the
temporary key/cert commit); `ceralive-tls.nginx.conf` lines 14-18.

### 6.2 WebSocket connections through the TLS proxy

CeraUI uses a same-origin WebSocket for telemetry and RPC. The nginx proxy
passes the WebSocket upgrade headers correctly, so `wss://` connections through
port 443 work without any frontend change.

Source: `ceralive-tls.nginx.conf` lines 37-39 (`proxy_http_version 1.1`,
`Upgrade`, `Connection "upgrade"`).

### 6.3 Verify the services are running

```bash
ssh ceralive@<selected-hostname>.local

# CeraUI backend
systemctl status ceralive.service

# nginx TLS front
systemctl status nginx.service

# TLS cert (generated on first boot)
ls -la /data/ceralive/tls/

# Boot healthcheck result
journalctl -u ceralive-healthcheck.service -n 30
```

---

### 6.4 Updates after first boot [PARTIAL]

The image pins stable CeraUI v2026.12.2, whose update orchestrator handles both
APT packages and RAUC OS updates when the image advertises the required
capabilities. Use CeraUI for discovery and installation; there is no separate
first-boot OS downloader or required manual `ceralive-update` invocation.
OS updates come from `images.ceralive.tv` through signed channel manifests and
stage the inactive slot. Activation waits for a clean idle shutdown or reboot;
an unclean power loss does not activate a staged slot. Package commit blocks
stream start; starting a stream aborts an in-flight update download.

After boot, the healthcheck alone confirms the running slot. The lagged mirror
may then [restore the other slot](agents/key-facts.md#verified-local-slot-mirror); do not manually mark the running slot good.
The legacy hawkBit updater stays disabled and masked. See
[Update Paths](../README.md#update-paths--unified-orchestrator-image-qualification-partial)
for the drill evidence and limits: multi-uplink failover, a full override-free
candidate boot and amd64 hardware remain unverified.

---

## 7. First stream

Once CeraUI is reachable, open it in your browser and follow the in-app setup
to configure your stream destination, bitrate, and bonded links.

For the full CeraUI reference, see the CeraUI documentation in the `CeraUI/`
repository.

---

## Troubleshooting

### Setup hotspot does not appear

Check `systemctl status ceralive-provision.service` for an opening retry.
If the page was already open when an adapter disappeared, restart the unit
or reboot after reconnecting the adapter. Also check:

- Is a wired cable plugged in? The device may have found connectivity via
  Ethernet and skipped the portal.
- Is there a saved profile, even out of range? Inspect `nmcli -f TYPE,FILENAME connection show`.
  Temporary profiles under `/run` do not count.
- To force the portal regardless: create the file
  `/data/ceralive/provision/force-portal` and reboot.

Source: `ceralive-provision.sh` `should_start_portal()`.

### Device does not appear on the network after provisioning

The join unit can take up to 120 seconds. If setup comes back, reconnect
and retry. Otherwise look for the selected name shown by the device, starting
with `ceralive.local`, then `ceralive2.local`, `ceralive3.local`, and so on.

If it still does not appear, check the journal on the device console:

```bash
journalctl -t ceralive-provision -t ceralive-portal -n 50
```

### CeraUI is unreachable on port 80

Setup takes port 80 from CeraUI. Plugging in Ethernet while the page is open
does not give it back. Finish setup or use `ceralive-provision stop` from the
console. Check `systemctl status ceralive.service` and try the page again.
Use `systemctl restart ceralive-provision.service` for a new setup decision.

Outside shutdown the device requests CeraUI even if the hotspot stays on.
If CeraUI starts, anyone nearby with the setup password may reach it until
reboot. Reboot and confirm the hotspot is gone.

### nginx / HTTPS not working

Check that the TLS cert was generated:

```bash
ls /data/ceralive/tls/
# Should show ceralive.crt and ceralive.key

journalctl -u ceralive-tls-firstboot.service
journalctl -u nginx.service
```

If the cert is missing, run the firstboot service manually:

```bash
systemctl start ceralive-tls-firstboot.service
systemctl restart nginx.service
```

## Flash transport checks

`tools/flash-download.sh` accepts a channel manifest only for the board's
resolver-derived RAUC compatible; a provided `--keyring` additionally requires
the `CeraLive OTA Manifest Signer` CN, one of the [exact production or bench issuer DNs](RELEASE-PROCESS.md#publisher-ordering-and-retry-safety),
Code Signing EKU and no E-mail Protection. Use the trust root for the intended environment.
Without `--keyring` it is unauthenticated by design: SHA-256 alone is not a
release-identity check. Invalid pre-existing raw output is removed before a
`--decompress` attempt, including when that attempt fails.

For a new board with no installed OS, download the sealed `.raw.xz` candidate.
`ci/verify-and-flash-candidate.sh` verifies its adjacent `.raw.xz.sha256`,
decompresses it into a private sparse snapshot, verifies that snapshot against
`raw.sha256`, and hashes the exact sector range read back after flashing. Manual
`dd` users must verify the compressed sidecar and decompress first; see
[section 1](#1-flash-the-image).

## Offline-First Boot Readiness

The image treats “no uplink yet” as a normal appliance state, not a failed boot.
`NetworkManager-wait-online.service` is permanently masked alongside the
systemd-networkd stack, `systemd-machine-id-commit.service`, standalone
`dnsmasq.service`, and `chrony-wait.service` — seven masks total. A mask is
required because both NetworkManager and networkd expose `Also=` resurrection
paths that first-boot presets can re-enable after an ordinary disable.

First-party units order after `NetworkManager.service`, never
`network-online.target`. With no publishable LAN address the hostname allocator
persists a provisional deterministic identity and exits successfully; its timer
claims the same candidate when a link appears. An unreachable hawkBit enrollment
endpoint likewise returns success, leaves a mode-0600 pending marker, and retries
every 30 seconds without putting the system into `degraded`.

The hostname reconcile and Rock USB-C recheck timers filter routine info
messages. Decisions and failures remain visible. If Avahi keeps registering
for 300 seconds, reconciliation logs one warning and a notice when the
deferral ends. If uptime is unavailable before the warning, it logs one
notice and starts timing when the clock returns.

The x86 QEMU acceptance engine requires `systemctl is-system-running` to equal
`running`; a synthetic `degraded` transcript must fail. Follow-up unit ordering in
the sibling repos is recorded, not edited here: cerastream expects
`After=NetworkManager.service srtla-send.service` and
`Wants=NetworkManager.service`; CeraUI's add-on reconciler expects
`After=ceralive.service NetworkManager.service` and
`Wants=NetworkManager.service`.

Boot speed is governed by a matched-cold-boot budget rather than an estimated
source-level target. `ci/check-boot-budget.sh` requires at least three samples
with the artifact, slot, peripherals, and uplink state held constant, reports
median + range, and blocks an over-budget userspace median. Board thresholds are
intentionally unset until privileged measurements on both RK3588 boards supply
their basis. The QEMU transcript timing check is only an auxiliary parser guard,
not an RK3588 measurement. See [`docs/boot-performance.md`](boot-performance.md).
