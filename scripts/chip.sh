#!/bin/sh
set -eu
cpu=$(/usr/sbin/sysctl -n machdep.cpu.brand_string)
chip=$(printf '%s\n' "$cpu" | sed -nE 's/^Apple (M[1-9][0-9]*)( .*)?$/\1/p')
if [ -z "$chip" ]; then
    echo "仅支持 Apple M 系列芯片" >&2
    exit 1
fi
printf 'KeyboardMonitor %s\n' "$chip"
