"""Breadth-first search over legal update commands, not arbitrary file edits.

Each edge runs the device scripts on a saved fixture. The oracle tracks which
operation is in flight independently of the admission decision. Merge prefixes
only by the facts used at the next decision, not by raw UUIDs or wall times.

At every cut it also checks the invariants of boot_record_pair.py: which slots may
start after repeated power pulls, and which one is the last resort, with either copy
of the boot record torn, missing or stale. The writer probes start from one bad copy.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import boot_record_pair as boot_record  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
F = Path(os.environ["FIXTURE"])
STATE = F / "state"
BOOT = {f"boot_state.{i}": F / f"boot/boot_state.{i}" for i in (1, 2)}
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


def snapshot(root=F):
    names = [*(f"boot/{name}" for name in BOOT), "rauc.json", "cmdline", "boot-id",
             *(f"state/{p.name}" for p in (root / "state").iterdir())]
    return {F / name: (root / name).read_bytes().replace(bytes(root), bytes(F))
            for name in names if (root / name).is_file()}


def copies(image):
    return tuple(image.get(p) for p in BOOT.values())


def with_copies(image, pair):
    image = {p: data for p, data in image.items() if p not in BOOT.values()}
    return image | {p: data for p, data in zip(BOOT.values(), pair) if data is not None}


def spoil(image, turn):
    """One bad copy, rotating over the two copies and the kinds of damage."""
    pair = copies(image)
    use, current = boot_record.read(pair)
    # When a cut left the copies apart, only the older one is a single fault: losing
    # the newer one takes the device back to before the cut, which is a cut of its own.
    victim = turn % 2 if pair[0] == pair[1] else 1 - use
    good = pair[1 - victim]
    stale = boot_record.older(max(current.gen - 1, 1))[0] if current.gen > 1 else None
    bad = (pair[victim], None, good[:9] + bytes([good[9] ^ 1]) + good[10:], good[:100], stale)[turn // 2 % 5]
    return with_copies(image, tuple(bad if i == victim else data for i, data in enumerate(pair)))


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
            cut = {BOOT.get(p.name, F / p.relative_to(base)): p.read_bytes()
                   for p in files if p.is_file() and ".tmp." not in p.name}
            cuts.append((cut, base.name.partition(".")[0]))
        return result, saved, cuts


def restore(image, root=F):
    for p in [*(root / "state").iterdir(), *(root / "boot" / name for name in BOOT)]:
        if p.is_file() and F / p.relative_to(root) not in image:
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


def facts(image, phase, kept):
    """The decision inputs. `kept`: the other slot still holds a proven system."""
    status = json.loads(image[F / "rauc.json"])
    # Keep order, counters and proven bits, not the generation.
    order = boot_record.read(copies(image))[1][1:]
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
            image.get(STATE / "activation-armed"), kept)


def admission(phase, name, kept, writing, running):
    """(slots that may start, slots that may be the last resort), from the story alone."""
    other = "B" if running == "A" else "A"
    healthy, target = (other, running) if phase.endswith("-boot") else (running, other)
    if writing:
        return {healthy}, {healthy}
    proven = {healthy, target} if kept or name == "confirm" else {healthy}
    selected = phase.startswith(("os", "kernel")) and phase != "kernel-armed"
    trial = selected or name in ("select", "selected-cut", "status-cut")
    return proven | ({target} if trial else set()), proven


def check_record(start, cuts, saved, phase, name, kept, after):
    """Every flush of one command, the torn copy just before it, and its final state."""
    running = json.loads(start[F / "rauc.json"])["booted"]
    before, writing, checked = copies(start), False, 0
    contents = {}
    for image, kind in [(start, "start"), *cuts, (saved, "end")]:
        writing = writing or kind == "writing"
        pair = copies(image)
        may_start, proven = admission(phase, name, kept, writing, running)
        changed = [i for i in (0, 1) if pair[i] != before[i]]
        assert len(changed) < 2 or kind == "end" and not cuts, "both copies changed between two flushes"
        for i in changed:
            boot_record.check_starts(tuple(None if j == i else data for j, data in enumerate(before)), may_start, proven)
        if kind == "end":
            running = json.loads(image[F / "rauc.json"])["booted"]
            may_start, proven = admission(after, "", keeps(name, kept), False, running)
        boot_record.check_starts(pair, may_start, proven)
        checked += 1 + len(changed)
        for record in filter(None, map(boot_record.decode_or_none, pair)):
            assert contents.setdefault(record.gen, record[1::2]) == record[1::2], "one generation, two contents"
        before = pair
    return checked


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
        # From a trial that ran, also pull the power until the fallback has no attempts.
        drain = " drain" if phase.endswith("-boot") else ""
        yield "rollback", f"history_rollback {other} {source}{drain}", "ready"


def keeps(name, kept):
    """Does the slot that is not running hold a proven system after this command?"""
    return name == "confirm" or kept and name in ("reboot", "arm-cut", "kernel-arm")


def recover(image, turn, expected, path):
    """The next start and its health check finish a kernel write that was cut."""
    root = F.parent / threading.current_thread().name
    restore(spoil(image, turn), root)
    settled = run(f"cut_boot {expected}; cut_health; stage_recover", root=root)
    if settled.returncode:
        raise AssertionError((path, "recover", settled.stdout[-500:]))
    return snapshot(root)


def probe(image, phase, turn):
    image = spoil(image, turn)
    root = F.parent / threading.current_thread().name
    expected = 0 if phase == "ready" else 75
    results = []
    for writer in ("cut_mirror", "stage_run"):
        source, _ = restore(image, root)
        result = run(writer, root=root)
        results.append(result.returncode)
        if result.returncode not in (0, 75):
            raise AssertionError((writer, result.returncode, result.stdout[-500:]))
        if result.returncode == 0:
            first, second = ((root / "boot" / name).read_bytes() for name in BOOT)
            record = boot_record.decode(first)
            both = record and record.order.split() == [source, "B" if source == "A" else "A"] and record.ok == (1, 1)
            alone = record and record.order == source and record.proven() == [source]
            if first != second or not (both if writer == "cut_mirror" else alone):
                return f"{writer} left {record}"
            if run(f'[[ $(real_selector get-primary) == {source} ]]', root=root).returncode:
                return f"{writer} lost healthy slot"
    if results != [expected, expected]:
        return f"expected={expected} mirror={results[0]} stage={results[1]}"
    return None


def cut_phase(before, after, image, name, source, other, previous):
    """An uncommitted kernel write needs recovery, not an activation."""
    journal = json.loads(image.get(STATE / "kernel-state.json", b"{}"))
    slots = boot_record.read(copies(image))[1].slots()
    primary = boot_record.power_on(copies(image))[0]
    running = json.loads(image[F / "rauc.json"])["booted"]
    if name == "retire":
        assert copies(image) == copies(previous) and image[F / "rauc.json"] == previous[F / "rauc.json"]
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
    initial = facts(seed, "ready", True)
    images = {initial: seed}
    paths = {(initial, 1): ()}
    frontier = Counter({(initial, 1): 1})
    transitions, probes, recoveries, failures = {}, {}, {}, Counter()
    boundaries = {}
    cut_total = record_checks = 0
    shortest = {}
    counts, examples = Counter(), {}
    total = 0
    for depth in range(1, DEPTH + 1):
        following = Counter()
        for (key, clock), weight in frontier.items():
            phase, kept = key[0], key[-1]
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
                            next_key = facts(saved, after, keeps(name, kept))
                            images.setdefault(next_key, saved)
                            transitions[edge] = next_key
                            record_checks += check_record(image, cuts, saved, phase, name, kept, after)
                        boundaries[edge] = []
                        for cut, flush in cuts:
                            if flush == "writing":
                                continue
                            kind = cut_phase(phase, after, cut, "retire" if flush == "retire" else name, source, other, image)
                            identity = facts(cut, kind, False)[:-1]
                            if identity not in probes and identity not in recoveries:
                                turn = len(probes) + len(recoveries)
                                if kind == "recover":
                                    running = json.loads(cut[F / "rauc.json"])["booted"]
                                    expected = (other if phase.endswith("-boot") else source) if name == "rollback" else running
                                    recoveries[identity] = pool.submit(recover, cut, turn, expected, path)
                                else:
                                    probes[identity] = pool.submit(probe, cut, kind, turn)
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
                identity = next_key[:-1]
                if identity not in probes:
                    probes[identity] = pool.submit(probe, images[next_key], after, len(probes) + len(recoveries))
                counts[identity, False] += weight
                examples.setdefault((identity, False), path)
        for identity, job in recoveries.items():
            settled = facts(job.result(), "ready", False)[:-1]
            if settled not in probes:
                probes[settled] = pool.submit(probe, job.result(), "ready", len(probes))
            probes[identity] = probes[settled]
        recoveries.clear()
        frontier = following
        print(f"depth={depth} sequences={total} cuts={cut_total} states={len(probes)} edges={len(transitions)} "
              f"record checks={record_checks} "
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
    # One producer and three independent directories for recoveries and destructive
    # writer probes. Both writers always start from the same saved prefix.
    for i in range(3):
        shutil.copytree(F, F.parent / f"probe_{i}", symlinks=True)
    with ThreadPoolExecutor(3, thread_name_prefix="probe") as pool:
        search(pool)
