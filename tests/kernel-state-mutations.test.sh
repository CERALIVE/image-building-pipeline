#!/bin/bash
# Real producer bytes and real Bash admission functions. Only the host-side
# generator uses Python. One persistent shell keeps the byte sweep bounded.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" == --reader ]]; then
  export CERALIVE_UPDATE_STATE_DIR="$2" CERALIVE_HEALTHCHECK_BOOT_ID_FILE="$2/boot-id"
  export CERALIVE_DPKG_STATUS_FILE="$2/status" CERALIVE_OS_RELEASE_FILE="$2/os-release"
  export CERALIVE_BOOT_STATE_FILE="$2/boot-state"
  source "$REPO/mkosi/runtime/ceralive-slot-sync.sh"
  declare -A receipt_fields=()
  while read -r name; do
    file="$2/$name"
    case "$name" in
      kernel-state.json)
        kernel_load_state "$2" || { echo rejected; continue; }
        kernel_overlay_matches "$2/slot-overlay-$KERNEL_TARGET.json" pending || { echo inconsistent; continue; } ;;
      slot-overlay-?.json)
        kernel_load_overlay "$file" || { echo rejected; continue; }
        kernel_overlay_matches "$file" pending || { echo inconsistent; continue; } ;;
      kernel-quarantine.json)
        kernel_load_quarantine "$file" || { echo rejected; continue; }
        kernel_load_state "$2" || { echo inconsistent; continue; } ;;
      healthy-state.json)
        read_healthy_state "$file" receipt_fields || { echo rejected; continue; }
        [[ "${receipt_fields[boot_id]}" == "$(current_boot_id)" ]] && gate_healthy_state ||
          { echo inconsistent; continue; } ;;
      *) exit 2 ;;
    esac
    echo accepted
  done
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
mkdir "$WORK/records"
(
  umask 022
  source "$REPO/tests/lib/kernel-stage-fixture.sh"
  source "$REPO/tests/lib/boot-scr-sim.sh"
  stage_fixture_init
  stage_fixture_reset
  stage_fixture_boot_b
  stage_run
  cp "$FIXTURE/state/slot-overlay-A.json" "$WORK/records/"
  stage_fixture_reset
  rc=0
  KILL_AT=after_staged stage_run || rc=$?
  [[ "$rc" == 137 ]]
  cp "$FIXTURE/state/"{kernel-state,slot-overlay-B,kernel-stage-intent}.json "$WORK/records/"
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$WORK/records/boot-state"
)
# Capture the shipped health and quarantine writers on a real modeled rollback.
T10_QA_DIR="$WORK" bats -f 'three failed selector boots quarantine' "$REPO/tests/kernel-state-machine.bats"
cp "$WORK"/*-rolled-back/{healthy-state.json,kernel-quarantine.json,boot-id,status,os-release} "$WORK/records/"

python3 - "$0" "$WORK/records" <<'PY'
import json, pathlib, random, subprocess, sys, time

root = pathlib.Path(sys.argv[2])
rng = random.Random(332)
start = time.monotonic()
failures = []
total = 0

def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()

def mutations(value, path=""):
    if isinstance(value, list):
        for label, data, valid in mutations(value[0], "[0]"):
            yield label, b"[" + data + b"]", valid
        return
    if not isinstance(value, dict):
        return
    for key, field in value.items():
        label = f"{path}.{key}"
        rest = {k: v for k, v in value.items() if k != key}
        yield label + " missing", encode(rest), False
        prefix = encode(rest)[:-1] + (b"," if rest else b"") + encode(key) + b":"
        yield label + " duplicate", prefix + encode(field) + b"," + encode(key) + b":" + encode(field) + b"}", False
        yield label + " wrong type", prefix + b"true}", False
        if isinstance(field, int):
            for number in ("0", "1", "999999999999999", "1000000000000000", "9999999999999999", "-1", "01"):
                valid = number == "1" or (key == "installedCount" and number == "999999999999999")
                yield f"{label}={number}", prefix + number.encode() + b"}", valid
        else:
            yield label + " invalid value", prefix + b'"!"}', False
        if key == "version":
            yield label + " release disagreement", prefix + b'"7.3.0-ceralive2"}', False
        for sub, data, valid in mutations(field, label):
            yield sub, prefix + data + b"}", valid

def cases(raw):
    value = json.loads(raw)
    yield "producer", raw, True
    yield "reordered", json.dumps(value, sort_keys=True, indent=2).encode(), True
    yield from mutations(value)
    data = encode(value)
    # Include whitespace positions, key/value interiors, delimiters, numbers
    # and the final LF. json.loads is independent of the shell JSON grammar.
    offsets = {0, 1, data.index(b'"')+2, data.index(b':'), data.index(b':')+1,
               data.index(b','), data.index(b',')+1, len(data)-1, len(data)}
    offsets.update(rng.sample(range(2, len(data)-1), 6))
    for byte in (*range(32), 127):
        for pos in sorted(offsets):
            candidate = data[:pos] + bytes([byte]) + data[pos:]
            try:
                valid = json.loads(candidate) == value and byte != 127
            except ValueError:
                valid = False
            yield f"0x{byte:02x}@{pos}", candidate, valid

def snapshot():
    return {p.name: p.read_bytes() for p in root.iterdir()}

original = snapshot()
with subprocess.Popen(["bash", sys.argv[1], "--reader", str(root)], text=True,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as shell:
    for name in ("kernel-state.json", "kernel-quarantine.json", "slot-overlay-A.json",
                 "slot-overlay-B.json", "healthy-state.json"):
        for label, data, valid in cases(original[name]):
            total += 1
            (root / name).write_bytes(data)
            print(name, file=shell.stdin, flush=True)
            result = shell.stdout.readline().strip()
            if not result:
                raise SystemExit(f"reader stopped at {name} {label}")
            if result != ("accepted" if valid else "rejected"):
                failures.append(f"{name} {label}: {result}, valid={valid}")
            if snapshot() != {**original, name: data}:
                raise SystemExit(f"{name} {label}: admission changed state, order or recovery evidence")
        (root / name).write_bytes(original[name])
    shell.stdin.close()
    if shell.wait():
        raise SystemExit("reader failed")
for failure in failures:
    print("FAIL", failure)
print(f"kernel mutations: {total} cases, {len(failures)} failures, {time.monotonic()-start:.2f}s")
sys.exit(bool(failures))
PY
