#!/usr/bin/env bash
# The shell boundary for the resolver's flattened KEY<TAB>VALUE records.
# shellcheck shell=bash

read_manifest_param() {
  IFS=$'\t' read -r "$1" "$2"
}

# A match leaves the pin key in BASH_REMATCH[1] for resolve_pins.
manifest_param_has_pin() {
  [[ "$1" =~ @versions:([A-Za-z0-9._-]+) ]]
}
