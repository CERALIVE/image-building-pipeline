"""Breadth-first search over legal update commands, not arbitrary file edits.

Each edge runs the device scripts on a saved fixture. The oracle tracks which
operation is in flight independently of the admission decision. Merge prefixes
only by the facts used at the next decision, not by raw UUIDs or wall times.
"""

import json
import os
import shutil
import subprocess
import tempfile
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
F = Path(os.environ["FIXTURE"])
STATE = F / "state"
BOOT = F / "boot/boot_state.txt"
DEPTH = 5
TIMES = ("2025-01-01T00:00:00Z", "2027-01-01T00:00:00Z", "2028-01-01T00:00:00Z")
SHELL = """
set -e
ROOT=$PWD
source tests/lib/kernel-stage-fixture.sh
source tests/lib/update-cuts.sh
"""


def run(command, clock=1, root=F, **extra):
    env = {k: v.replace(str(F), str(root)) for k, v in os.environ.items()}
    return subprocess.run(
        ["bash", "-c", SHELL + command], cwd=ROOT,
        env=dict(env, CUT_INSTALLED=TIMES[clock], CUT_ACTIVATED=TIMES[clock], **extra),
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30,
    )


def snapshot():
    files = [BOOT, F / "rauc.json", F / "cmdline", F / "boot-id", *STATE.iterdir()]
    return {p: p.read_bytes() for p in files if p.is_file()}


def record(image, command, clock):
    restore(image)
    with tempfile.TemporaryDirectory(dir=F) as folder:
        log = Path(folder) / "cuts"
        log.touch()
        result = run(command, clock, HISTORY_FLUSHES=folder, CUT_LOG=str(log))
        saved = snapshot()
        cuts = []
        for line in log.read_text().splitlines():
            base = Path(line)
            files = [*base.glob("state/*"), *base.iterdir()]
            cut = {BOOT if p.name == BOOT.name else F / p.relative_to(base): p.read_bytes()
                   for p in files if p.is_file() and ".tmp." not in p.name}
            cuts.append((cut, base.name.startswith("retire.")))
        return result, saved, cuts


def restore(image, root=F):
    for p in (root / "state").iterdir():
        if p.is_file() and STATE / p.name not in image:
            p.unlink()
    for p, data in image.items():
        if p == F / "rauc.json":
            data = data.replace(bytes(F), bytes(root))
        (root / p.relative_to(F)).write_bytes(data)
    running = json.loads(image[F / "rauc.json"])["booted"]
    for slot in "AB":
        link = root / "by-partlabel" / ("rootfs_" + slot.lower())
        link.unlink()
        link.symlink_to(root / ("booted" if slot == running else "mnt/target"))
    return running, "B" if running == "A" else "A"


def facts(image, phase):
    status = json.loads(image[F / "rauc.json"])
    # Keep order and counters. The first four bytes are the CRC.
    order = image[BOOT][4:].rstrip(b"\0")
    slots = []
    for item in status["slots"]:
        slot = next(iter(item.values()))
        name, info = slot["bootname"], slot["slot_status"]
        installed = info["installed"]
        receipt = json.loads(image.get(STATE / f"os-selected-{name}.json", b"{}"))
        match = receipt == {"installed": installed["timestamp"], "count": installed["count"]}
        overlay = json.loads(image.get(STATE / f"slot-overlay-{name}.json", b"{}"))
        activation = info.get("activated", {}).get("timestamp")
        # Keep reversed dates distinct to exercise clock corrections.
        slots.append((info.get("status"), activation and activation < installed["timestamp"],
                      match, overlay.get("status")))
    journal = json.loads(image.get(STATE / "kernel-state.json", b"{}"))
    return (phase, status["booted"], order, tuple(slots), journal.get("state"),
            image.get(STATE / "activation-armed"))


def edges(phase, source, other):
    # Operations are legal only while the current device can request them.
    # A cut after the unlist flush retains the previous status; a second
    # boundary retains pending. A completed status save exposes a waiting OS.
    if phase in ("staged", "kernel-armed"):
        for op in ("pending", "failed", "complete", "before-post"):
            yield op, f"history_install {op}", "ready" if op in ("pending", "failed") else "waiting"
        if phase == "staged":
            yield "kernel-arm", 'bash "$ACTIVATE_SCRIPT" --arm', "kernel-armed"
    if phase in ("ready", "waiting"):
        for op in ("unlist", "pending", "failed", "complete", "same", "different", "before-post"):
            after = phase if op == "unlist" else "ready" if op in ("pending", "failed") else "waiting"
            yield op, f"history_install {op}", after
        yield "reboot", f"cut_boot {source}; cut_health; stage_recover", phase
        if phase == "ready":
            yield "kernel-stage", "stage_run", "staged"
        else:
            yield "arm-cut", 'bash "$ACTIVATE_SCRIPT" --arm', "armed"
    if phase in ("waiting", "armed", "staged"):
        for op in ("select", "selected-cut", "status-cut"):
            yield op, f"history_select {op}", "kernel" if phase == "staged" else "os"
    if phase in ("os", "kernel"):
        yield "boot", f"cut_boot {other}", phase + "-boot"
    if phase in ("os", "kernel", "os-boot", "kernel-boot"):
        if phase.endswith("-boot"):
            source, other = other, source
            yield "confirm", "cut_health; stage_recover", "ready"
        yield "rollback", f"history_rollback {other} {source}", "ready"


def probe(image, phase):
    root = F.parent / threading.current_thread().name
    expected = 0 if phase == "ready" else 75
    results = []
    for writer in ("cut_mirror", "stage_run"):
        source, _ = restore(image, root)
        result = run(writer, root=root)
        results.append(result.returncode)
        if result.returncode not in (0, 75):
            raise AssertionError((writer, result.returncode, result.stdout[-500:]))
        if result.returncode == 0 and run(f'[[ $(real_selector get-primary) == {source} ]]', root=root).returncode:
            return f"{writer} lost healthy slot"
    if results != [expected, expected]:
        return f"expected={expected} mirror={results[0]} stage={results[1]}"
    return None


def cut_phase(before, after, image, name, source, other, previous):
    """An uncommitted kernel write needs recovery, not an activation."""
    journal = json.loads(image.get(STATE / "kernel-state.json", b"{}"))
    order = dict(item.split(b"=", 1) for item in image[BOOT][4:].rstrip(b"\0").split(b"\0"))
    slots = order[b"BOOT_ORDER"].decode().split()
    primary = next(s for s in slots if int(order[f"BOOT_{s}_LEFT".encode()]))
    running = json.loads(image[F / "rauc.json"])["booted"]
    if name == "retire":
        assert image[BOOT] == previous[BOOT] and image[F / "rauc.json"] == previous[F / "rauc.json"]
        if before in ("staged", "kernel-armed") and journal.get("state") == "failed":
            return "ready"
        return before
    if name in ("complete", "same", "different", "pending", "failed", "before-post", "unlist"):
        assert slots == [source]
        # RAUC has returned from pre-install. The kernel is retired even
        # between mark-bad and the first change to the old OS status.
        if before in ("staged", "kernel-armed"):
            return "ready" if image[F / "rauc.json"] == previous[F / "rauc.json"] else after
        return before if image[F / "rauc.json"] == previous[F / "rauc.json"] else after
    if after == "staged":
        assert primary == running
        return "staged" if journal.get("state") == "staged" else "recover"
    if after in ("os", "kernel"):
        return before if primary == running else after
    if name == "confirm":
        return "recover"
    if name == "rollback":
        fallback = other if before.endswith("-boot") else source
        return "recover" if primary == fallback else before
    return after


def search(pool):
    start = time.monotonic()
    seed = snapshot()
    initial = facts(seed, "ready")
    images = {initial: seed}
    paths = {(initial, 1): ()}
    frontier = Counter({(initial, 1): 1})
    transitions, probes, failures = {}, {}, Counter()
    boundaries = {}
    cut_total = 0
    shortest = {}
    counts, examples = Counter(), {}
    total = 0
    for depth in range(1, DEPTH + 1):
        following = Counter()
        for (key, clock), weight in frontier.items():
            phase = key[0]
            image = images[key]
            source = key[1]
            other = "B" if source == "A" else "A"
            for name, command, after in [
                ("backward", "", phase), ("forward", "", phase), *edges(phase, source, other)
            ]:
                path = paths[key, clock] + (name,)
                step = {"backward": 0, "forward": 2}.get(name, clock)
                next_key = key
                if command:
                    # Same-version and ordinary completion execute identical fixture
                    # writes. Keep both histories, but replay the common edge once.
                    operation = "complete" if name == "same" else name
                    # With no old overlay, the modelled post-install unlink is
                    # a no-op. Exercise the cut separately whenever one exists.
                    if name == "before-post" and STATE / f"slot-overlay-{other}.json" not in image:
                        operation = "complete"
                    edge = key, operation, clock if operation in ("select", "selected-cut", "complete", "different", "before-post") else 1
                    if edge not in transitions:
                        result, saved, cuts = record(image, command, clock)
                        if result.returncode:
                            print("edge failed", path, result.returncode, result.stdout[-300:], flush=True)
                            transitions[edge] = None
                        else:
                            next_key = facts(saved, after)
                            images.setdefault(next_key, saved)
                            transitions[edge] = next_key
                        boundaries[edge] = []
                        for cut, retiring in cuts:
                            kind = cut_phase(phase, after, cut, "retire" if retiring else name, source, other, image)
                            identity = facts(cut, kind)
                            if identity not in probes:
                                if kind == "recover":
                                    running, _ = restore(cut)
                                    expected = (other if phase.endswith("-boot") else source) if name == "rollback" else running
                                    settled = run(f"cut_boot {expected}; cut_health; stage_recover")
                                    if settled.returncode:
                                        raise AssertionError((path, kind, settled.stdout[-500:]))
                                    cut, kind = snapshot(), "ready"
                                settled_key = facts(cut, kind)
                                if settled_key not in probes:
                                    probes[settled_key] = pool.submit(probe, cut, kind)
                                probes[identity] = probes[settled_key]
                            boundaries[edge].append(identity)
                    for index, identity in enumerate(boundaries[edge], 1):
                        cut_total += weight
                        counts[identity, True] += weight
                        examples.setdefault((identity, True), path + (f"cut-{index}",))
                    next_key = transitions[edge]
                total += weight
                if next_key is None:
                    error = f"cannot {name}"
                    failures[error] += weight
                    shortest.setdefault(error, path)
                    continue
                paths.setdefault((next_key, step), path)
                following[next_key, step] += weight
                if next_key not in probes:
                    probes[next_key] = pool.submit(probe, images[next_key], after)
                counts[next_key, False] += weight
                examples.setdefault((next_key, False), path)
        frontier = following
        print(f"depth={depth} sequences={total} cuts={cut_total} states={len(probes)} edges={len(transitions)} "
              f"seconds={time.monotonic()-start:.1f}", flush=True)
    for (key, cut), weight in counts.items():
        error = probes[key].result()
        if error:
            path = examples[key, cut]
            group = "cut" if cut else "command"
            if "pending" in path:
                group += "/pending"
            elif "rollback" in path:
                group += "/rollback"
            reason = f"{group} {error}"
            failures[reason] += weight
            shortest.setdefault(reason, path)
    print(f"history total={total+cut_total} failed={sum(failures.values())} seconds={time.monotonic()-start:.1f}")
    for reason, count in failures.items():
        print(f"{count} {reason}: {' '.join(shortest[reason])}")
    assert not failures, failures


if __name__ == "__main__":
    # One producer and three independent directories for destructive writer
    # probes. Both writers always start from the same saved prefix.
    for i in range(3):
        shutil.copytree(F, F.parent / f"probe_{i}", symlinks=True)
    with ThreadPoolExecutor(3, thread_name_prefix="probe") as pool:
        search(pool)
