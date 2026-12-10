#!/usr/bin/env bash
set -euo pipefail

auth_keyring_primary_fingerprints() {
  local keyring="$1"
  gpg --batch --show-keys --with-colons --fingerprint -- "${keyring}" 2>/dev/null \
    | awk -F: '
      $1=="pub" {
        primary_count++
        pending_primary=1
        if ($2 ~ /[deir]/ || $12 !~ /[sS]/ || $12 ~ /D/) invalid=1
        next
      }
      pending_primary && $1=="fpr" {
        print $10
        fingerprint_count++
        pending_primary=0
        next
      }
      $1=="sub" && ($2 ~ /[deir]/ || $12 ~ /D/) { invalid=1 }
      END {
        if (invalid || pending_primary || primary_count != fingerprint_count) exit 1
      }
    '
}

auth_keyring_has_exact_fingerprints() {
  local keyring="$1"
  shift
  (( $# > 0 )) || return 1

  local fingerprint actual expected
  for fingerprint in "$@"; do
    [[ "${fingerprint}" =~ ^[A-F0-9]{40}$ ]] || return 1
  done
  actual="$(auth_keyring_primary_fingerprints "${keyring}")" || return 1
  [[ -n "${actual}" ]] || return 1
  actual="$(LC_ALL=C sort -u <<<"${actual}")" || return 1
  expected="$(printf '%s\n' "$@" | LC_ALL=C sort -u)" || return 1
  [[ "${actual}" == "${expected}" ]]
}

auth_scan_package_index() {
  local index="$1" matcher="$2"
  shift 2
  awk "$@" '
    BEGIN { RS=""; FS="\n" }
    function matches(want_pkg, want_version, want_arch) {
      return pkg==want_pkg && (a==want_arch || a=="all") &&
             (want_version=="" || ver==want_version) && filename!="" && sha!=""
    }
    function legacy_row() { return filename "\t" sha "\t" ver }
    {
      pkg=""; ver=""; a=""; filename=""; sha=""; size=""; delete fields
      for (i=1; i<=NF; i++) {
        if ($i ~ /^[ \t]/ || index($i, ":")==0) continue
        key=tolower(substr($i, 1, index($i, ":")-1))
        value=$i; sub(/^[^:]*:[ \t]*/, "", value)
        fields[key]++
        if (key=="package") pkg=value
        else if (key=="version") ver=value
        else if (key=="architecture") a=value
        else if (key=="filename") filename=value
        else if (key=="sha256") sha=value
        else if (key=="size") size=value
      }
      match_stanza()
    }
  '"${matcher}" "${index}"
}

auth_lookup_package() {
  # identity output adds exact Architecture/Size for metadata-only discovery.
  local index="$1" package="$2" version="$3" arch="$4" format="${5:-legacy}" rows
  rows="$(auth_scan_package_index "${index}" '
    function match_stanza() {
      if (format=="identity")
        for (key in fields) if (fields[key]>1) invalid=1
      if (!matches(want_pkg, want_version, want_arch)) return
      if (format=="identity") {
        if (sha !~ /^[0-9a-f]{64}$/ || size !~ /^[1-9][0-9]*$/ ||
            filename ~ /[[:space:]]/) invalid=1
        printf "%s\t%s\t%s\t%s\t%s\n", filename, sha, ver, a, size
      } else {
        print legacy_row()
      }
    }
    END { if (invalid) exit 1 }
  ' -v want_pkg="${package}" -v want_version="${version}" -v want_arch="${arch}" \
      -v format="${format}")" || return 1
  [[ "$(grep -c . <<<"${rows}")" -eq 1 ]] || return 1
  printf '%s\n' "${rows}"
}

# One legacy row per dpkg-query TSV line, in input order. A blank denotes a
# missing or ambiguous match so the caller can fail at the original position.
auth_lookup_package_status() {
  local index="$1" status="$2"
  AUTH_PACKAGE_STATUS="${status}" auth_scan_package_index "${index}" '
    BEGIN {
      status=ENVIRON["AUTH_PACKAGE_STATUS"]
      RS="\n"
      while ((rc=(getline line < status)) > 0) {
        split(line, request, "\t")
        id=++requests
        version[id]=request[2]
        arch[id]=request[3]
        following[id]=head[request[1]]
        head[request[1]]=id
      }
      if (rc < 0) exit 1
      close(status)
      RS=""
    }
    function match_stanza(   id) {
      if (!(pkg in head)) return
      for (id=head[pkg]; id; id=following[id]) {
        if (matches(pkg, version[id], arch[id]) && ++count[id]==1)
          row[id]=legacy_row()
      }
    }
    END {
      for (id=1; id<=requests; id++)
        print (count[id]==1 ? row[id] : "")
    }
  '
}

auth_release_has_identity() {
  local release="$1" suite="$2" component="$3" arch="$4" codename="${5:-}"
  awk -v want_suite="${suite}" -v want_component="${component}" -v want_arch="${arch}" \
      -v want_codename="${codename}" '
    $1=="Suite:" { suite_count++; suite=$2; suite_fields=NF }
    $1=="Codename:" { codename_count++; codename=$2; codename_fields=NF }
    $1=="Architectures:" {
      architectures_count++
      for (i=2; i<=NF; i++) if ($i==want_arch) has_arch=1
    }
    $1=="Components:" {
      components_count++
      for (i=2; i<=NF; i++) if ($i==want_component) has_component=1
    }
    END {
      exit !(suite_count==1 && architectures_count==1 && components_count==1 &&
             suite==want_suite && suite_fields==2 && has_arch && has_component &&
             (want_codename=="" ||
              (codename_count==1 && codename_fields==2 && codename==want_codename)))
    }
  ' "${release}"
}

auth_verify_file() {
  local file="$1" expected="$2" actual
  actual="$(sha256sum "${file}" | cut -d' ' -f1)"
  [[ "${actual}" == "${expected}" ]]
}

auth_verify_release_to_file() {
  local keyring="$1" inrelease="$2" verified_release="$3"
  shift 3
  local work status plaintext actual expected fingerprint
  work="$(mktemp -d "$(dirname "${verified_release}")/.release-verify.XXXXXX")"
  status="${work}/status"
  plaintext="${work}/Release"

  if ! gpgv --status-fd 3 --keyring "${keyring}" --output "${plaintext}" \
      "${inrelease}" 3>"${status}"; then
    rm -rf "${work}"
    return 1
  fi
  if [[ ! -s "${plaintext}" ]]; then
    rm -rf "${work}"
    return 1
  fi

  if (( $# > 0 )); then
    for fingerprint in "$@"; do
      [[ "${fingerprint}" =~ ^[A-F0-9]{40}$ ]] || {
        rm -rf "${work}"
        return 1
      }
    done
    actual="$(awk '
      $2=="VALIDSIG" {
        fingerprint=$NF
        if (fingerprint !~ /^[A-Fa-f0-9]{40}$/) fingerprint=$3
        if (fingerprint ~ /^[A-Fa-f0-9]{40}$/) print toupper(fingerprint)
      }
    ' "${status}" | LC_ALL=C sort -u)" || {
      rm -rf "${work}"
      return 1
    }
    expected="$(printf '%s\n' "$@" | LC_ALL=C sort -u)" || {
      rm -rf "${work}"
      return 1
    }
    if [[ -z "${actual}" || "${actual}" != "${expected}" ]]; then
      rm -rf "${work}"
      return 1
    fi
  fi

  if ! mv -f "${plaintext}" "${verified_release}"; then
    rm -rf "${work}"
    return 1
  fi
  rm -rf "${work}"
}

auth_verify_release_signature() {
  local keyring="$1" inrelease="$2" verified_release
  shift 2
  verified_release="$(mktemp)"
  if ! auth_verify_release_to_file \
      "${keyring}" "${inrelease}" "${verified_release}" "$@"; then
    rm -f "${verified_release}"
    return 1
  fi
  rm -f "${verified_release}"
}

main() {
  local command="${1:-}"; shift || true
  case "${command}" in
    lookup)
      local index="" package="" version="" arch=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --index) index="$2"; shift 2 ;;
          --package) package="$2"; shift 2 ;;
          --version) version="$2"; shift 2 ;;
          --arch) arch="$2"; shift 2 ;;
          *) exit 2 ;;
        esac
      done
      auth_lookup_package "${index}" "${package}" "${version}" "${arch}"
      ;;
    verify-file)
      local file="" sha=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --file) file="$2"; shift 2 ;;
          --sha256) sha="$2"; shift 2 ;;
          *) exit 2 ;;
        esac
      done
      auth_verify_file "${file}" "${sha}"
      ;;
    verify-signature)
      local keyring="" inrelease=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --keyring) keyring="$2"; shift 2 ;;
          --inrelease) inrelease="$2"; shift 2 ;;
          *) exit 2 ;;
        esac
      done
      auth_verify_release_signature "${keyring}" "${inrelease}"
      ;;
    *) exit 2 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
