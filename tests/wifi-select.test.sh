#!/usr/bin/env bash
# Drive the selector with kernel-shaped sysfs and read-only CLI fixtures.
# Profile: contract-test (docs/shell-profiles.md).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=tests/lib/assertions.sh
source "${HERE}/lib/assertions.sh" || exit 1
# shellcheck source=tests/lib/wifi-select-fixture.sh
source "${HERE}/lib/wifi-select-fixture.sh" || exit 1

owned=11111111-1111-4111-8111-111111111111
other=22222222-2222-4222-8222-222222222222
slot=$'slot\t10\t02:ab:00:00:00:0a'
usb=$'a-usb\t11\t02:ab:00:00:00:0b'

new_case
netdev a-usb 11 2 usb
prop a-usb udev 'ID_PATH=a-usb-0:1:1.0'
netdev slot 10 4 shared
prop slot udev 'ID_PATH=platform-z'
netdev renamed-vif 19 4 shared
netdev clap-slot 9 2 shared
netdev b-tie 12 1 pcie2
netdev c-tie 13 4 pcie3
prop b-tie udev 'ID_PATH=platform-a'
prop c-tie udev 'ID_PATH=platform-a'
netdev station-only 14 1 pcie4
prop station-only WIFI-PROPERTIES.AP no
netdev five-only 15 2 pcie5
prop five-only WIFI-PROPERTIES.2GHZ no
netdev tool-vif 16 3 tool
netdev unmanaged 17 2 unmanaged
prop unmanaged GENERAL.NM-MANAGED no
netdev wlfake 18 2 -
netdev non-wifi 20 2 pcie6
netdev unseen 21 2 pcie7
sed -i -e 's/^non-wifi:wifi$/non-wifi:ethernet/' -e '/^unseen:/d' "${FIXTURE}/devices"
nm_device 00:11:22:33:44:55 22 bt
prop a-usb WIFI-PROPERTIES.2GHZ unknown
expect 'AP ranks non-USB, ID_PATH, then ifname; unknown band can be tried' 0 \
  $'b-tie\t12\t02:ab:00:00:00:0c\nc-tie\t13\t02:ab:00:00:00:0d\n'"${slot}"$'\n'"${usb}" '' ap-radios
prop slot GENERAL.CON-UUID "${other}"
expect 'profile roster retains busy, station-only and 5GHz-only radios; NM MAC is per netdev' 0 \
  "${usb}"$'\nb-tie\t12\t02:ab:00:00:00:0c\nc-tie\t13\t02:ab:00:00:00:0d\nfive-only\t15\t02:ab:00:00:00:0f\n'"${slot}"$'\nstation-only\t14\t02:ab:00:00:00:0e' \
  '' profile-radios

new_case
netdev slot 10 2 shared
netdev clap-slot 12 3 shared
ln -sfn ../../phy/shared "${SYSFS_NET}/clap-slot/phy80211" || exit 1
netdev a-usb 11 2 usb
prop a-usb udev $'ID_BUS=usb\nID_PATH=earliest'
expect 'both PHYs start idle, with slot first' 0 "${slot}"$'\n'"${usb}" '' ap-radios
prop slot GENERAL.CON-UUID "${other}"
expect 'active station excludes slot, not the separate USB radio' 0 "${usb}" 'slot: busy on slot' ap-radios
mv "${FIXTURE}/slot/udev" "${FIXTURE}/slot/udev.saved"
expect 'a busy built-in with unreadable ranking does not hide the idle USB' 0 "${usb}" 'busy on slot' ap-radios
mv "${FIXTURE}/slot/udev.saved" "${FIXTURE}/slot/udev"
expect 'pre-activation check observes a station added after listing' 3 '' 'slot: busy on slot' \
  check-radio slot 10 02:ab:00:00:00:0a
prop slot GENERAL.CON-UUID "${owned}"
expect 'only an explicitly owned AP with matching radio identity is exempt' 0 "${slot}"$'\n'"${usb}" '' \
  ap-radios slot 10 02:ab:00:00:00:0a "${owned}"
expect 'a different active UUID is never owned' 0 "${usb}" 'slot: busy on slot' \
  ap-radios slot 10 02:ab:00:00:00:0a "${other}"
expect 'an old ifindex cannot exempt that UUID' 0 "${usb}" 'slot: busy on slot' \
  ap-radios slot 99 02:ab:00:00:00:0a "${owned}"
expect 'a stale permanent address cannot exempt that UUID' 0 "${usb}" 'slot: busy on slot' \
  ap-radios slot 10 02:ab:00:00:00:ff "${owned}"
expect 'checked owned UUID on the same netdev is allowed' 0 '' '' \
  check-radio slot 10 02:ab:00:00:00:0a "${owned}"
prop clap-slot GENERAL.CON-UUID "${owned}"
expect 'even the permitted UUID on a clap sibling blocks the PHY' 0 "${usb}" 'slot: busy on clap-slot' \
  ap-radios slot 10 02:ab:00:00:00:0a "${owned}"
expect 'pre-activation recheck sees sibling activity too' 3 '' 'slot: busy on clap-slot' \
  check-radio slot 10 02:ab:00:00:00:0a "${owned}"
printf 's "02:AB:00:00:00:FF"\n' >"${FIXTURE}/mac.10"
expect 'same name and ifindex with a changed permanent MAC is stale' 3 '' 'slot: identity changed' \
  check-radio slot 10 02:ab:00:00:00:0a "${owned}"
printf 's "02:AB:00:00:00:0A"\n' >"${FIXTURE}/mac.10"
printf '21\n' >"${SYSFS_NET}/slot/ifindex"
expect 'same name with a changed ifindex is stale' 3 '' 'slot: identity changed' \
  check-radio slot 10 02:ab:00:00:00:0a "${owned}"
expect 'a vanished name is stale, not a tool failure' 3 '' 'gone: no eligible radio' \
  check-radio gone 10 02:ab:00:00:00:0a

new_case
expect 'readable empty profile roster succeeds' 0 '' '' profile-radios
expect 'a verified empty roster confirms the legacy interface is absent' 0 '' '' wlan0-absent
netdev wlan0 9 1 -
expect 'even an unmanaged legacy name blocks the exception' 3 '' '' wlan0-absent
rm -r "${SYSFS_NET}/wlan0"
ln -s /nonexistent "${SYSFS_NET}/wlan0"
expect 'a dangling legacy interface is not confirmed absent' 3 '' '' wlan0-absent
rm "${SYSFS_NET}/wlan0"
expect 'no viable AP candidate has the distinct empty status' 3 '' 'no AP-capable Wi-Fi radio' ap-radios
netdev slot 10 2 shared
prop slot GENERAL.CON-UUID "${other}"
expect 'with only a busy radio there is no candidate' 3 '' 'slot: busy on slot' ap-radios
: >"${FIXTURE}/devices.fail"
expect 'partial failed NM inventory is not an empty roster' 1 '' 'cannot read NetworkManager device inventory' profile-radios
expect 'partial failed NM inventory cannot permit the legacy exception' 1 '' 'cannot read NetworkManager device inventory' wlan0-absent
netdev a-usb 11 2 usb
rm "${FIXTURE}/devices.fail" "${FIXTURE}/mac.10"
expect 'failed permanent-address query does not emit a partial roster' 1 '' 'slot: cannot read permanent MAC' profile-radios
expect 'an incomplete physical identity cannot permit the legacy exception' 1 '' 'slot: cannot read permanent MAC' wlan0-absent
printf 's "02:AB:00:00:00:0A"\n' >"${FIXTURE}/mac.10"
rm -r "${SYSFS_NET}/a-usb"
rm "${FIXTURE}/slot/GENERAL.CON-UUID"
expect 'unreadable active UUID is not idle' 1 '' 'active connection' ap-radios
expect 'pre-activation read failure is not a stale or idle result' 1 '' 'active connection' \
  check-radio slot 10 02:ab:00:00:00:0a
prop slot GENERAL.CON-UUID ''
expect 'a successful blank active UUID is idle' 0 "${slot}" '' ap-radios
rm "${FIXTURE}/slot/udev"
expect 'failed udev query cannot silently change priority' 1 '' 'slot: cannot read udev properties' ap-radios
rm "${FIXTURE}/slot/WIFI-PROPERTIES.AP" "${FIXTURE}/slot/WIFI-PROPERTIES.2GHZ"
: >"${FIXTURE}/occupancy.fail"
expect 'profile roster does not depend on AP or udev probes' 0 "${slot}" '' profile-radios
rm "${FIXTURE}/slot/GENERAL.NM-MANAGED"
expect 'a failed managed-state read is not proof of an empty roster' 1 '' 'slot: cannot read managed state' profile-radios
prop slot GENERAL.NM-MANAGED yes
rm "${SYSFS_NET}/slot/name_assign_type"
expect 'unreadable assignment is not proof of an empty roster' 1 '' 'slot: cannot read name assignment' profile-radios
SYSFS_NET="${SANDBOX}/missing" expect 'unreadable sysfs inventory is not empty' 1 '' 'cannot read sysfs net inventory' ap-radios

new_case
netdev -q 10 2 shared
expect 'literal leading dash survives the argument boundaries' 0 $'-q\t10\t02:ab:00:00:00:0a' '' profile-radios
expect 'leading dash passes a real identity check' 0 '' '' check-radio -q 10 02:ab:00:00:00:0a

new_case
netdev help 10 2 shared
netdev a-usb 11 2 usb
prop a-usb udev 'ID_BUS=usb'
help_row=$'help\t10\t02:ab:00:00:00:0a'
expect 'help is a managed radio in the profile roster' 0 "${usb}"$'\n'"${help_row}" '' profile-radios
expect 'help is an AP candidate alongside the regular radio' 0 "${help_row}"$'\n'"${usb}" '' ap-radios
expect 'help recheck treats the literal name as data' 0 '' '' check-radio help 10 02:ab:00:00:00:0a

new_case
peer='pé\+@'
netdev "${peer}" 12 2 shared
netdev slot 10 2 shared
peer_row="${peer}"$'\t12\t02:ab:00:00:00:0c'
expect 'wire escaping preserves the literal UTF-8 backslash name in the profile roster' 0 "${peer_row}"$'\n'"${slot}" '' profile-radios
expect 'wire escaping preserves the literal backslash name in AP candidates' 0 "${peer_row}"$'\n'"${slot}" '' ap-radios
expect 'literal backslash name rechecks its own identity' 0 '' '' check-radio "${peer}" 12 02:ab:00:00:00:0c
prop "${peer}" GENERAL.CON-UUID "${other}"
expect 'unrelated activity on the escaped sibling excludes the entire PHY' 3 '' "busy on ${peer}" ap-radios
expect 'direct recheck refuses an active escaped sibling' 3 '' "busy on ${peer}" check-radio slot 10 02:ab:00:00:00:0a

new_case
netdev slot 10 4 shared
: >"${FIXTURE}/slot/insert-lower"
expect 'late idle lower witness invalidates a renamed candidate in the profile roster' 0 '' '' profile-radios
for mode in ap-radios check-radio; do
  rm -rf "${SYSFS_NET}/lower"
  args=("${mode}")
  [[ "${mode}" != check-radio ]] || args+=(slot 10 02:ab:00:00:00:0a)
  expect "late idle lower witness rules out the target in ${mode}" 3 '' '-' "${args[@]}"
done

new_case
netdev slot 10 2 shared
prop slot replacement /org/freedesktop/NetworkManager/Devices/99
expect 'replaced NM object cannot certify idle' 1 '' 'object changed' check-radio slot 10 02:ab:00:00:00:0a
rm "${FIXTURE}/slot/replacement"
prop slot wire 'slot\089'
expect 'malformed NM escaping does not become an absent device' 1 '' '-' profile-radios
expect 'successful but malformed NM output does not admit the legacy-pin exception' 1 '' '-' wlan0-absent
rm "${FIXTURE}/slot/wire"
prop slot GENERAL.CON-UUID invalid
expect 'malformed occupancy UUID does not certify idle' 1 '' '-' check-radio slot 10 02:ab:00:00:00:0a
prop slot GENERAL.CON-UUID --
prop slot wire-capability 'u 4294967296'
expect 'out-of-range typed capabilities cannot admit a radio' 1 '' '-' ap-radios
rm "${FIXTURE}/slot/wire-capability"
prop slot GENERAL.NM-MANAGED malformed
expect 'a malformed Managed property is not unmanaged' 1 '' '-' profile-radios

new_case
octal_name=$'raw\x80\\377'
netdev "${octal_name}" 10 2 shared
prop "${octal_name}" wire 'raw\200\\377'
expect 'escaped byte and literal backslash before digits decode exactly once' 0 \
  "${octal_name}"$'\t10\t02:ab:00:00:00:0a' '' profile-radios
expect 'lossless decoded name rechecks via its object without a D-Bus string argument' 0 \
  '' '' check-radio "${octal_name}" 10 02:ab:00:00:00:0a

new_case
netdev slot 10 2 shared
netdev a-usb 11 2 usb
prop a-usb udev 'ID_BUS=usb'
# The management object has no sysfs netdev. Its group does, without an NM row.
group='group\@'
kernel_netdev "${group}" 12 3 shared
nm_device controller 13 wifi-p2p
prop controller IP-IFACE "${group}"
prop controller GENERAL.CON-UUID "${other}"
expect 'a stable active P2P group blocks its own PHY but not the resolved USB fallback' 0 "${usb}" "busy on ${group}" ap-radios
expect 'direct recheck rejects the stable active P2P data netdev' 3 '' "busy on ${group}" check-radio slot 10 02:ab:00:00:00:0a
expect 'direct recheck allows the positively separate PHY' 0 '' '' check-radio a-usb 11 02:ab:00:00:00:0b
prop controller GENERAL.CON-UUID "${owned}"
expect 'owned UUID on the data sibling never exempts it' 3 '' "busy on ${group}" check-radio slot 10 02:ab:00:00:00:0a "${owned}"
prop controller IP-IFACE slot
expect 'P2P UUID is not exempt when only the backing name matches' 3 '' '-' check-radio slot 10 02:ab:00:00:00:0a "${owned}"

new_case
netdev slot 10 2 shared
kernel_netdev group 12 3 shared
prop slot IP-IFACE group
prop slot GENERAL.CON-UUID "${owned}"
expect 'owned UUID is not exempt when only the nominal name matches' 3 '' 'busy on group' check-radio slot 10 02:ab:00:00:00:0a "${owned}"

new_case
netdev slot 10 2 shared
kernel_netdev group-a 12 3 away
kernel_netdev group-b 13 3 away
nm_device controller 14 wifi-p2p
prop controller GENERAL.CON-UUID "${other}"
for fault in unknown missing malformed absent-record changed; do
  prop controller IP-IFACE group-a
  rm -f "${FIXTURE}/controller/"{late-ip-iface,wire-ip-iface,omit-ip-iface}
  case "${fault}" in
    unknown) prop controller IP-IFACE '' ;;
    missing) prop controller IP-IFACE nonpresent ;;
    malformed) prop controller wire-ip-iface 'group\089' ;;
    absent-record) : >"${FIXTURE}/controller/omit-ip-iface" ;;
    changed) prop controller late-ip-iface group-b ;;
  esac
  expect "cannot certify idle with ${fault} P2P alias" 1 '' '-' check-radio slot 10 02:ab:00:00:00:0a
done
prop controller GENERAL.CON-UUID --
prop controller STATE '40 (connecting (prepare))'
prop controller IP-IFACE ''
rm "${FIXTURE}/controller/late-ip-iface"
expect 'activating P2P without UUID or backing evidence cannot certify idle' 1 '' '-' ap-radios
expect 'unresolved P2P does not affect the profile roster' 0 "${slot}" '' profile-radios

new_case
netdev slot 10 2 shared
kernel_netdev -- 12 3 shared
nm_device controller 13 wifi-p2p
prop controller IP-IFACE --
prop controller GENERAL.CON-UUID "${other}"
expect 'terse multiline preserves a literal double-dash backing netdev' 3 '' 'busy on --' check-radio slot 10 02:ab:00:00:00:0a
prop controller STATE '100 (connected)'
rm "${FIXTURE}/controller/GENERAL.CON-UUID"
expect 'an early backed object missing from the late dump cannot certify idle' 1 '' '-' check-radio slot 10 02:ab:00:00:00:0a

# shellcheck source=tests/lib/wifi-select-sampling-cases.sh
source "${HERE}/lib/wifi-select-sampling-cases.sh" "${other}" "${owned}" "${usb}" || exit 1

printf ' RESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
