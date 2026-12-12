# shellcheck shell=bash
# Activation and kernel-identity changes across the selector's occupancy sample.
other="$1" owned="$2" usb="$3"
new_case
netdev slot 10 2 shared
nm_device clap-late 33 wifi-p2p
prop clap-late IP-IFACE clap-late
prop clap-late GENERAL.CON-UUID "${other}"
: >"${FIXTURE}/insert-during-inventory"
expect 'new same-PHY sibling appearing during initial inventory is not missed' 3 '' 'busy on clap-late' \
  check-radio slot 10 02:ab:00:00:00:0a
rm -f "${FIXTURE}/insert-during-inventory"
rm -rf "${SYSFS_NET}/clap-late"
: >"${FIXTURE}/insert-during-sample"
expect 'PHY membership changing across the occupancy sample fails closed' 1 '' 'PHY membership changed' \
  check-radio slot 10 02:ab:00:00:00:0a

new_case
netdev slot 10 2 shared
netdev clap-slot 12 3 shared
printf 'clap-slot:%s\n' "${other}" >"${FIXTURE}/activate-at-sample"
expect 'a late activation is included in the coherent occupancy sample' 3 '' 'busy on clap-slot' \
  check-radio slot 10 02:ab:00:00:00:0a
netdev latest 16 2 latest
printf 'latest:%s\n' "${other}" >"${FIXTURE}/activate-at-sample"
expect 'target itself can become busy at the final snapshot' 3 '' 'busy on latest' \
  check-radio latest 16 02:ab:00:00:00:10
: >"${FIXTURE}/slot/vanish"
expect 'verified disappearance during a device query is a skip' 3 '' 'vanished' \
  check-radio slot 10 02:ab:00:00:00:0a

new_case
netdev slot 10 2 shared
netdev a-usb 11 2 usb
prop a-usb udev 'ID_BUS=usb'
for state in 50 70; do
  prop slot STATE "${state} (connecting)"
  for uuid in '' "${owned}"; do
    prop slot GENERAL.CON-UUID "${uuid}"
    if [[ -n "${uuid}" ]]; then phase="state ${state}, UUID present"; else phase="state ${state}, UUID delayed"; fi
    expect "nominal Wi-Fi is busy with a blank IP interface (${phase})" 3 '' 'busy on slot' \
      check-radio slot 10 02:ab:00:00:00:0a "${owned}"
    expect "idle USB rechecks while slot is associating (${phase})" 0 '' '' check-radio a-usb 11 02:ab:00:00:00:0b
    expect "AP list retains only idle USB while slot is associating (${phase})" 0 "${usb}" 'busy on slot' \
      ap-radios slot 10 02:ab:00:00:00:0a "${owned}"
  done
done
prop slot replacement /org/freedesktop/NetworkManager/Devices/99
expect 'changed associating object cannot prove separation from USB' 1 '' '-' check-radio a-usb 11 02:ab:00:00:00:0b
rm "${FIXTURE}/slot/replacement"
printf 'slot 22 shared\n' >"${FIXTURE}/netdev-at-sample"
expect 'changed nominal ifindex cannot prove separation from USB' 1 '' '-' check-radio a-usb 11 02:ab:00:00:00:0b
rm "${FIXTURE}/netdev-at-sample"
rm -r "${SYSFS_NET}/slot"
expect 'associating Wi-Fi without its nominal kernel device cannot prove separation' 1 '' '-' \
  check-radio a-usb 11 02:ab:00:00:00:0b

new_case
netdev slot 10 2 shared
netdev a-usb 11 2 usb
kernel_netdev p2p-group 12 3 usb
nm_device controller 13 wifi-p2p
prop controller IP-IFACE p2p-group
for state in 80 90; do
  prop controller STATE "${state} (connecting)"
  expect "known P2P data PHY at state ${state} does not veto a separate radio" 0 '' '' check-radio slot 10 02:ab:00:00:00:0a
  expect "P2P state ${state} blocks its actual PHY before UUID appears" 3 '' 'busy on p2p-group' \
    check-radio a-usb 11 02:ab:00:00:00:0b
done
printf 'p2p-group 22 usb\n' >"${FIXTURE}/netdev-at-sample"
expect 'changed backing ifindex cannot prove PHY separation' 1 '' 'controller: unresolved or changed backing identity' \
  check-radio slot 10 02:ab:00:00:00:0a
rm "${FIXTURE}/netdev-at-sample"
prop controller STATE '70 (getting IP configuration)'
expect 'P2P with a hidden alias is unresolved, not nominal Wi-Fi' 1 '' '-' check-radio slot 10 02:ab:00:00:00:0a

new_case
netdev slot 10 2 shared
kernel_netdev unused 17 3 away
rm "${SYSFS_NET}/unused/ifindex"
printf 'another-unused 18 away\n' >"${FIXTURE}/netdev-at-sample"
expect 'unreadable unused ifindex and unrelated PHY hotplug do not veto idle' 0 '' '' check-radio slot 10 02:ab:00:00:00:0a

new_case
netdev slot 10 2 shared
kernel_netdev unused 17 3 away
printf 'another-unused 18 away\n' >"${FIXTURE}/netdev-at-sample"
expect 'late kernel-only addition on an independent PHY does not veto idle' 0 '' '' check-radio slot 10 02:ab:00:00:00:0a

for index in 19 5; do
  new_case
  netdev slot 10 4 shared
  printf 'new-sibling %s shared\n' "${index}" >"${FIXTURE}/netdev-at-sample"
  expect "late target sibling ifindex ${index} is churn, not a selected replacement" 1 '' 'PHY membership changed' \
    check-radio slot 10 02:ab:00:00:00:0a
done

for mode in ap-radios check-radio; do
  new_case
  netdev slot 10 2 shared
  netdev a-usb 11 2 usb
  prop a-usb udev 'ID_BUS=usb'
  prop slot sample-effect unplug
  if [[ "${mode}" == ap-radios ]]; then
    expect 'late unplug of slot preserves exactly the idle USB AP row' 0 "${usb}" 'slot: vanished' ap-radios
  else
    expect 'late unplug skips the exact recheck target' 3 '' 'slot: vanished' check-radio slot 10 02:ab:00:00:00:0a
  fi
done

for effect in replace ifindex no-phy broken-phy name_assign_type bad-assignment; do
  new_case
  netdev slot 10 2 shared
  prop slot sample-effect "${effect}"
  if [[ "${effect}" == replace ]]; then
    expect 'late replacement with a positive different ifindex is stale' 3 '' '-' check-radio slot 10 02:ab:00:00:00:0a
  else
    expect "present target without ${effect} is incomplete, not stale" 1 '' '-' check-radio slot 10 02:ab:00:00:00:0a
  fi
done
