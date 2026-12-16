# Factory storage: ROCK 5B+, Orange Pi 5+ and x86 mini-PC

The 10 GiB factory image targets 16 GB or larger media [PARTIAL]. It keeps two 4 GiB root slots and a 256 MiB boot partition. Each populated root must retain at least 512 MiB actual free space. A larger card adds space for data, not system packages.

## Measured capacity floor

First boot and the RK3588 preflash tool require at least 15,000,000,000 measured bytes. On RK3588 the 16 MiB loader gap, boot partition, both roots and GPT allowance take 8,465 MiB. The x86 ESP starts at 1 MiB, saving 15 MiB. Data starts at about 1.73 GiB on RK3588 or 1.75 GiB on x86 and reaches at least 5.7 GiB at the media minimum before filesystem overhead. Less than 1 GiB available stops update staging on the new image, not normal use or boot confirmation.

The signed image release workflow covers the two RK3588 boards, not x86. Check the x86 ESP at `/boot/efi` separately from the RK3588 FAT mount at `/boot`. The x86 A/B assembler must populate both slots because GRUB can select B after a failed first boot. The test harness uses a writable copy with at least 16 GiB of virtual capacity. Neither an offline slot check nor a simulated boot qualifies a physical EFI boot.

## Recovery and release checks

Only the factory FAT partition carries `grow.dat`. The boot service checks disk identity and layout before extending the last partition. It reads the kernel's view back before repair and mounting. Migration checks ext4 capacity after growth and removes the marker only after syncing data. A retry with the marker repeats these checks. OTA never supplies the marker or resizes existing installations.

Without `grow.dat`, the data partition must already be at least 2 GiB. A smaller partition stops automatic mounting and boot confirmation. This checks total size, not free space. Do not create the marker by hand. For a new flash, verify the image and flash it again. For an existing installation, back up the data before recovery.

If interrupted, inspect `ceralive-grow-data.service`, `systemd-growfs@data.service` and `ceralive-migrate-data.service` from a local console. A readable, consistent disk can retry on the next boot. Do not force confirmation or assume an interrupted GPT write is repairable. If the disk is damaged, preserve recoverable files before reflashing.

Before release, verify the signed candidate on minimum and larger cards: first and repeat boot, power loss during partition and filesystem growth, loader and slot integrity, preserved settings, update and rollback. Repeat OTA on unmarked v2 media and compare partition tables. Host fixtures do not qualify these cases.
