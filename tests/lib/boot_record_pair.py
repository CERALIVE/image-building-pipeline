"""Boot record version 3: the reading rule, and a check of it within stated bounds.

The record is stored twice. The rule below says what every reader must decide from
the two copies. It is written from the design (ADR-0019), not from boot.scr.cmd or
ceralive-boot-state.sh, and then both of those real programs run against it.

Invariants. update-histories.py repeats them over the real update scripts.
  1. Never start a slot that is not listed or that may be half written.
  2. Never lose the last proven slot. It stays listed, and it is the last resort.
     "Proven" is the stored bit: passed a health check, and has not used up its
     attempts since while the other slot passed one.
  3. One bad copy never stops boot: missing, damaged, stale, cut or unwritable.
  4. The next update is not blocked once a write reaches both copies again.

Bounds. Selector: 4 orders, 4 counters per slot and 4 bit pairs, with a proven slot
listed. For each, both copies good, either one missing, older or one attempt behind,
and every cut of every selector write from there. Damaged bytes: 20 kinds on one
record. Failed selector writes: 30 records.
Linux tool: all six commands and every flush, on those records whose counters are 0, 1
or 3; then three records with a bad copy, and three with a write that does not hold;
then one selection with faults scheduled through a third write to catch an unsafe restore.
Only two writes may run (25 distinct sequences, at most two faults).
Also cut both writes of a same-boot cancel or retry after a failed flush, in both
copy orders, and fail the repair again before confirmation. Cut the retry of a
confirmation after a failed spare flush and a lost, completed or interrupted second write.
Not covered: arbitrary fault sequences or anything the simulator cannot
show (U-Boot's shell, its FAT driver, the card).
"""
import os
import struct
import subprocess
import sys
import tempfile
import threading
import zlib
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from itertools import product
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "mkosi/platform/boot/ceralive-boot-state.sh"
SIZE, TRIES, SLOTS = 4096, 3, ("A", "B")
PART = {"A": "rootfs_a|2", "B": "rootfs_b|3"}


class Record(NamedTuple):
    gen: int
    order: str
    left: tuple  # attempts (A, B)
    ok: tuple    # proven healthy (A, B)

    def slots(self):
        return self.order.split()

    def proven(self):
        return [s for s in self.slots() if self.ok[SLOTS.index(s)]]


def put(pair, slot, value):
    return tuple(value if s == slot else old for s, old in zip(SLOTS, pair))


def encode(r, version=3, **extra):
    fields = {"BOOT_A_LEFT": r.left[0], "BOOT_A_OK": r.ok[0], "BOOT_B_LEFT": r.left[1], "BOOT_B_OK": r.ok[1],
              "BOOT_GENERATION": r.gen, "BOOT_ORDER": r.order, "BOOT_STATE_VERSION": version, **extra}
    data = b"".join(f"{k}={v}".encode() + b"\0" for k, v in sorted(fields.items())).ljust(SIZE - 4, b"\0")
    return struct.pack("<I", zlib.crc32(data)) + data


def decode(data):
    """The record in these bytes, or None unless they are exactly what a writer makes."""
    try:
        fields = dict(item.split("=", 1) for item in data[4:].rstrip(b"\0").decode().split("\0"))
        r = Record(int(fields["BOOT_GENERATION"]), fields["BOOT_ORDER"],
                   (int(fields["BOOT_A_LEFT"]), int(fields["BOOT_B_LEFT"])),
                   (int(fields["BOOT_A_OK"]), int(fields["BOOT_B_OK"])))
    except (AttributeError, KeyError, TypeError, ValueError):
        return None
    valid = (r.gen > 0 and r.order in ("A", "B", "A B", "B A")
             and set(r.left) <= set(range(TRIES + 1)) and set(r.ok) <= {0, 1})
    return r if valid and encode(r) == data else None


def read(pair):
    """(index of the copy in use, record), or None when no copy can speak."""
    a, b = (data and decode(data) for data in pair)
    if not a or not b:
        return (0, a) if a else (1, b) if b else None
    if a.gen != b.gen:
        return (0, a) if a.gen > b.gen else (1, b)
    if (a.order, a.ok) != (b.order, b.ok):
        return None
    # Attempts only go down within a generation, so the lower copy is the newer one. It
    # must count as the copy in use: written first, one cut would give an attempt back.
    return (1, b) if any(y < x for x, y in zip(a.left, b.left)) else (0, a)


def torn(old, new):
    return (old or bytes(2))[:2].ljust(2, b"\0") + new[2:]


def written(old, new, fault):
    """The copy after a write. "noflush" (Linux only): the bytes show, but not durably."""
    return new if fault in (None, "noflush") else torn(old, new) if fault == "torn" else old


def power_on(pair, faults=(None, None)):
    """One start: (slot or None, was an attempt recorded, copies after, copies written)."""
    found = read(pair)
    if not found:
        return None, False, pair, ()
    use, r = found
    slot = next((s for s in r.slots() if r.left[SLOTS.index(s)]), None)
    order = ()
    if slot:
        new = encode(r._replace(left=put(r.left, slot, r.left[SLOTS.index(slot)] - 1)))
        order, after = (1 - use, use), list(pair)
        for i in order:
            after[i] = written(pair[i], new, faults[i])
        if new in after:
            return slot, True, tuple(after), order
        # An attempt that cannot be recorded must not start a trial: nothing would
        # ever end it. A proven slot needs no attempt, so read-only storage still boots.
        pair = tuple(after)
        if slot in r.proven():
            return slot, False, pair, order
    return next(iter(r.proven()), None), False, pair, order


def cuts(pair):
    """Every state one power cut can leave while the selector records an attempt."""
    _, _, after, order = power_on(pair)
    current = list(pair)
    for i in order:
        yield tuple(None if j == i else data for j, data in enumerate(current))
        current[i] = after[i]
        yield tuple(current)


def starts(pair):
    """Starts with no confirmation, up to and including the last resort."""
    while True:
        slot, counted, pair, _ = power_on(pair)
        yield slot, counted
        if not counted:
            return


def older(gen):
    """The worst stale copies: both slots listed, proven and with every attempt left."""
    return [encode(Record(gen, order, (TRIES, TRIES), (1, 1))) for order in ("A B", "B A")]


def one_bad_copy(pair):
    """The copies as they are, and every way one of them can be missing or stale."""
    yield pair
    if any(not data or not decode(data) for data in pair):
        return
    gen = min(decode(data).gen for data in pair) - 1
    for i, data in product((0, 1), (None, *older(gen))):
        yield tuple(data if j == i else good for j, good in enumerate(pair))


def check_starts(pair, allowed, proven):
    """Invariants 1 to 3 for repeated power pulls from here, with one bad copy."""
    for copies in one_bad_copy(pair):
        history = list(starts(copies))
        assert {slot for slot, _ in history} <= set(allowed), (history, allowed, list(map(decode_or_none, copies)))
        assert history[-1][0] in proven, (history, proven, list(map(decode_or_none, copies)))


def decode_or_none(data):
    return data and decode(data)


def every_record(gen=10):
    for order, a, b, x, y in product(("A", "B", "A B", "B A"), range(4), range(4), (0, 1), (0, 1)):
        yield Record(gen, order, (a, b), (x, y))


def reachable():
    """Every pair of copies the selector can meet, closed under cuts and power-ons."""
    queue = deque()
    for r in every_record():
        data = encode(r)
        if not r.proven():
            continue
        queue.extend(one_bad_copy((data, data)))
        for slot in SLOTS:
            if r.left[SLOTS.index(slot)] < TRIES:
                behind = encode(r._replace(left=put(r.left, slot, r.left[SLOTS.index(slot)] + 1)))
                queue.extend(((behind, data), (data, behind)))
    seen = set(queue)
    while queue:
        pair = queue.popleft()
        slot, counted, after, _ = power_on(pair)
        r = read(pair)[1]
        assert slot in r.slots(), (r, slot)
        assert counted or slot in r.proven(), (r, slot)
        for nxt in (after, *cuts(pair)):
            now = read(nxt)
            assert now, ("a cut lost both copies", r)
            assert (now[1].gen, now[1].order, now[1].ok) == (r.gen, r.order, r.ok)
            assert all(new <= old for new, old in zip(now[1].left, r.left)), "an attempt came back"
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
    return seen


def damaged(good):
    """Bytes a reader must not trust, whatever the other copy says."""
    r = decode(good)
    flip = lambda at: good[:at] + bytes([good[at] ^ 0x10]) + good[at + 1:]  # noqa: E731
    v2 = b"BOOT_A_LEFT=3\0BOOT_B_LEFT=3\0BOOT_ORDER=A B\0BOOT_STATE_VERSION=2\0".ljust(SIZE - 4, b"\0")
    return {
        "empty": b"", "short": good[:100], "one byte short": good[:-1], "one byte long": good + b"\0",
        "data bit": flip(16), "checksum bit": flip(1), "padding bit": flip(SIZE - 1),
        "zeroes": bytes(SIZE), "erased": b"\xff" * SIZE,
        "text record": b"BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n",
        "version 2": struct.pack("<I", zlib.crc32(v2)) + v2,
        "other version": encode(r, version=4), "foreign variable": encode(r, bootcmd="reset"),
        "no generation": encode(r, BOOT_GENERATION=""), "zero generation": encode(r, BOOT_GENERATION=0),
        "generation text": encode(r, BOOT_GENERATION="x9"),
        "unknown slot": encode(r, BOOT_ORDER="C"), "repeated slot": encode(r, BOOT_ORDER="A A"),
        "attempts": encode(r, BOOT_A_LEFT=4), "proven bit": encode(r, BOOT_B_OK=2),
    }


class Selector:
    """The real boot.scr.cmd in the repository's simulator, one shell per thread."""

    LOOP = 'source "$1"; boot_scr_codec; while IFS= read -r dir; do boot_scr_run "$dir" "$dir/result"; echo done; done'

    def __init__(self, work):
        self.work, self.local, self.shells = work, threading.local(), []

    def shell(self):
        if not hasattr(self.local, "shell"):
            self.local.shell = subprocess.Popen(
                ["bash", "-c", self.LOOP, "_", str(ROOT / "tests/lib/boot-scr-sim.sh")],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1, cwd=ROOT)
            self.shells.append(self.local.shell)
        return self.local.shell

    def __call__(self, pair, faults=(None, None)):
        with tempfile.TemporaryDirectory(dir=self.work) as folder:
            fat = Path(folder)
            knobs = "".join(f"CERA_FATWRITE_{i}={f}\n" for i, f in enumerate(faults, 1) if f)
            (fat / "faults").write_text(knobs)
            (fat / "cera_board.env").write_text("console=ttyS2,1500000\nfdtfile=x.dtb\n")
            save(fat, pair)
            shell = self.shell()
            shell.stdin.write(f"{fat}\n")
            assert shell.stdout.readline() == "done\n", "the simulator stopped"
            text = lambda name: (fat / name).read_text() if (fat / name).exists() else ""  # noqa: E731
            assert not text("result.unchecked"), text("result.unchecked")
            order = tuple(int(line.split()[0][-1]) - 1 for line in text("result.writes").splitlines())
            return text("result").strip(), order, load(fat), text("result.log")

    def close(self):
        for shell in self.shells:
            shell.stdin.close()
            shell.wait()


def save(folder, pair):
    for i, data in enumerate(pair, 1):
        if data == "dead":
            (folder / f"boot_state.{i}").mkdir()
        elif data is not None:
            (folder / f"boot_state.{i}").write_bytes(data)


def load(folder):
    files = [folder / f"boot_state.{i}" for i in (1, 2)]
    return tuple("dead" if f.is_dir() else f.read_bytes() if f.exists() else None for f in files)


def check_selector(selector, pair, faults=(None, None)):
    slot, _, after, order = power_on(pair, faults)
    want = "ABORTED"
    if slot:
        r = read(pair)[1]
        first = next((s for s in r.slots() if r.left[SLOTS.index(s)]), None)
        left = put(r.left, first, r.left[SLOTS.index(first)] - 1) if first else r.left
        want = "|".join(map(str, (slot, PART[slot], r.order, *left)))
    result, writes, files, log = selector(pair, faults)
    assert (result, writes, files) == (want, order, after), \
        f"{list(map(decode_or_none, pair))} {faults}: got {result} {writes}, want {want} {order}\n{log}"


def change(r, verb, slot, one_unreadable):
    """The record a command must write, or None when it must refuse."""
    others = [s for s in r.slots() if s != slot]
    if verb == "good":
        # The other slot used up its attempts without passing a health check, so it may
        # have broken since it last passed one: it is no longer a last resort.
        ok = tuple(1 if s == slot else 0 if r.left[j] == 0 else r.ok[j] for j, s in enumerate(SLOTS))
        new = r._replace(order=r.order if slot in r.slots() else f"{r.order} {slot}",
                         left=put(r.left, slot, TRIES), ok=ok)
    elif verb == "bad":
        new = r._replace(order=" ".join(others), left=put(r.left, slot, 0), ok=put(r.ok, slot, 0))
    else:
        new = r._replace(order=" ".join([slot, *others]), left=put(r.left, slot, TRIES), ok=put(r.ok, slot, 0))
    return new._replace(gen=r.gen + 1 + one_unreadable) if new.proven() else None


def tool_env(work, base, faults=()):
    path = f"{work}/shims:{os.environ['PATH']}"
    if faults:
        path = f"{work}/faults:{path}"
    return {**os.environ, "CERALIVE_BOOT_STATE_FILE": str(base / "fat/boot_state"), "PATH": path,
            "FLUSH_LOG": str(base / "log"), **{f"FAULT_{i}": f or "" for i, f in enumerate(faults, 1)}}


ARGS = {"good": ("set-state", "good"), "bad": ("set-state", "bad"), "primary": ("set-primary",)}


def arguments(verb, slot):
    return [ARGS[verb][0], slot, *ARGS[verb][1:]]


def check_tool_faults(work, pair, faults, verb, slot):
    """One command while a copy that still reads refuses, loses, tears or never flushes
    its writes. Restore a failed selection only if the spare write failed.
    Otherwise the spare keeps the selection even if the copy in use still reads back.
    A failed removal may take the slot off the list, never put one on it."""
    use, r = read(pair)
    spare, after, new = 1 - use, list(pair), change(r, verb, slot, False)
    done = []
    for i in (spare, use) if new else ():
        after[i] = written(after[i], encode(new), faults[i])
        done.append(not faults[i])
        if not done[-1] and verb != "good":
            break
    success = len(done) == 2 and (all(done) or verb == "good" and any(done))
    restored = new and verb == "primary" and faults[spare]
    if restored:
        after[spare] = written(after[spare], encode(r._replace(gen=new.gen + 1)), faults[spare])
    with tempfile.TemporaryDirectory(dir=work) as folder:
        base = Path(folder)
        (base / "fat").mkdir()
        (base / "log").mkdir()
        save(base / "fat", pair)
        run = subprocess.run(["bash", str(TOOL), *arguments(verb, slot)], capture_output=True, text=True, timeout=60,
                             env=tool_env(work, base, faults))
        where = f"{r} {faults} {verb} {slot}: rc={run.returncode} {run.stderr}"
        assert (run.returncode == 0) == success, where
        assert load(base / "fat") == tuple(after), f"{where} left {list(map(decode_or_none, load(base / 'fat')))}"
    left = read(tuple(after))[1]
    if restored:
        assert left[1:] == r[1:], where
        assert [s for s, _ in starts(tuple(after))] == [s for s, _ in starts(pair)], where
    elif new and not success and verb == "primary":
        assert left == new and "can take effect at the next start" in run.stderr, where
    elif not success:
        assert left[1:] in (r[1:], new[1:]) if new else left == r, where


def check_undo(work, sequence):
    """A selection with a fault scheduled for its Nth record write: (N, fault) pairs, where
    the fault fails, is lost, is torn or is never flushed. A schedule may name writes that
    never run. With one fault, the old slot starts if the spare write failed and the new
    slot starts if the write to the copy in use failed. Whenever the new
    selection is what a reader now finds, the error must say that it can take effect.
    Returns the (N, fault) of every write that ran."""
    pair = (encode(Record(10, "A", (3, 0), (1, 0))),) * 2
    use, r = read(pair)
    new, faults, after, calls = change(r, "primary", "B", False), dict(sequence), list(pair), [0]

    def put(i, record):
        calls[0] += 1
        after[i] = written(after[i], encode(record), faults.get(calls[0]))
        return not faults.get(calls[0])

    spare_ok = put(1 - use, new)
    success = spare_ok and put(use, new)
    if not spare_ok:
        put(1 - use, r._replace(gen=new.gen + 1))
    with tempfile.TemporaryDirectory(dir=work) as folder:
        base = Path(folder)
        (base / "fat").mkdir()
        (base / "log").mkdir()
        save(base / "fat", pair)
        env = {**tool_env(work, base, (None, None)), "FAULT_SEQ": " ".join(f"{n}:{f}" for n, f in sequence)}
        run = subprocess.run(["bash", str(TOOL), "set-primary", "B"], capture_output=True, text=True, timeout=60, env=env)
        where = f"faults {sequence}: rc={run.returncode} {run.stderr}"
        assert (run.returncode == 0) == success, where
        actual = load(base / "fat")
        if spare_ok and faults.get(2) == "noflush":
            # After a cut, the copy that looked complete in cache can be torn.
            # A third write (even an unflushed restore) would risk the only flushed copy.
            cut = list(actual)
            cut[use] = torn(pair[use], actual[use])
            assert read(cut) == (1 - use, new), f"{where}: lost the flushed selection after a cut"
        assert int((base / "log.calls").read_text()) == calls[0], where
        assert actual == tuple(after), f"{where} left {list(map(decode_or_none, actual))}"
    ran = tuple((n, faults.get(n)) for n in range(1, calls[0] + 1))
    hit = [step for step in ran if step[1]]
    state = read(tuple(after))
    assert state, f"{where}: no good copy left"
    if len(hit) == 1:
        assert state[1][1:] == (r if hit[0][0] == 1 else new)[1:], where
    if state[1][1:] == new[1:] and not success:
        assert "can take effect at the next start" in run.stderr, where
    return ran


def check_next_write(work, selector, verb, use):
    """A failed selection, then a cancel or retry without a restart or writeback."""
    old = Record(10, "A", (3, 0), (1, 0))
    trial = change(old, "primary", "B", False)
    final = change(trial, verb, "B", False)
    with tempfile.TemporaryDirectory(dir=work) as folder:
        base = Path(folder)
        fat = base / "fat"
        fat.mkdir()
        (base / "log").mkdir()
        save(fat, (encode(old._replace(gen=old.gen - use)), encode(old)))
        env = tool_env(work, base, put((None, None), SLOTS[use], "noflush"))
        run = subprocess.run(["bash", str(TOOL), "set-primary", "B"], env=env,
                             capture_output=True, text=True, timeout=60)
        assert run.returncode == 1 and "can take effect at the next start" in run.stderr, run.stderr
        cache = load(fat)
        assert cache == (encode(trial),) * 2
        media = list(cache)
        media[use] = torn(encode(old), cache[use])
        check_selector(selector, tuple(media))
        assert read(media) == (1 - use, trial)

        check_retry_cuts(selector, base, media, arguments(verb, "B"), final)


def check_retry_cuts(selector, base, media, args, final):
    """Tear each actual overwrite before its final sync, leaving the peer on the card."""
    cache = load(base / "fat")
    log = base / "next"
    log.mkdir()
    env = {**tool_env(selector.work, base), "FLUSH_LOG": str(log)}
    subprocess.run(["bash", str(TOOL), *args], env=env, check=True, timeout=60)
    assert load(base / "fat") == (encode(final),) * 2
    for step, expected in enumerate((read(media)[1], final)):
        image = load(log / str(2 * step + 1))
        (i,) = [j for j in range(2) if image[j] != cache[j]]
        cut = list(media)
        cut[i] = torn(media[i], image[i])
        result = selector(tuple(cut))[0]
        assert read(cut) == (1 - i, expected), (args, step, i, result)
        assert result.split("|")[0] == expected.slots()[0], (args, step, result)
        media[i], cache = image[i], image


def check_confirm_retry(selector, use, second):
    """The spare flush fails. Protect the other copy whether its write lands or not."""
    old = Record(10, "A", (3, 0), (1, 0))
    pair = (encode(old._replace(gen=10 - use)), encode(old))
    spare = 1 - use
    with tempfile.TemporaryDirectory(dir=selector.work) as folder:
        base = Path(folder)
        fat = base / "fat"
        fat.mkdir()
        (base / "log").mkdir()
        save(fat, pair)
        faults = ("noflush", second) if use else (second, "noflush")
        env = tool_env(selector.work, base, faults)
        args = arguments("good", "A")
        run = subprocess.run(["bash", str(TOOL), *args], env=env, capture_output=True, text=True, timeout=60)
        assert run.returncode == {"lost": 1, "stop": -9, None: 0}[second], run.stderr
        assert f"boot_state.{spare + 1} did not read back" in run.stderr, run.stderr
        cache = load(fat)
        confirmed = old._replace(gen=11)
        assert cache[spare] == encode(confirmed)
        assert cache[use] == (pair[use] if second == "lost" else encode(confirmed))
        assert load(base / "log/1") == cache
        media = list(cache)
        media[spare] = torn(pair[spare], cache[spare])
        assert read(media) == (use, old if second == "lost" else confirmed)
        check_retry_cuts(selector, base, media, args, old._replace(gen=12))


def check_readonly_hint(selector, use):
    """Refuse selection before the first write, even with a matching hint."""
    old = Record(10, "A", (3, 0), (1, 0))
    pair = (encode(old._replace(gen=10 - use)), encode(old))
    with tempfile.TemporaryDirectory(dir=selector.work) as folder:
        base = Path(folder)
        fat = base / "fat"
        fat.mkdir()
        (base / "log").mkdir()
        save(fat, pair)
        # A failed removal leaves a real matching hint without changing either file.
        faults = ("fail", None) if use else (None, "fail")
        run = subprocess.run(["bash", str(TOOL), "set-state", "B", "bad"], capture_output=True,
                             env=tool_env(selector.work, base, faults), timeout=60)
        assert run.returncode == 1 and load(fat) == pair, run.stderr
        hint = fat / "boot_state.suspect"
        before = hint.read_bytes()
        hint.chmod(0o444)
        # A root test runner can otherwise write a mode-0444 file.
        prefix = ["setpriv", "--bounding-set=-dac_override"] if os.geteuid() == 0 else []
        env = {**tool_env(selector.work, base, (None, None)), "FAULT_SEQ": "3:fail"}
        run = subprocess.run([*prefix, "bash", str(TOOL), "set-primary", "B"], env=env,
                             capture_output=True, text=True, timeout=60)
        after = load(fat)
        result = selector(after)[0]
        assert after == pair and result.split("|")[0] == "A", (use, result, run.stderr)
        assert run.returncode == 1 and f"cannot write {hint}" in run.stderr, run.stderr
        assert hint.read_bytes() == before and not (base / "log.calls").exists()


def check_repeated_failure(work):
    """A newer cached cancellation must not let confirmation overwrite the durable trial."""
    with tempfile.TemporaryDirectory(dir=work) as folder:
        base = Path(folder)
        fat = base / "fat"
        fat.mkdir()
        (base / "log").mkdir()
        save(fat, (encode(Record(10, "A", (3, 0), (1, 0))),) * 2)
        env = tool_env(work, base, ("noflush", None))
        trial = encode(Record(11, "B A", (3, 3), (1, 0)))
        for verb, slot in (("primary", "B"), ("bad", "B"), ("good", "A")):
            run = subprocess.run(["bash", str(TOOL), *arguments(verb, slot)], env=env,
                                 capture_output=True, text=True, timeout=60)
            assert run.returncode == 1 and "boot_state.1 did not read back" in run.stderr, run.stderr
            assert load(fat)[1] == trial, (verb, "overwrote the last flushed copy")
        assert {p.name for p in (base / "log").iterdir()} == {"0", "1"}
        subprocess.run(["bash", str(TOOL), "set-state", "B", "bad"], env=tool_env(work, base),
                       check=True, timeout=60)
        assert load(fat) == (encode(Record(14, "A", (3, 0), (1, 0))),) * 2


def check_tool(work, pair, verb, slot):
    """One real ceralive-boot-state command: exit status, bytes, order and every cut."""
    readable = tuple(None if data == "dead" else data for data in pair)
    use, r = read(readable)
    bad = [i for i in (0, 1) if not decode_or_none(readable[i])]
    dead = [i for i in (0, 1) if pair[i] == "dead"]
    new = change(r, verb, slot, bool(bad))
    # A slot counts as removed or selected only in both copies. A healthy slot may be
    # confirmed in one, so a bad copy cannot use up a healthy system's attempts.
    refused = new is None or (dead and verb != "good")
    after = pair if refused else tuple("dead" if i in dead else encode(new) for i in (0, 1))
    args = arguments(verb, slot)
    with tempfile.TemporaryDirectory(dir=work) as folder:
        base = Path(folder)
        (base / "fat").mkdir()
        (base / "log").mkdir()
        save(base / "fat", pair)
        done = subprocess.run(["bash", str(TOOL), *args], capture_output=True, text=True, timeout=60,
                              env=tool_env(work, base))
        where = f"{list(map(decode_or_none, readable))} dead={dead} {args}: {done.stderr}"
        assert bool(done.returncode) == bool(refused), where
        assert load(base / "fat") == after, where
        images = [load(folder) for folder in sorted((base / "log").iterdir(), key=lambda p: int(p.name))]
    # Between flushes a cut may leave the copy being written torn. The other copy must
    # still hold the old record, or the new one already.
    current, changed = pair, []
    for image in images:
        for i in (0, 1):
            if image[i] == current[i]:
                continue
            changed.append(i)
            # An unwritable copy is the one fault: tearing the other would be a second.
            for data in (image[i],) if dead else (None, image[i]):
                state = read(tuple(data if j == i else good for j, good in enumerate(
                    None if c == "dead" else c for c in current)))
                assert state and state[1] in (r, new), where
        current = image
    if not refused:
        assert current == after, f"finished before the last flush: {where}"
        assert changed == [i for i in (1 - use, use) if i not in dead], f"write order {changed}: {where}"


# Linux write faults on a copy that still reads: FAULT_1 and FAULT_2. The sync stand-in
# records what each flush would make durable. It does not flush: no case cuts real power.
DD = """#!/bin/bash
case "$*" in *boot_state.1*) fault=${FAULT_1:-} ;; *boot_state.2*) fault=${FAULT_2:-} ;; esac
# FAULT_SEQ="2:torn 3:fail": the Nth record write of the command gets that fault instead.
if [[ -n ${FAULT_SEQ:-} ]]; then
  n=$(( $(cat "$FLUSH_LOG.calls" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FLUSH_LOG.calls"
  fault=; for item in $FAULT_SEQ; do [[ ${item%%:*} != "$n" ]] || fault=${item#*:}; done
fi
case "${fault:-}" in
  fail) exit 1 ;;
  lost) exec cat >/dev/null ;;
  torn) exec /usr/bin/dd "$@" bs=1 skip=2 seek=2 ;;
esac
exec /usr/bin/dd "$@"
"""
SHIM = """#!/bin/bash
# With FAULT_SEQ, a never-flushed fault belongs to the record write in progress.
if [[ -n ${FAULT_SEQ:-} ]]; then
  for item in $FAULT_SEQ; do [[ $item != "$(cat "$FLUSH_LOG.calls"):noflush" ]] || exit 1; done
fi
case "$*" in
  *boot_state.1) [[ ${FAULT_1:-} != noflush ]] || exit 1 ;;
  *boot_state.2) [[ ${FAULT_2:-} != noflush ]] || exit 1 ;;
esac
shopt -s nullglob
file=$1
set -- "$FLUSH_LOG"/*
mkdir "$FLUSH_LOG/$#"
cp -a "${CERALIVE_BOOT_STATE_FILE}".[12] "$FLUSH_LOG/${#}/" || exit 1
# Interrupt the tool after device flush, before it can update any bookkeeping.
case "$file" in
  *boot_state.1) if [[ ${FAULT_1:-} == stop ]]; then kill -KILL "$PPID"; fi ;;
  *boot_state.2) if [[ ${FAULT_2:-} == stop ]]; then kill -KILL "$PPID"; fi ;;
esac
"""


LINUX_FAULTS = ("fail", "lost", "torn", "noflush")


def main():
    pairs = reachable()
    for r in every_record():
        if r.proven():
            check_starts((encode(r), encode(r)), r.slots(), r.proven())
    # Records no writer makes: the selector still spends attempts, then stops.
    pairs |= {copies for r in every_record() if not r.proven()
              for copies in ((encode(r),) * 2, (None, encode(r)), (encode(r), None))}
    top = Record(10**15 - 1, "A B", (3, 3), (1, 1))
    pairs |= {(encode(top), encode(top._replace(gen=top.gen - 1, order="B A"))),
              (encode(top), encode(top._replace(order="B A"))), (None, None)}

    good = encode(Record(10, "B A", (2, 3), (1, 0)))
    broken = damaged(good)
    broken_pairs = [copies for bad in broken.values() for copies in ((bad, good), (good, bad), (bad, bad))]

    few = [r for r in every_record() if r.proven() and r.left in ((3, 3), (1, 0), (0, 2))]
    faults = [(f, None) for f in ("fail", "lost", "torn")] + [(None, f) for f in ("fail", "lost", "torn")] + \
             [(f, f) for f in ("fail", "lost", "torn")]
    faulty = [((encode(r),) * 2, f) for r, f in product(few, faults)]

    commands = [(verb, slot) for verb in ("good", "bad", "primary") for slot in SLOTS]
    equal = [((encode(r),) * 2, *command) for r, command in product(
        [r for r in every_record() if r.proven() and set(r.left) <= {0, 1, 3}], commands)]
    shaped = []
    for r in (Record(10, "A B", (3, 2), (1, 1)), Record(10, "B A", (3, 0), (1, 0)), Record(10, "A", (2, 0), (1, 0))):
        data, stale = encode(r), older(9)[1]
        behind = encode(r._replace(left=put(r.left, "A", 3)))
        for bad in (None, "dead", stale, behind, broken["data bit"], broken["short"], broken["one byte long"]):
            shaped += [(copies, *command) for copies, command in product(((bad, data), (data, bad)), commands)]

    # Linux: one copy that still reads but does not take a write, for every command.
    stuck = [((encode(r),) * 2, fault, *command) for r in (
        Record(10, "A", (3, 0), (1, 0)), Record(10, "A B", (3, 2), (1, 1)), Record(10, "B A", (3, 1), (1, 0)))
        for fault in [(f, None) for f in LINUX_FAULTS] + [(None, f) for f in LINUX_FAULTS] for command in commands]

    # Include faults on a forbidden third write so a restore cannot hide behind a failed write.
    undo = [tuple((n, f) for n, f in zip((1, 2, 3), kinds) if f)
            for kinds in product((None, *LINUX_FAULTS), repeat=3) if any(kinds)]

    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        for name, text in (("shims/sync", SHIM), ("faults/dd", DD)):
            (work / name).parent.mkdir()
            (work / name).write_text(text)
            (work / name).chmod(0o755)
        selector = Selector(work)
        with ThreadPoolExecutor(4) as pool:
            jobs = [pool.submit(check_selector, selector, pair) for pair in sorted(pairs, key=repr)]
            jobs += [pool.submit(check_selector, selector, pair) for pair in broken_pairs]
            jobs += [pool.submit(check_selector, selector, *case) for case in faulty]
            jobs += [pool.submit(check_tool, work, *case) for case in equal + shaped]
            jobs += [pool.submit(check_tool_faults, work, *case) for case in stuck]
            followups = [pool.submit(check_next_write, work, selector, verb, use)
                         for verb, use in product(("bad", "primary"), (0, 1))]
            jobs += followups
            confirmations = [pool.submit(check_confirm_retry, selector, use, second)
                             for use, second in product((0, 1), ("lost", "stop", None))]
            jobs += confirmations
            jobs += [pool.submit(check_readonly_hint, selector, use) for use in (0, 1)]
            jobs.append(pool.submit(check_repeated_failure, work))
            undo_jobs = [pool.submit(check_undo, work, sequence) for sequence in undo]
            jobs += undo_jobs
            failures = [str(job.exception()) for job in jobs if job.exception()]
            ran = {job.result() for job in undo_jobs if not job.exception()}
        selector.close()
    most = max((sum(1 for _, fault in steps if fault) for steps in ran), default=0)
    print(f"boot record: selector {len(pairs)} copies, {len(broken_pairs)} damaged, {len(faulty)} write faults; "
          f"tool {len(equal)} commands, {len(shaped)} with one bad copy, {len(stuck)} write faults, "
          f"{len(undo)} fault schedules of a selection ({len(ran)} distinct, at most {most} faults); "
          f"{2 * len(followups)} selection follow-up cuts, {2 * len(confirmations)} confirmation retry cuts, "
          f"2 read-only hints, repeated repair failure; {len(failures)} failed")
    for failure in failures[:5]:
        print("FAIL", failure)
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
