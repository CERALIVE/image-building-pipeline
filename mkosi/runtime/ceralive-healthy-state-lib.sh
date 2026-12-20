#!/bin/bash
# Requires ceralive-kernel-state-lib.sh. Compare fields from one validated receipt.
read_healthy_state() {
  local record
  kernel_read_document "$1" record && kernel_decode_health "${record}" "$2"
}
