#!/usr/bin/env bash
# The digest binds the .deb ARCHIVE FILE, never installed or post-prune content.
# Index arguments must come from the existing dual-signature BSP verification.

firmware_content_read() {
  local check_spec=false
  if (( $# > 1 )); then check_spec=true; fi
  jq -ers --arg spec "${2-}" --argjson check_spec "${check_spec}" '
    def positive_integer: type == "number" and . >= 1 and . <= 2147483647 and floor == .;
    def bounded_epoch:
      if test("^[0-9]+:") then
        (split(":")[0] | sub("^0+"; "")) as $epoch |
        $epoch == "" or (($epoch | length) <= 10 and ($epoch | tonumber) <= 2147483647)
      else true end;
    def debian_version:
      type == "string" and
      test("\\A(?:(?:[0-9]+:)[0-9][0-9A-Za-z.+:~]*(?:-[0-9A-Za-z.+:~-]*)?|[0-9][0-9A-Za-z.+~]*(?:-[0-9A-Za-z.+~-]*)?)\\z")
      and ((contains("-") | not) or test("-[0-9A-Za-z.+~]+\\z")) and bounded_epoch;
    if length != 1 then error("expected one firmware pin") else .[0] end |
    if type != "object" then error("expected firmware pin object") else . end |
    if keys != ["architecture","archive_sha256","compressed_bytes","installed_kib","package","version"]
      then error("firmware pin keys differ") else . end |
    if .package != "armbian-firmware-full" or (.version | debian_version | not) or .architecture != "all"
      then error("firmware pin identity differs") else . end |
    if $check_spec and $spec != (.package + "=" + .version)
      then error("firmware pin differs from selected spec") else . end |
    if (.archive_sha256 | type) != "string" then error("archive SHA256 must be a string") else . end |
    if (.archive_sha256 | length) != 64 or (.archive_sha256 | test("^[0-9a-f]{64}$") | not)
      then error("malformed archive SHA256") else . end |
    if (.compressed_bytes | positive_integer | not) or (.installed_kib | positive_integer | not)
      then error("firmware pin sizes must be positive bounded integers") else . end |
    [.package,.version,.architecture,.archive_sha256,.compressed_bytes,.installed_kib] | @tsv
  ' "$1"
}

firmware_content_assert_index() {
  local pin="$1" index="$2" spec="$3" expected actual
  expected="$(firmware_content_read "${pin}" "${spec}")" || return 1
  actual="$(awk -v version="${spec#*=}" '
    BEGIN { RS=""; FS="\n"; OFS="\t" }
    {
      delete fields; delete counts
      for(i=1;i<=NF;i++) {
        colon=index($i,": ")
        if(colon) {key=substr($i,1,colon-1); fields[key]=substr($i,colon+2); counts[key]++}
      }
      if(fields["Package"]=="armbian-firmware-full" && "v" fields["Version"]=="v" version) {
        matches++
        split("Package Version Architecture SHA256 Size Installed-Size Filename",required," ")
        for(i in required) if(counts[required[i]]!=1) invalid=1
        print fields["Package"],fields["Version"],fields["Architecture"],fields["SHA256"],fields["Size"],fields["Installed-Size"]
      }
    }
    END {if(matches!=1 || invalid) exit 1}
  ' "${index}")" || return 1
  if [[ "${actual}" != "${expected}" ]]; then
    printf 'firmware archive pin disagrees with authenticated package record\n' >&2
    return 1
  fi
}

firmware_content_assert_archive() {
  local pin="$1" deb="$2" record pkg version arch sha bytes kib
  shift 2
  record="$(firmware_content_read "${pin}" "$@")" || return 1
  IFS=$'\t' read -r pkg version arch sha bytes kib <<<"${record}"
  assert_deb_identity "${deb}" "${pkg}" "${version}" "${arch}" &&
    auth_verify_file "${deb}" "${sha}" &&
    [[ "$(stat -c %s "${deb}")" == "${bytes}" ]] &&
    [[ "$(deb_control_field "${deb}" Installed-Size)" == "${kib}" ]]
}
