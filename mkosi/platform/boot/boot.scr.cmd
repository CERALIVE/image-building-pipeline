# CeraLive A/B boot selector — U-Boot script SOURCE (compiled to boot.scr with
# mkimage; see install-boot.sh). Runs on the board's staged RK3588 U-Boot.
#
# WHY a boot.scr and not fw_setenv/extlinux alone (decision D3): the vendor U-Boot
# is ENV_IS_NOWHERE — `fw_setenv` does not persist, so RAUC's stock BOOT_ORDER/
# bootcount cannot live in U-Boot env. Instead the A/B state is a checksum-protected
# record on this FAT boot partition (boot_state.txt), which this script reads with
# `env import -c`, mutates, and writes back with `env export -c` + `fatwrite`.
# extlinux.conf is static and cannot decrement a counter; this script is what makes
# failed-boot rollback work.
#
# ALGORITHM (the userspace twin lives in ceralive-boot-state.sh `boot-select`):
#   1. import board specifics (console, fdtfile) from cera_board.env  [from manifest]
#   2. import the version-2 record (BOOT_STATE_VERSION, BOOT_ORDER, BOOT_A_LEFT,
#      BOOT_B_LEFT) from boot_state.txt. It is the ONLY admission authority: a
#      missing, short, bad-CRC, wrong-version or invalid record loads NO rootfs and
#      writes nothing — automatic selection stops and recovery.scr is the manual way
#      out. There are no defaults and no backup copy to fall back to.
#   3. pick the first slot in BOOT_ORDER whose *_LEFT > 0   (the "primary"); a slot
#      that is not listed is never tried
#   4. DECREMENT that slot's counter, persist boot_state.txt and READ IT BACK (so an
#      OS that never marks itself good bleeds 3->2->1->0 and the NEXT boot skips
#      it); an attempt that cannot be persisted and verified is not booted
#   5. if every counter is exhausted, last-resort boot the head of BOOT_ORDER
#   6. boot kernel+DTB+initrd from the chosen rootfs slot's /boot (kernel rides in
#      the rootfs per the frozen contract), root=PARTLABEL=rootfs_<a|b>
#
# devtype/devnum/partition: distro_bootcmd sets ${devtype} (mmc) + ${devnum} before
# running boot.scr; the FAT boot partition (this script + state) is partition 1, the
# rootfs slots are partitions 2 (rootfs_a) and 3 (rootfs_b) per the frozen layout.
# NO board specifics are hardcoded here — console/fdtfile come from cera_board.env.

echo "CeraLive A/B boot selector"

# --- scratch DRAM address for every env import/export below. DEFINED HERE, NEVER
#     INHERITED FROM THE BOARD.
#
# `loadaddr` is a board default-environment variable, not a U-Boot guarantee. The
# Rock 5B+ happens to define it; the Orange Pi 5 Plus does NOT (`printenv loadaddr`
# answers `"loadaddr" not defined`) even though kernel_addr_r/fdt_addr_r/
# ramdisk_addr_r — used further down for the real kernel/DTB/initrd loads — are
# defined on both. When ${loadaddr} expands to empty the address argument simply
# disappears from the command line, so `env export -t ${loadaddr} BOOT_ORDER …`
# takes BOOT_ORDER as its destination address and writes the env blob into
# unresolved memory: the SoC bus raises an SError (esr 0xbe000011) and the board
# HALTS — `### ERROR ### Please RESET the board ###`, no retry, no rollback, a
# physical power cycle to recover.
#
# 0x00c00000 (12 MiB) sits clear of kernel_addr_r (4 MiB) and well below
# fdt_addr_r (131 MiB) / ramdisk_addr_r (162 MiB). Proven on a real Orange Pi 5
# Plus by a full round trip at this address: env export -> fatwrite -> fatload ->
# env import returned the three variables byte-for-byte, with no exception.
setenv loadaddr 0x00c00000

# --- board specifics (console, fdtfile, board_id) from the manifest-rendered file
setenv console "ttyS2,1500000"
setenv fdtfile ""
if load ${devtype} ${devnum}:1 ${loadaddr} cera_board.env; then
  env import -t ${loadaddr} ${filesize}
fi

# --- A/B boot state: the version-2 record (layout in ceralive-boot-state.sh).
#     `env import -c` verifies the CRC-32 over the whole 4 KiB block, and imports
#     only the four listed names, so the file cannot set any other variable.
#     `load` reports ${filesize} in hex without a prefix; ${cera_state_size} is
#     the same length for `env export -s` and `fatwrite`. Writers detect this
#     selector by the cera_state_version line.
setenv cera_state_version 2
setenv cera_state_size 0x1000
setenv cera_state_filesize 1000
# Canonical export scratch, separate from the loaded record and its 4 KiB CRC range.
setenv cera_state_check_addr 0x00e00000

# cera_load_state — (re)read the record. Every imported name is deleted first:
# `env import` keeps the old value of a listed name the record does not carry.
# One line on purpose: the usual `setenv <cmd> '...'` + `run <cmd>` form.
setenv cera_load_state 'setenv BOOT_STATE_VERSION; setenv BOOT_ORDER; setenv BOOT_A_LEFT; setenv BOOT_B_LEFT; setenv cera_state_valid 0; if load ${devtype} ${devnum}:1 ${loadaddr} boot_state.txt; then if test "${filesize}" = "${cera_state_filesize}"; then if env import -c ${loadaddr} ${filesize} BOOT_STATE_VERSION BOOT_ORDER BOOT_A_LEFT BOOT_B_LEFT; then setenv cera_state_valid 1; fi; fi; fi'
run cera_load_state

# A CRC only proves the bytes are the ones a writer meant: the fields must still be
# exactly what both writers produce.
if test "${BOOT_STATE_VERSION}" != "${cera_state_version}"; then setenv cera_state_valid 0; fi
setenv cera_order_valid 0
if test "${BOOT_ORDER}" = "A B"; then setenv cera_order_valid 1; fi
if test "${BOOT_ORDER}" = "B A"; then setenv cera_order_valid 1; fi
if test "${BOOT_ORDER}" = "A"; then setenv cera_order_valid 1; fi
if test "${BOOT_ORDER}" = "B"; then setenv cera_order_valid 1; fi
if test "${cera_order_valid}" = "0"; then setenv cera_state_valid 0; fi
setenv cera_a_valid 0
setenv cera_b_valid 0
for n in 0 1 2 3; do
  if test "${BOOT_A_LEFT}" = "${n}"; then setenv cera_a_valid 1; fi
  if test "${BOOT_B_LEFT}" = "${n}"; then setenv cera_b_valid 1; fi
done
if test "${cera_a_valid}" = "0"; then setenv cera_state_valid 0; fi
if test "${cera_b_valid}" = "0"; then setenv cera_state_valid 0; fi
# Import projects the four names; a byte-for-byte canonical export additionally
# rejects duplicate/extra entries, escapes, reordered fields and nonzero padding.
if test "${cera_state_valid}" = "1"; then
  if env export -c -s ${cera_state_size} ${cera_state_check_addr} BOOT_A_LEFT BOOT_B_LEFT BOOT_ORDER BOOT_STATE_VERSION; then
    if cmp.b ${loadaddr} ${cera_state_check_addr} ${cera_state_size}; then
      setenv cera_state_valid 1
    else
      setenv cera_state_valid 0
    fi
  else
    setenv cera_state_valid 0
  fi
fi
if test "${cera_state_valid}" = "0"; then
  echo "CeraLive: boot state record missing, damaged or not version ${cera_state_version} — no slot is booted"
  echo "CeraLive: automatic slot selection stopped; recovery.scr boots a chosen slot by hand"
  exit
fi
echo "BOOT_ORDER=${BOOT_ORDER} A_LEFT=${BOOT_A_LEFT} B_LEFT=${BOOT_B_LEFT}"

# --- pick the first slot in BOOT_ORDER with attempts remaining (the primary)
setenv cera_slot ""
for s in ${BOOT_ORDER}; do
  if test "${cera_slot}" = ""; then
    setenv left 0
    if test "${s}" = "A"; then setenv left ${BOOT_A_LEFT}; fi
    if test "${s}" = "B"; then setenv left ${BOOT_B_LEFT}; fi
    if test ${left} -gt 0; then setenv cera_slot "${s}"; fi
  fi
done

# --- all counters exhausted -> last-resort boot the head of BOOT_ORDER (no decrement)
setenv cera_exhausted 0
if test "${cera_slot}" = ""; then
  setenv cera_exhausted 1
  for s in ${BOOT_ORDER}; do
    if test "${cera_slot}" = ""; then setenv cera_slot "${s}"; fi
  done
  echo "CeraLive: all slots exhausted — last-resort booting ${cera_slot}"
fi

# --- resolve the chosen slot's rootfs partition + PARTLABEL
if test "${cera_slot}" = "A"; then setenv cera_part 2; setenv cera_root rootfs_a; fi
if test "${cera_slot}" = "B"; then setenv cera_part 3; setenv cera_root rootfs_b; fi

# --- decrement the chosen slot's counter and persist (skip when exhausted: nothing
#     left to spend). This is the bootcount step that drives automatic rollback.
#
# NO ARITHMETIC COMMAND IS AVAILABLE HERE. This board's U-Boot ships
# `# CONFIG_CMD_SETEXPR is not set`, so the `setexpr` this step used to call
# answered `Unknown command 'setexpr'` and left the counter untouched — a slot
# that could not boot burned zero attempts and retried forever instead of rolling
# back. The budget is the closed set 0..3 (validated above), so the decrement is a
# table. Each branch reads cera_cur (never reassigned) and writes cera_next, so
# exactly one can fire — a cascade over one variable would collapse 3 straight to 0.
if test "${cera_exhausted}" = "0"; then
  setenv cera_cur 0
  if test "${cera_slot}" = "A"; then setenv cera_cur "${BOOT_A_LEFT}"; fi
  if test "${cera_slot}" = "B"; then setenv cera_cur "${BOOT_B_LEFT}"; fi
  setenv cera_next 0
  if test "${cera_cur}" = "3"; then setenv cera_next 2; fi
  if test "${cera_cur}" = "2"; then setenv cera_next 1; fi
  if test "${cera_cur}" = "1"; then setenv cera_next 0; fi
  if test "${cera_slot}" = "A"; then setenv BOOT_A_LEFT "${cera_next}"; fi
  if test "${cera_slot}" = "B"; then setenv BOOT_B_LEFT "${cera_next}"; fi
  # The spent attempt only counts once it reads back from the medium. A write that
  # fails, or lands but reads back different, must not boot this attempt: the next
  # boot would otherwise find the same budget and retry without end.
  setenv cera_expect "${cera_state_version}|${BOOT_ORDER}|${BOOT_A_LEFT}|${BOOT_B_LEFT}"
  setenv cera_persisted 0
  if env export -c -s ${cera_state_size} ${loadaddr} BOOT_A_LEFT BOOT_B_LEFT BOOT_ORDER BOOT_STATE_VERSION; then
    if fatwrite ${devtype} ${devnum}:1 ${loadaddr} boot_state.txt ${cera_state_size}; then
      run cera_load_state
      if test "${cera_state_valid}|${BOOT_STATE_VERSION}|${BOOT_ORDER}|${BOOT_A_LEFT}|${BOOT_B_LEFT}" = "1|${cera_expect}"; then
        if env export -c -s ${cera_state_size} ${cera_state_check_addr} BOOT_A_LEFT BOOT_B_LEFT BOOT_ORDER BOOT_STATE_VERSION; then
          if cmp.b ${loadaddr} ${cera_state_check_addr} ${cera_state_size}; then setenv cera_persisted 1; fi
        fi
      fi
    fi
  fi
  if test "${cera_persisted}" = "0"; then
    echo "CeraLive: could not persist and read back the spent attempt — not booting slot ${cera_slot}"
    exit
  fi
  echo "CeraLive: ${cera_slot} attempts now A=${BOOT_A_LEFT} B=${BOOT_B_LEFT} (persisted, read back)"
fi

# --- boot the chosen slot. Kernel/DTB/initrd ride INSIDE the rootfs slot's /boot
#     (frozen contract), so load them from the ext4 rootfs partition, not this FAT.
echo "CeraLive: booting slot ${cera_slot} (root=PARTLABEL=${cera_root}, part ${cera_part})"
setenv bootargs "root=PARTLABEL=${cera_root} rootwait rw console=${console} earlycon cera_slot=${cera_slot} rauc.slot=${cera_slot}"
if test -n "${cera_transient_bootargs}"; then
  echo "CeraLive: applying volatile one-boot arguments"
  setenv bootargs "${bootargs} ${cera_transient_bootargs}"
  setenv cera_transient_bootargs
fi

if test "${fdtfile}" = ""; then
  echo "CeraLive: FATAL fdtfile unset (cera_board.env missing?) — cannot boot"
  exit
fi

# DTBs live under the rockchip/ SoC-vendor subdir — the Armbian vendor kernel
# installed to /boot/dtb/rockchip/, NOT /boot/dtb/ directly, and the source-built
# kernel's platform-layer DTB mapping targets the same directory.
# Dropping the rockchip/ component makes ext4load miss the DTB; booti then runs with
# no FDT and the kernel never comes up (U-Boot falls through to the PXE loop).
#
# ABORT, never `booti` on a failed load. An unguarded ext4load failure left
# ${kernel_addr_r} holding whatever was in DRAM and `booti` jumped into it —
# "Synchronous Abort" -> reset -> the same slot again, forever. Returning instead
# hands control back to the bootflow scan, which moves on to the next boot device
# (eMMC), so a slot missing its kernel degrades to the other media instead of
# wedging the board.
#
# UNATTENDED ROLLBACK: a slot that cannot be loaded or booted must not leave the board
# at the U-Boot prompt or in the next device's scan (the Rock 5B+ stops at `=>`, the
# Orange Pi 5 Plus can hang in the USB scan) — nobody is there to type `reset`. While any
# attempt budget remains (cera_exhausted=0) the board RESETS, so the next run of this
# script spends the next attempt and, once this slot's budget is 0, picks the other
# slot. The budgets bound this to at most 6 resets. When everything is exhausted the old
# behaviour stays: fall through to the bootflow scan, never a hot reset loop.
if ext4load ${devtype} ${devnum}:${cera_part} ${kernel_addr_r} /boot/Image; then
  echo "CeraLive: loaded /boot/Image from slot ${cera_slot}"
else
  echo "CeraLive: FATAL /boot/Image missing in slot ${cera_slot} — abandoning this device"
  if test "${cera_exhausted}" = "0"; then echo "CeraLive: resetting to spend the next attempt"; reset; fi
  exit
fi
if ext4load ${devtype} ${devnum}:${cera_part} ${fdt_addr_r} /boot/dtb/rockchip/${fdtfile}; then
  echo "CeraLive: loaded ${fdtfile}"
else
  echo "CeraLive: FATAL /boot/dtb/rockchip/${fdtfile} missing in slot ${cera_slot} — abandoning this device"
  if test "${cera_exhausted}" = "0"; then echo "CeraLive: resetting to spend the next attempt"; reset; fi
  exit
fi

# The initrd is OPTIONAL by design and MUST stay optional: the Armbian vendor
# package ships only the versioned /boot/initrd.img-<ver>, so this bare-name load
# legitimately fails on the known-good path and the board boots root=PARTLABEL
# directly. Only the kernel and the DTB above are fatal.
if ext4load ${devtype} ${devnum}:${cera_part} ${ramdisk_addr_r} /boot/initrd.img; then
  booti ${kernel_addr_r} ${ramdisk_addr_r}:${filesize} ${fdt_addr_r}
else
  booti ${kernel_addr_r} - ${fdt_addr_r}
fi

# booti only RETURNS when it fails (e.g. "Bad Linux ARM64 Image magic!"); a good kernel
# never comes back here. Same rule as the load failures above.
echo "CeraLive: FATAL booti failed for slot ${cera_slot}"
if test "${cera_exhausted}" = "0"; then echo "CeraLive: resetting to spend the next attempt"; reset; fi
