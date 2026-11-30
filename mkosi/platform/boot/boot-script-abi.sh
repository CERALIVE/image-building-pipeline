#!/bin/bash
# Read-only legacy uImage script identity. A marker in an invalid image is not proof.
set -euo pipefail
script="${1:?boot script required}"
[[ -f "${script}" && ! -L "${script}" && -r "${script}" ]] || exit 1
size="$(stat -c %s -- "${script}")"
(( size > 72 && size <= 65536 )) || exit 1
crc() { gzip -nc | tail -c 8 | head -c 4 | od -An -tu4 --endian=little | tr -d ' \n'; }
word() { od -An -N4 -j "$1" -tu4 --endian=big -- "${script}" | tr -d ' \n'; }
# Magic, payload length, Linux/ARM64/script/uncompressed, single script length.
[[ "$(word 0)" == 654645590 && "$(word 12)" == "$((size - 64))" &&
   "$(word 28)" == "$((0x05160600))" && "$(word 68)" == 0 ]] || exit 1
text_size="$(word 64)"
[[ "${text_size}" =~ ^[0-9]+$ ]] && (( text_size > 0 && size == 72 + text_size )) || exit 1
header_crc="$({ head -c 4 -- "${script}"; printf '\0\0\0\0'; dd if="${script}" bs=1 skip=8 count=56 status=none; } | crc)"
data_crc="$(tail -c +65 -- "${script}" | crc)"
[[ -n "${header_crc}" && -n "${data_crc}" && "${header_crc}" == "$(word 4)" &&
   "${data_crc}" == "$(word 24)" ]] || exit 1
marker="$(dd if="${script}" bs=1 skip=72 count="${text_size}" status=none |
  LC_ALL=C grep -aE '^[[:blank:]]*setenv[[:blank:]]+cera_state_version([[:blank:]]|$)')"
[[ "${marker}" == 'setenv cera_state_version 2' ]]
