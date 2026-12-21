"""Host model of U-Boot's checksum-protected environment block (`env -c`).

Mirrors cmd/nvedit.c do_env_export/do_env_import and lib/hashtable.c
hexport_r/himport_r for CONFIG_ENV_REDUNDANT unset (4-byte header). Independent
of the device codec on purpose: tests use it as "what U-Boot writes and accepts".

  export <size> <out> KEY=VALUE...   write `size` bytes as `env export -c -s size`
  import <file> <size> KEY...        print KEY=VALUE for each imported listed name,
                                     -KEY for a listed `KEY=` deletion; exit 1 with
                                     U-Boot's error text when the block is refused
  serve                              the same commands from stdin, one per line with
                                     0x1f between words; each answer ends 0x1e<status>
"""
import struct
import sys
import zlib

HEADER = 4


def export(size: int, out: str, pairs: list[str]) -> None:
    entries = sorted((pair.split("=", 1) for pair in pairs), key=lambda pair: pair[0])
    data = b"".join(
        key.encode() + b"=" + value.replace("\\", "\\\\").encode() + b"\0"
        for key, value in entries
    )
    region = bytearray(size - HEADER)
    region[: len(data)] = data
    with open(out, "wb") as handle:
        handle.write(struct.pack("<I", zlib.crc32(bytes(region))) + bytes(region))


def import_(path: str, size: int, names: set[str]) -> int:
    if size <= HEADER:
        print(f"## Error: Invalid size 0x{size:X}", file=sys.stderr)
        return 1
    with open(path, "rb") as handle:
        block = handle.read(size)
    block += bytes(size - len(block))
    if zlib.crc32(block[HEADER:]) != struct.unpack("<I", block[:HEADER])[0]:
        print("## Error: bad CRC, import failed", file=sys.stderr)
        return 1
    data, pos, out = block[HEADER:], 0, []
    while pos < len(data) and data[pos]:
        while data[pos] in b" \t":
            pos += 1
        if data[pos] == ord("#"):
            pos = data.index(b"\0", pos) + 1
            continue
        end = pos
        while data[end] not in b"=\0":
            end += 1
        # Unlisted keys are opaque to himport_r; do not require them to be UTF-8.
        name = data[pos:end].decode(errors="surrogateescape")
        if data[end] == 0 or data[end + 1] == 0:
            pos = end + (2 if data[end] == ord("=") else 1)
            if name in names:
                names.remove(name)
                out.append("-" + name)
            continue
        value, pos = bytearray(), end + 1
        while data[pos]:
            if data[pos] == ord("\\") and data[pos + 1]:
                pos += 1
            value.append(data[pos])
            pos += 1
        pos += 1
        if not name:
            print("## Error: Environment import failed: errno = 22", file=sys.stderr)
            return 1
        if name in names:
            names.remove(name)
            out.append(f"{name}={value.decode()}")
    print("\n".join(out))
    return 0


def serve() -> int:
    for line in sys.stdin:
        try:
            status = main(["", *line.rstrip("\n").split("\x1f")])
        except (OSError, ValueError, UnicodeError) as error:
            print(error, file=sys.stderr)
            status = 1
        print(f"\x1e{status}", flush=True)
    return 0


def main(argv: list[str]) -> int:
    if argv[1] == "serve":
        return serve()
    if argv[1] == "export":
        export(int(argv[2], 16), argv[3], argv[4:])
        return 0
    return import_(argv[2], int(argv[3], 16), set(argv[4:]))


if __name__ == "__main__":
    sys.exit(main(sys.argv))
