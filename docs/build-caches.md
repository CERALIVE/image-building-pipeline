# Build caches and mirrors

[Image builder](../README.md) · [Host requirements](../README.md#build-requirements-at-a-glance) · [Safe preview](../README.md#quick-start)

## What gets cached

The [verified `.deb` cache](image-reference.md#verified-deb-download-cache) covers the packages that go *into the image*. Three more
caches cover what the build itself downloads: the builder images' own apt
transactions, the pinned kernel source tree, and — optionally — everything, via a
local proxy.

## BuildKit apt cache mounts

`ci/Dockerfile` and `ci/Dockerfile.kernel` mount BuildKit caches over
`/var/cache/apt` and `/var/lib/apt/lists` (both `sharing=locked`, because
`lib/build-all.sh` builds boards concurrently). A rebuild that genuinely
re-executes the apt layer downloads no packages at all:

| ci/Dockerfile apt layer | cold | layer cache pruned, cache mounts kept |
|---|---|---|
| apt reports | `Need to get 129 MB of archives` | `Need to get 0 B/129 MB of archives` |
| package `Get:` lines | 114 | **0** |
| index | 3 × `Get:` | 3 × `Hit:` |

`ci/Dockerfile.kernel` behaves the same (`136 MB/184 MB` → `0 B/184 MB`), and
because both files mount the same cache they share it — the kernel builder's
first cold build already found 48 MB of its closure present.

Two things make that work and are easy to undo by accident, so both are pinned by
`tests/build-cache-overhaul.bats`:

- **`docker-clean` is moved aside for the transaction and moved back.** Every
  Debian image ships `/etc/apt/apt.conf.d/docker-clean`, whose `DPkg::Post-Invoke`
  deletes `/var/cache/apt/archives/*.deb` at the end of the very `apt-get` that
  filled the mount. Left in place, the cache is populated and then emptied on
  every build and the hit rate is permanently zero. Restoring it afterwards keeps
  the finished builder image's `/etc/apt` byte-identical to its base's.
- **No apt layer may end in `rm -rf /var/lib/apt/lists/*`.** Under a cache mount
  that path *is* the cache. The size argument for the cleanup does not survive
  either: a cache-mounted directory contributes nothing to the image layer.

`RUN --mount` needs BuildKit, and the legacy `docker build` builder does not
ignore the flag — it refuses to parse the Dockerfile. So `lib/common.sh`'s
`container_image_build` is the one entry point both builder-image build sites go
through on authorized builders: it sets `DOCKER_BUILDKIT=1` and requires Docker
23 or newer when building an image with cache mounts.

> **Measuring cache reuse:** On a disposable authorized builder, invalidate only
> the layer cache, not the cache mounts, so the apt layer re-executes against a
> warm mount. For workstation use, see the [system engine policy](host-support.md#local-container-engine).

## Persistent kernel-source mirror

Every build fetched the whole pinned kernel tree again. `mkosi/cache/kernel-src.git`
is an optional bare mirror; when it holds the pinned commit the in-container
checkout becomes a local `git clone --shared` with **no network at all**, and the
mirror is only fetched when the pin actually moves.

```bash
CERALIVE_KERNEL_SRC_MIRROR=1 ./build rock-5b-plus     # create it (once), then use it
./build rock-5b-plus                                  # `auto`: uses it because it exists
CERALIVE_KERNEL_SRC_MIRROR=0 ./build rock-5b-plus     # off
```

`auto` is the default and it never *creates* a mirror, because the payoff is
strictly for a host that builds repeatedly: `mkosi/cache` is on the CI cleanup
allowlist, so an ephemeral runner would pay a full mirror clone per job and never
read it back. Opting a long-lived builder in is one env var, once.

The mirror is fetched under a **per-mirror `flock`** and then mounted read-only
into the builder. That lock is a correctness fix rather than a speedup: boards
build concurrently and all resolve the same kernel pin, so two unlocked
`git fetch`es write one object store and leave it corrupt.

`gc.auto` is disabled
on the mirror for the other half of the same problem — an automatic gc is the one
operation that would delete objects a concurrent reader is using. A mirror that
does not carry the pin is a cache **miss**, never a different build: the checkout
falls back to the network and the `HEAD == commit` assertion still runs.

Contract:
`tests/kernel-src-mirror.test.sh`, which builds a mirror, destroys the upstream,
and requires the checkout to succeed anyway — plus the inverse leg requiring the
same checkout without the mirror to fail.

The patch series and the kernel config deliberately get **no** mirror; they are
small and must stay fresh.

## mkosi cache privilege domains

A containerized build runs mkosi as uid 0; a `MKOSI_NATIVE=1` build runs it as the
invoking user. mkosi 26 refuses to reuse a cache tree it does not own and, under
`--force`, deletes it — so alternating the two on one checkout used to throw away
the whole base layer every time, silently. Each domain now has its own leaf:

```
mkosi/cache/<BOARD_ID>/container
mkosi/cache/<BOARD_ID>/native
```

The real key is the manifest ID (`orangepi5-plus` for CLI `orange-pi-5-plus`), not the preview stem.
Both live under the same per-board root CI saves and restores, so nothing about
the release cache changes. `MKOSI_NATIVE` alone selects the domain; the
container path runs mkosi as uid 0. The existing
ownership assertion stays, because separate leaves make a collision unlikely but
not impossible (running native mkosi as root leaves a root-owned native cache).

## Default local apt proxy (apt-cacher-ng)

**Before startup:** on an authorized Linux runner, restrict inbound TCP 3142 to trusted build hosts
at the firewall. Compose publishes `3142:3142`, not just loopback. Use system Docker with
`DOCKER_CONTEXT=default`. The single-board plan replaces its staging tree; real builds require [credentials](../README.md#quick-start).

```bash
./dev-cache up                     # digest-pinned, persistent named volume
./dev-cache status                 # check the local report endpoint
DRY_RUN=1 ./build rock-5b-plus    # prints selected cache or direct path
./build rock-5b-plus
./dev-cache down                   # keeps the volume for the next build
```

When `CERALIVE_APT_PROXY` is **unset**, the build probes
`http://127.0.0.1:3142/acng-report.html` with a one-second deadline. A responding
cache is used for host APT fetches and both builder Dockerfiles; an unavailable
cache falls back to direct APT and logs that choice. Docker containers reach the
host cache via the host gateway (not their own loopback). Use
`CERALIVE_APT_PROXY=off ./build …` to opt out, or set an explicit HTTP URL such as
`http://cache.lan:3142` for a shared runner cache. The loopback probe checks availability, not access control.

**Only Debian archive downloads inside the build are remapped.** The runtime
postinstall points every apt call in that layer at a temporary `HTTPS///` copy
of the Debian source (through an exported `APT_CONFIG`, never a file under
`/etc/apt`), so apt-cacher-ng fetches and caches upstream over TLS; the copy is
removed when the layer exits.

The device's installed `debian.sources`
stays byte-identical (HTTPS and `Signed-By`), and the first-party
`apt.ceralive.tv` mTLS source is never routed through the cache: apt's https
method would otherwise inherit the http proxy, so every proxied apt call also
carries `Acquire::https::Proxy=DIRECT`.

The cache's
CONNECT allowlist names only `apt.ceralive.tv:443`, for explicit clients that
need a tunnel; it does not make this build use one. No apt signature, expiry,
or TLS verification setting changes. See [runner setup](host-support.md#persistent-debian-apt-cache-on-build-hosts).

**The cache cannot weaken verification.** Every fetch family here verifies *after*
acquisition — `gpgv` over `InRelease`, then the SHA-256 that signed plaintext
declares, or a committed pin's hash. Bytes from a proxy are checked against exactly
the same expectations as bytes from the origin, so a proxy that served something
else fails the build instead of poisoning it. No proxy option touches apt's
authentication settings, and `tests/apt-lib.test.sh` asserts that in both
directions.
