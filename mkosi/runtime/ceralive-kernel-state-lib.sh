#!/bin/bash
# allow: SIZE_OK - one module owns validation, durable writes and recovery transitions for kernel state and overlays.
# Shared durable writer for kernel state and per-slot overlays (schema 1).
# Map forbidden bytes to one error byte before Bash can discard NUL. The sentinel retains
# every trailing newline for byte-exact write verification. Only JSON whitespace
# is allowed among control bytes. Return 2 for storage damage, not a schema error.
kernel_read_document() {
  local LC_ALL=C bytes
  [[ -f "$1" && ! -L "$1" && -r "$1" ]] || return 1
  bytes="$(LC_ALL=C tr '\000-\010\013\014\016-\037\177' '\001' <"$1" && printf .)" || return 2
  bytes="${bytes%.}"
  [[ "${bytes}" != *$'\001'* ]] || return 2
  kernel_json_valid "${bytes}" || return 1
  printf -v "$2" '%s' "${bytes}"
}

kernel_json_field() {
  local record
  kernel_read_document "$1" record && kernel_json_string "${record}" "$2"
}

kernel_json_string() {
  local value
  value="$(kernel_json_member "$1" "$2")" && kernel_json_unquote "${value}"
}

kernel_json_object() {
  local value
  value="$(kernel_json_member "$1" "$2")" && [[ "${value}" == \{* ]] && printf '%s' "${value}"
}

# Authority fields are unescaped ASCII strings emitted by the record writers.
kernel_json_unquote() {
  local string='^"([^"\\]*)"$'
  [[ "$1" =~ ${string} ]] && printf '%s' "${BASH_REMATCH[1]}"
}

kernel_uuid_valid() {
  [[ "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[1-8][[:xdigit:]]{3}-[89aAbB][[:xdigit:]]{3}-[[:xdigit:]]{12}$ ]]
}

kernel_utc_timestamp_valid() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T(0[0-9]|1[0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]+)?Z$ ]] &&
    date -u -d "$1" +%s >/dev/null 2>&1
}

# One decision for activation, health and both writers. Only a completed
# unselected install waits. A viable trial stays protected even after its
# selection has been saved. RAUC's pending status retains the OLD identity.
os_install_decision() {
  local dir=$1 slot=$2 running=$3 mode=$4 stamp=$5 count=$6 activation=$7 status=$8
  local selector="${BOOT_STATE_BIN:-ceralive-boot-state}" order primary file record
  OS_DECISION=unknown
  kernel_slot_valid "$slot" && kernel_slot_valid "$running" || return 1
  # With no OS identity, kernel admission and selector checks own the slot.
  if [[ -z $stamp && $status != pending ]]; then
    OS_DECISION=factory
    if [[ -n ${9:-} && $9 != "\"$running\"" ]]; then OS_DECISION=unresolved; fi
    return 0
  fi
  if [[ $mode != native ]]; then
    order="$("$selector" get-order)" && primary="$("$selector" get-primary)" || return 1
    if [[ $slot != "$running" && $primary == "$slot" ]]; then
      OS_DECISION=trial
      return 0
    fi
  fi
  # RAUC records a new timestamp and count even on failure. Older records
  # without a status still use the identity checks below.
  if [[ -n $status && $status != ok ]]; then
    OS_DECISION=incomplete
    return 0
  fi
  kernel_utc_timestamp_valid "$stamp" || return 1
  [[ -z $activation ]] || kernel_utc_timestamp_valid "$activation" || return 1
  OS_DECISION=waiting
  if [[ $mode == native ]]; then
    if [[ -n $activation ]]; then OS_DECISION=selected; fi
    return 0
  fi
  file="$dir/os-selected-$slot.json"
  record="{\"installed\":\"$stamp\",\"count\":$count}"
  if [[ $count =~ ^[1-9][0-9]{0,14}$ ]] && kernel_snapshot_matches "$file" "$record"$'\n'; then
    OS_DECISION=selected
    return 0
  fi
  # First place proves selection even after exhaustion. An older installation
  # can also be adopted from a listed slot or a confirmed local overlay.
  if [[ ${order%% *} == "$slot" ]] || { [[ -n $activation && $count =~ ^[1-9][0-9]{0,14}$ ]] &&
    { [[ " $order " == *" $slot "* ]] || (kernel_overlay_valid "$dir/slot-overlay-$slot.json" confirmed); }; }; then
    OS_DECISION=selected
    if [[ $mode == save ]]; then
      [[ $count =~ ^[1-9][0-9]{0,14}$ ]] && kernel_atomic_write "$file" "$record" || return 1
    fi
  fi
}

# Decode only RAUC's quoted scalar fields. Never source bundle text.
os_read_status() {
  local line key value slot_names='' slot_indexes='' idx position rootfs_count=0
  local -a names indexes
  local -A states=()
  declare -gA bootnames=() installed=() activated=() counts=() install_status=()
  primary='' booted='' booted_name='' other='' other_idx='' booted_idx=''
  while IFS= read -r line; do
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      RAUC_BOOT_PRIMARY|RAUC_SYSTEM_BOOTED_BOOTNAME|RAUC_SYSTEM_SLOTS|RAUC_SLOTS|\
      RAUC_SLOT_BOOTNAME_*|RAUC_SLOT_STATE_*|RAUC_SLOT_STATUS_STATUS_*|\
      RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*|RAUC_SLOT_STATUS_INSTALLED_COUNT_*|RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) ;;
      *) continue ;;
    esac
    [[ "$value" == "'"*"'" && ${#value} -ge 2 ]] || return 1
    value="${value:1:${#value}-2}"
    [[ "$value" != *"'"* ]] || return 1
    case "$key" in
      RAUC_BOOT_PRIMARY) primary="$value" ;;
      RAUC_SYSTEM_BOOTED_BOOTNAME) booted="$value" ;;
      RAUC_SYSTEM_SLOTS) slot_names="$value" ;;
      RAUC_SLOTS) slot_indexes="$value" ;;
      RAUC_SLOT_BOOTNAME_*) bootnames["${key##*_}"]="$value" ;;
      RAUC_SLOT_STATE_*) states["${key##*_}"]="$value" ;;
      RAUC_SLOT_STATUS_STATUS_*) install_status["${key##*_}"]="$value" ;;
      RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*) installed["${key##*_}"]="$value" ;;
      RAUC_SLOT_STATUS_INSTALLED_COUNT_*) counts["${key##*_}"]="$value" ;;
      RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) activated["${key##*_}"]="$value" ;;
    esac
  done <<<"$1"
  [[ -n $primary && -n $booted ]] || return 1
  read -r -a names <<<"$slot_names"
  read -r -a indexes <<<"$slot_indexes"
  [[ ${#names[@]} -eq ${#indexes[@]} ]] || return 1
  for position in "${!names[@]}"; do
    idx="${indexes[$position]}"
    [[ "$idx" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ "${names[$position]}" == rootfs.* ]] || continue
    kernel_slot_valid "${bootnames[$idx]:-}" || return 1
    rootfs_count=$((rootfs_count + 1))
    if [[ "${bootnames[$idx]}" == "$booted" ]]; then
      booted_name="${names[$position]}"
      booted_idx="$idx"
    else
      other="${names[$position]}"
      other_idx="$idx"
      [[ "${states[$idx]:-}" == inactive ]] || return 1
    fi
  done
  [[ $rootfs_count == 2 && -n $other_idx && -n $booted_idx && $booted_name != "$other" ]]
}

os_slot_decision() {
  local index=$2
  os_install_decision "$1" "${bootnames[$index]}" "$booted" "$3" \
    "${installed[$index]:-}" "${counts[$index]:-}" "${activated[$index]:-}" "${install_status[$index]:-}"
}

os_replaceable() {
  [[ $OS_DECISION == selected || $OS_DECISION == factory || $OS_DECISION == incomplete ]]
}

# Schema 1. Use the same predicates for command input, RAUC observations,
# persisted records and the identities read back after a write.
kernel_states='staging staged armed activating activated succeeded rolled_back failed'
kernel_state_valid() { [[ "$1" =~ ^[a-z_]+$ && " ${kernel_states} " == *" $1 "* ]]; }
kernel_slot_valid() { [[ "$1" == A || "$1" == B ]]; }
kernel_rootfs_valid() { [[ "$1" =~ ^rootfs[.][0-9]+$ ]]; }
kernel_digest_valid() { [[ "$1" =~ ^[a-f0-9]{64}$ ]]; }
kernel_build_valid() { [[ "$1" =~ ^[a-zA-Z0-9._:+-]+$ ]]; }
kernel_identity_keys='package version deb_sha256'
kernel_identity_valid() {
  local package="$1" version="$2" digest="$3"
  [[ "${version}" =~ ^[0-9]+[.][0-9]+[.][0-9]+-ceralive[1-9][0-9]*$ &&
     "${package}" == "linux-image-${version%%-ceralive*}-ceralive-rk3588" ]] &&
    kernel_digest_valid "${digest}"
}

kernel_base_valid() {
  kernel_rootfs_valid "$1" && kernel_digest_valid "$2" && kernel_digest_valid "$3" &&
    kernel_utc_timestamp_valid "$4" && [[ "$5" =~ ^[1-9][0-9]{0,14}$ ]]
}

kernel_health_valid() {
  kernel_uuid_valid "$1" && { kernel_slot_valid "$2" || kernel_rootfs_valid "$2"; } &&
    kernel_build_valid "$3" && kernel_digest_valid "$4" && kernel_utc_timestamp_valid "$5"
}

kernel_decode_health() {
  local key keys='boot_id slot build_id dpkg_status_sha256 recorded_at'
  local -n receipt="$2"
  kernel_json_read_object "$1" "$2" "${keys}" || return 1
  for key in ${keys}; do
    receipt[${key}]="$(kernel_json_unquote "${receipt[${key}]:-}")" || return 1
  done
  kernel_health_valid "${receipt[boot_id]}" "${receipt[slot]}" "${receipt[build_id]}" \
    "${receipt[dpkg_status_sha256]}" "${receipt[recorded_at]}"
}

# Adopted shared kernel reason vocabulary; journal detail is never serialized.
kernel_reason_json() {
  case "$1" in
    "") printf null ;;
    kernel_origin_mismatch|kernel_download_failed|kernel_staging_failed|kernel_identity_mismatch|kernel_boot_failed|kernel_interrupted)
      printf '"%s"' "$1" ;;
    *) return 1 ;;
  esac
}

kernel_atomic_write() {
  local file="$1" tmp persisted
  kernel_json_valid "$2" || return 1
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || return 1
  (umask 077; printf '%s\n' "$2" >"${tmp}") || return 1
  # -T: a directory at the record path is an error, never a destination to move into.
  if "${SYNC_BIN:-sync}" "${tmp}" &&
    mv -f -T -- "${tmp}" "${file}" &&
    "${SYNC_BIN:-sync}" "$(dirname "${file}")"; then
    if kernel_read_document "${file}" persisted && [[ "${persisted}" == "$2"$'\n' ]]; then
      return 0
    fi
    printf 'kernel state read-back failed: %s\n' "${file}" >&2
    return 1
  fi
  rm -f -- "${tmp}"
  return 1
}

# Machine-owned JSON only; validate the whole document before extracting fields.
# Neither jq nor Python ships in the production image.
kernel_json_grammar='(?(DEFINE)(?<s>"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*")(?<v>\s*(?:(?&s)|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null|(?&o)|(?&a))\s*)(?<o>\{\s*(?:(?&s)\s*:(?&v)(?:,\s*(?&s)\s*:(?&v))*)?\})(?<a>\[\s*(?:(?&v)(?:,(?&v))*)?\]))'
kernel_json_valid() {
  printf '%s' "$1" | grep -zPq "${kernel_json_grammar}\\A(?&v)\\z"
}

# Match members from the opening brace, consuming each skipped value whole.
# This prevents a nested value from masquerading as a member of this object.
kernel_json_member() {
  printf '%s' "$1" | grep -zoP "${kernel_json_grammar}\\A\\s*\\{\\s*(?:(?&s)\\s*:(?&v),\\s*)*?\"$2\"\\s*:\\s*\\K(?&v)(?=[,}])" |
    sed -z 's/[[:space:]]*$//' | tr -d '\0'
}

# Decode only the members of this object. Advance across each entire value
# before looking for the next key, and reject unknown or duplicate members.
kernel_json_read_object() {
  local -n fields="$2"
  local members pair key value pattern='^"([a-zA-Z_0-9]+)"[[:space:]]*:[[:space:]]*(.*)$'
  fields=()
  kernel_json_valid "$1" && [[ "$1" =~ ^[[:space:]]*\{ ]] || return 1
  [[ "$1" =~ ^[[:space:]]*\{[[:space:]]*\}[[:space:]]*$ ]] && return 0
  members="$(set -o pipefail
    printf '%s' "$1" |
      grep -zoP "${kernel_json_grammar}(?:\\A\\s*\\{|\\G,)\\s*\\K(?&s)\\s*:(?&v)(?=[,}])" | tr '\0' '\036'
  )" || return 1
  while IFS= read -r -d $'\036' pair; do
    [[ "${pair}" =~ ${pattern} ]] || return 1
    key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    [[ " $3 " == *" ${key} "* && ! -v "fields[${key}]" ]] || return 1
    fields["${key}"]="${value%"${value##*[![:space:]]}"}"
  done <<<"${members}"
}

# Empty snapshot means the file must still be absent.
kernel_snapshot_matches() {
  local current
  if [[ -z "$2" ]]; then
    [[ ! -e "$1" && ! -L "$1" ]]
  else
    kernel_read_document "$1" current && [[ "${current}" == "$2" ]]
  fi
}

# Replace only existing top-level members of a schema-checked snapshot.
kernel_json_edit() {
  local -A object=()
  local key result=''
  kernel_snapshot_matches "$1" "$2" || return 1
  kernel_json_read_object "$2" object "$3" || return 1
  shift 3
  while (($#)); do
    [[ $# -ge 2 && -v "object[$1]" ]] || return 1
    object[$1]="$2"
    shift 2
  done
  for key in "${!object[@]}"; do
    result+="${result:+,}\"${key}\":${object[${key}]}"
  done
  printf '{%s}' "${result}"
}

kernel_journal_keys="schema attempt ${kernel_identity_keys} target_slot booted_slot_at_stage boot_id_at_activation state reason timestamps acknowledged"
kernel_overlay_keys='status attempt kernel base_bundle_identity reason'

kernel_load_state() {
  KERNEL_STATE_FILE="$1/kernel-state.json"
  KERNEL_STATE="" KERNEL_RECORD="" KERNEL_TARGET="" KERNEL_BOOTED="" KERNEL_ATTEMPT=""
  kernel_load_quarantine "$1/kernel-quarantine.json" || return 1
  [[ -e "${KERNEL_STATE_FILE}" || -L "${KERNEL_STATE_FILE}" ]] || return 0
  kernel_read_document "${KERNEL_STATE_FILE}" KERNEL_RECORD || return 1
  local key value
  local -A journal=() stamps=()
  kernel_json_read_object "${KERNEL_RECORD}" journal "${kernel_journal_keys}" || return 1
  [[ "${journal[schema]:-}" == 1 && "${journal[acknowledged]-true}" =~ ^(true|false)$ ]] || return 1
  KERNEL_STATE="$(kernel_json_unquote "${journal[state]:-}")" &&
    KERNEL_ATTEMPT="$(kernel_json_unquote "${journal[attempt]:-}")" &&
    KERNEL_PACKAGE="$(kernel_json_unquote "${journal[package]:-}")" &&
    KERNEL_VERSION="$(kernel_json_unquote "${journal[version]:-}")" &&
    KERNEL_SHA="$(kernel_json_unquote "${journal[deb_sha256]:-}")" &&
    KERNEL_TARGET="$(kernel_json_unquote "${journal[target_slot]:-}")" &&
    KERNEL_BOOTED="$(kernel_json_unquote "${journal[booted_slot_at_stage]:-}")" || return 1
  KERNEL_ACTIVATION_BOOT=""
  if [[ "${journal[boot_id_at_activation]:-}" != null ]]; then
    KERNEL_ACTIVATION_BOOT="$(kernel_json_unquote "${journal[boot_id_at_activation]:-}")" || return 1
    kernel_uuid_valid "${KERNEL_ACTIVATION_BOOT}" || return 1
  fi
  kernel_uuid_valid "${KERNEL_ATTEMPT}" || return 1
  kernel_identity_valid "${KERNEL_PACKAGE}" "${KERNEL_VERSION}" "${KERNEL_SHA}" &&
    kernel_slot_valid "${KERNEL_TARGET}" && kernel_slot_valid "${KERNEL_BOOTED}" &&
    [[ "${KERNEL_TARGET}" != "${KERNEL_BOOTED}" ]] && kernel_state_valid "${KERNEL_STATE}" || return 1
  case "${KERNEL_STATE}" in
    activating|activated|succeeded|rolled_back)
      kernel_uuid_valid "${KERNEL_ACTIVATION_BOOT}" || return 1 ;;
  esac
  if [[ "${journal[reason]:-}" != null ]]; then
    value="$(kernel_json_unquote "${journal[reason]:-}")" && [[ -n "${value}" ]] &&
      kernel_reason_json "${value}" >/dev/null || return 1
  fi
  KERNEL_TIMESTAMPS="${journal[timestamps]:-}"
  kernel_json_read_object "${KERNEL_TIMESTAMPS}" stamps "${kernel_states}" || return 1
  [[ -v 'stamps[staging]' ]] || return 1
  for key in "${!stamps[@]}"; do
    value="$(kernel_json_unquote "${stamps[${key}]}")" && kernel_utc_timestamp_valid "${value}" || return 1
  done
  case "${KERNEL_STATE}" in
    staging|failed) ;;
    *) [[ -v 'stamps[staged]' ]] || return 1 ;;
  esac
}

# The activation lock covers the selector decision and journal update together.
# Writers that also need update and dpkg locks take those first, never in reverse.
kernel_lock_activation() {
  exec {KERNEL_LOCK_FD}>>"${CERALIVE_ACTIVATION_LOCK:-/run/lock/ceralive-rauc-activate.lock}" &&
    flock -w "$1" "${KERNEL_LOCK_FD}"
}

kernel_transition() {
  local next="$1" reason="${2:-}" boot="${3:-${KERNEL_ACTIVATION_BOOT}}" now record stamps
  case "${KERNEL_STATE}:${next}" in
    staged:armed|armed:staged|armed:activating|activating:activated|activating:armed|\
    activating:succeeded|activated:succeeded|activating:rolled_back|activated:rolled_back|\
    staging:staged|staging:failed|staged:failed|armed:failed|activating:failed|activated:failed) ;;
    *) printf 'unexpected kernel transition: %s -> %s\n' "${KERNEL_STATE}" "${next}" >&2; return 1 ;;
  esac
  reason="$(kernel_reason_json "${reason}")" || return 1
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  stamps="${KERNEL_TIMESTAMPS}"
  # Keep first-entry anchors, especially staged across disarm/recovery.
  if [[ -z "$(kernel_json_string "${stamps}" "${next}")" ]]; then
    stamps="${stamps%\}}"
    [[ "${stamps}" =~ ^\{[[:space:]]*$ ]] || stamps+=,
    stamps+="\"${next}\":\"${now}\"}"
  fi
  if [[ -n "${boot}" ]]; then
    kernel_uuid_valid "${boot}" || return 1
    boot="\"${boot}\""
  else
    boot=null
  fi
  record="$(kernel_json_edit "${KERNEL_STATE_FILE}" "${KERNEL_RECORD}" "${kernel_journal_keys}" state "\"${next}\"" \
    reason "${reason}" timestamps "${stamps}" boot_id_at_activation "${boot}")" || return 1
  # A finished attempt keeps no permission to switch.
  case "${next}" in succeeded|rolled_back|failed) rm -f -- "${KERNEL_STATE_FILE%/*}/activation-armed" || return 1 ;; esac
  kernel_atomic_write "${KERNEL_STATE_FILE}" "${record}" || return 1
  kernel_load_state "$(dirname "${KERNEL_STATE_FILE}")" &&
    [[ "${KERNEL_STATE}" == "${next}" && "${KERNEL_RECORD}" == "${record}"$'\n' ]]
}

# The exact journal and overlay pair a writer admitted. Empty means still absent.
kernel_grant_matches() {
  kernel_snapshot_matches "${KERNEL_STATE_FILE}" "${KERNEL_RECORD}" && kernel_snapshot_matches "$1" "$2"
}

kernel_invalidate_overlay() {
  kernel_uuid_valid "$2" &&
    kernel_atomic_write "$1" "{\"status\":\"invalid\",\"attempt\":\"$2\",\"reason\":\"kernel_staging\"}"
}

# An invalidation carries an attempt but never vouches for the slot's bytes.
kernel_load_overlay() {
  local file="$1" record key reason
  local -A overlay=() base=() kernel=()
  KERNEL_OVERLAY_RECORD="" KERNEL_OVERLAY_KERNEL=""
  kernel_read_document "${file}" record || return $?
  kernel_json_read_object "${record}" overlay "${kernel_overlay_keys}" || return 1
  KERNEL_OVERLAY_STATUS="$(kernel_json_unquote "${overlay[status]:-}")" &&
    KERNEL_OVERLAY_ATTEMPT="$(kernel_json_unquote "${overlay[attempt]:-}")" &&
    kernel_uuid_valid "${KERNEL_OVERLAY_ATTEMPT}" || return 1
  case "${KERNEL_OVERLAY_STATUS}" in
    invalid) [[ "${#overlay[@]}" == 3 && "${overlay[reason]:-}" == '"kernel_staging"' ]]; return $? ;;
    pending|confirmed) [[ "${#overlay[@]}" == 5 ]] || return 1 ;;
    *) return 1 ;;
  esac
  if [[ "${overlay[reason]}" != null ]]; then
    reason="$(kernel_json_unquote "${overlay[reason]}")" && [[ "${reason}" =~ ^[a-z][a-z0-9_]*$ ]] || return 1
  fi
  kernel_json_read_object "${overlay[base_bundle_identity]:-}" base 'slot bundleHash checksum installedAt installedCount' &&
    kernel_json_read_object "${overlay[kernel]:-}" kernel "${kernel_identity_keys}" || return 1
  for key in slot bundleHash checksum installedAt; do
    base[${key}]="$(kernel_json_unquote "${base[${key}]:-}")" || return 1
  done
  kernel_base_valid "${base[slot]}" "${base[bundleHash]}" "${base[checksum]}" \
    "${base[installedAt]}" "${base[installedCount]:-}" || return 1
  kernel_identity_valid "$(kernel_json_unquote "${kernel[package]:-}")" \
    "$(kernel_json_unquote "${kernel[version]:-}")" "$(kernel_json_unquote "${kernel[deb_sha256]:-}")" || return 1
  KERNEL_OVERLAY_RECORD="${record}" KERNEL_OVERLAY_KERNEL="${overlay[kernel]}"
}

kernel_overlay_valid() {
  kernel_load_overlay "$1" && [[ "${KERNEL_OVERLAY_STATUS}" == "$2" ]]
}

# kernel_overlay_matches <file> <status> — a valid overlay bound to the loaded attempt.
kernel_overlay_matches() {
  kernel_overlay_valid "$1" "$2" && kernel_overlay_bound
}

kernel_overlay_bound() {
  [[ "${KERNEL_OVERLAY_ATTEMPT}" == "${KERNEL_ATTEMPT}" &&
     "$(kernel_json_string "${KERNEL_OVERLAY_KERNEL}" package)" == "${KERNEL_PACKAGE}" &&
     "$(kernel_json_string "${KERNEL_OVERLAY_KERNEL}" version)" == "${KERNEL_VERSION}" &&
     "$(kernel_json_string "${KERNEL_OVERLAY_KERNEL}" deb_sha256)" == "${KERNEL_SHA}" ]]
}

# Disarm survives an older journal. Keep the pending identity for explicit rearm.
kernel_pending_reason() {
  local file="${KERNEL_STATE_FILE%/*}/slot-overlay-${KERNEL_TARGET}.json" record
  record="$(kernel_json_edit "${file}" "${KERNEL_OVERLAY_RECORD}" "${kernel_overlay_keys}" reason "$1")" &&
    kernel_atomic_write "${file}" "${record}"
}

kernel_quarantine_entry() {
  printf '{"package":"%s","version":"%s","deb_sha256":"%s"}' "${KERNEL_PACKAGE}" "${KERNEL_VERSION}" "${KERNEL_SHA}"
}

# Called under the activation lock with a matching pending overlay.
kernel_reconcile_arm() {
  [[ "${KERNEL_STATE}" == armed ]] || return 0
  if [[ "${KERNEL_QUARANTINE}" == *"$(kernel_quarantine_entry)"* ]]; then
    kernel_transition failed kernel_boot_failed
  elif [[ "$(kernel_json_member "${KERNEL_OVERLAY_RECORD}" reason)" == '"disarmed"' ]]; then
    kernel_transition staged && rm -f -- "${KERNEL_STATE_FILE%/*}/activation-armed" &&
      "${SYNC_BIN:-sync}" "${KERNEL_STATE_FILE%/*}"
  fi
}

# Each quarantine entry is flat and its three values cannot contain braces.
# Consume the entire validated array, never strip whitespace from string values.
kernel_load_quarantine() {
  local record rest item package version sha
  local first='^[[:space:]]*\[[[:space:]]*(.*)\][[:space:]]*$'
  local element='^(\{[^{}]*\})[[:space:]]*(,[[:space:]]*)?(.*)$'
  local -A identity=()
  KERNEL_QUARANTINE=''
  [[ -e "$1" || -L "$1" ]] || return 0
  kernel_read_document "$1" record && [[ "${record}" =~ ${first} ]] || return 1
  rest="${BASH_REMATCH[1]}"
  while [[ -n "${rest}" ]]; do
    [[ "${rest}" =~ ${element} ]] || return 1
    item="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[3]}"
    kernel_json_read_object "${item}" identity "${kernel_identity_keys}" || return 1
    package="$(kernel_json_unquote "${identity[package]:-}")" &&
      version="$(kernel_json_unquote "${identity[version]:-}")" &&
      sha="$(kernel_json_unquote "${identity[deb_sha256]:-}")" || return 1
    kernel_identity_valid "${package}" "${version}" "${sha}" || return 1
    KERNEL_QUARANTINE+="${KERNEL_QUARANTINE:+,}{\"package\":\"${package}\",\"version\":\"${version}\",\"deb_sha256\":\"${sha}\"}"
  done
}

# Only a verified source may retire an inconsistent record. Keep its bytes for
# inspection, never read the saved copy as authority, and never grant a trial.
kernel_retire_inconsistent() {
  local dir="$1" file="$1/kernel-state.json"
  [[ ! -e "$dir/kernel-stage-intent.json" && ! -L "$dir/kernel-stage-intent.json" ]] || return 1
  if ! kernel_load_quarantine "$dir/kernel-quarantine.json"; then
    file="$dir/kernel-quarantine.json"
  fi
  [[ -f "$file" && ! -L "$file" ]] && cat "$file" >/dev/null &&
    mv -T --backup=numbered -- "$file" "$file.inconsistent" &&
    "${SYNC_BIN:-sync}" "$dir" && kernel_load_state "$dir" || return 1
  case "$KERNEL_STATE" in
    rolled_back) kernel_reconcile_terminal "$2" ;;
    staging|staged|armed|activating|activated) kernel_transition failed kernel_interrupted ;;
  esac
}

kernel_reconcile_terminal() {
  local dir file record entry
  dir="$(dirname "${KERNEL_STATE_FILE}")"
  case "${KERNEL_STATE}" in
    succeeded)
      [[ "$1" == "${KERNEL_TARGET}" ]] || return 0
      file="${dir}/slot-overlay-${KERNEL_TARGET}.json"
      # A later verified mirror or full install may have retired this overlay.
      [[ -e "${file}" || -L "${file}" ]] || return 0
      kernel_overlay_valid "${file}" confirmed && return 0
      kernel_overlay_matches "${file}" pending || return 1
      record="$(kernel_json_edit "${file}" "${KERNEL_OVERLAY_RECORD}" "${kernel_overlay_keys}" status '"confirmed"')" || return 1
      kernel_atomic_write "${file}" "${record}" && kernel_overlay_matches "${file}" confirmed ;;
    rolled_back)
      file="${dir}/kernel-quarantine.json"
      kernel_load_quarantine "${file}" || return 1
      entry="$(kernel_quarantine_entry)"
      [[ "${KERNEL_QUARANTINE}" != *"${entry}"* ]] || return 0
      kernel_atomic_write "${file}" "[${KERNEL_QUARANTINE}${KERNEL_QUARANTINE:+,}${entry}]" ;;
  esac
}

kernel_running_identity_matches() {
  local installed package="$1" version="$2"
  [[ "$("${UNAME_BIN:-uname}" -r)" == "${package#linux-image-}" ]] || return 1
  installed="$("${DPKG_QUERY_BIN:-dpkg-query}" -W -f="\${Status}\t\${Version}\n" "${package}")" || return 1
  # The stager holds the kernel package, so dpkg reports "hold", not "install", as the wanted state.
  [[ "${installed}" == $'install ok installed\t'"${version}" ||
     "${installed}" == $'hold ok installed\t'"${version}" ]]
}

# A slot vouches for itself. Both writers invalidate its overlay before their first
# write, so an absent or confirmed overlay never sits beside partly written bytes.
# The journal speaks only for a slot still on trial.
kernel_booted_identity() {
  local slot="$1" file="${KERNEL_STATE_FILE%/*}/slot-overlay-$1.json"
  if [[ ! -e "${file}" && ! -L "${file}" ]]; then
    KERNEL_OVERLAY_STATUS="" KERNEL_OVERLAY_RECORD=""
    [[ "${KERNEL_TARGET:-}" != "${slot}" || ! "${KERNEL_STATE}" =~ ^(staging|staged|armed|activating|activated)$ ]]
    return $?
  fi
  KERNEL_OVERLAY_STATUS=damaged
  kernel_load_overlay "${file}" || return 1
  case "${KERNEL_OVERLAY_STATUS}:${KERNEL_STATE}" in
    confirmed:*) ;;
    pending:activating|pending:activated|pending:succeeded)
      [[ "${slot}" == "${KERNEL_TARGET}" && "$2" != "${KERNEL_ACTIVATION_BOOT}" ]] &&
        kernel_overlay_bound || return 1 ;;
    *) return 1 ;;
  esac
  kernel_running_identity_matches "$(kernel_json_string "${KERNEL_OVERLAY_KERNEL}" package)" \
    "$(kernel_json_string "${KERNEL_OVERLAY_KERNEL}" version)"
}

# Unlist a slot without touching the other one's retries. Refuses to leave nothing
# listed. Always rewrites: an earlier rename may be visible but not yet flushed.
kernel_exclude_refused_target() {
  local selector="${BOOT_STATE_BIN:-ceralive-boot-state}" target="${1:-${KERNEL_TARGET}}" source=A left
  [[ "${target}" != A ]] || source=B
  [[ " $("${selector}" get-order) " == *" ${source} "* ]] && left="$("${selector}" get-left "${source}")" &&
    "${selector}" set-state "${target}" bad &&
    [[ "$("${selector}" get-order)" == "${source}" && "$("${selector}" get-left "${source}")" == "${left}" ]]
}

# A refused trial also leaves the list, so the next start is the other slot. A root
# that was confirmed, or whose record cannot be read, only loses this renewal.
kernel_admit_booted() {
  kernel_booted_identity "$1" "$2" && return 0
  [[ "${KERNEL_OVERLAY_STATUS}" == confirmed ]] ||
    kernel_exclude_refused_target "$1" || printf 'cannot unlist refused slot %s\n' "$1" >&2
  return 1
}

# A switch puts the trial first, even after its retries run out. A verified
# replacement listed behind the source cannot be that trial.
kernel_replaced_trial() {
  [[ "${KERNEL_STATE}" == activat* && "${KERNEL_BOOTED}" == "$1" &&
     "$2" == "$1 ${KERNEL_TARGET}" ]] || return 1
  local file="${KERNEL_STATE_FILE%/*}/slot-overlay-${KERNEL_TARGET}.json"
  [[ ! -e "${file}" && ! -L "${file}" ]] || kernel_overlay_valid "${file}" confirmed
}

# The running slot is judged first and alone. Nothing found on OTHER can refuse it.
kernel_reconcile_boot() {
  local slot="$1" boot="$2" other=A order overlay selector="${BOOT_STATE_BIN:-ceralive-boot-state}"
  [[ "${slot}" != A ]] || other=B
  overlay="${KERNEL_STATE_FILE%/*}/slot-overlay-${other}.json"
  KERNEL_CONFIRM_PENDING=0
  kernel_admit_booted "${slot}" "${boot}" || return 1
  if [[ "${KERNEL_TARGET:-}" == "${slot}" ]]; then
    # A confirmed running root cannot still be the unfinished target.
    if [[ "${KERNEL_OVERLAY_STATUS}" == confirmed && "${KERNEL_STATE}" =~ ^(staging|staged|armed|activating|activated)$ ]]; then
      kernel_transition failed kernel_interrupted
      return $?
    fi
    if [[ "${KERNEL_OVERLAY_STATUS}:${KERNEL_STATE}" == pending:activat* ]]; then
      # Running the target proves the switch, even if its last write was cut.
      [[ "${KERNEL_STATE}" == activated ]] || kernel_transition activated || return 1
      KERNEL_CONFIRM_PENDING=1
      return 0
    fi
    kernel_reconcile_terminal "${slot}"
    return $?
  fi
  if [[ "${KERNEL_STATE}" == activat* ]]; then
    order="$("${selector}" get-order)" || return 1
    if kernel_replaced_trial "${slot}" "${order}"; then
      kernel_transition failed kernel_interrupted
      return $?
    fi
  fi
  # A verified mirror or install has replaced whatever the journal describes.
  if kernel_overlay_valid "${overlay}" confirmed; then return 0; fi
  case "${KERNEL_STATE}" in
    rolled_back) kernel_reconcile_terminal "${slot}" || return 1 ;;
    staged|armed|activating|activated)
      [[ -n "${order:-}" ]] || order="$("${selector}" get-order)" || return 1
      if [[ "${KERNEL_STATE}" != activated ]] && ! kernel_overlay_matches "${overlay}" pending; then
        kernel_exclude_refused_target || return 1
        # Recovery owns a damaged `staged` attempt. If it was still listed, confirm on the next run.
        if [[ "${KERNEL_STATE}" == staged ]]; then [[ "${order}" == "${slot}" ]]; else kernel_transition failed kernel_identity_mismatch; fi
        return $?
      fi
      kernel_reconcile_arm || return 1
      if [[ "${KERNEL_STATE}" == activating && " ${order} " != *" ${other} "* && -e "${KERNEL_STATE_FILE%/*}/activation-armed" ]]; then
        # Interrupted before the switch: the permission is still unspent.
        kernel_transition armed
        return $?
      fi
      if [[ "${KERNEL_STATE}" == activat* ]]; then
        [[ "${boot}" != "${KERNEL_ACTIVATION_BOOT}" ]] || return 0
        if [[ "$("${selector}" get-primary)" == "${other}" && "$("${selector}" get-state "${other}")" == good ]]; then return 0; fi
        # Persist selection before unlisting erases its proof. Otherwise a
        # cut here makes the remaining marker look like an unused arm.
        if [[ ${KERNEL_STATE} == activating && " $order " == *" $other "* ]]; then
          kernel_transition activated || return 1
        fi
        kernel_exclude_refused_target && kernel_transition rolled_back kernel_boot_failed && kernel_reconcile_terminal "${slot}"
        return $?
      fi ;;
  esac
  # Without a live trial an unproven slot is never offered. Native GRUB has no list.
  [[ ! -e "${overlay}" && ! -L "${overlay}" ]] || ! command -v "${selector}" >/dev/null ||
    [[ " $("${selector}" get-order) " != *" ${other} "* ]] || kernel_exclude_refused_target "${other}"
}

kernel_confirm_boot() {
  [[ "${KERNEL_CONFIRM_PENDING:-0}" == 1 ]] || return 0
  kernel_transition succeeded && kernel_reconcile_terminal "${KERNEL_TARGET}"
}
