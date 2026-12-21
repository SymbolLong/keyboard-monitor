#!/bin/sh
set -eu
cpu=$(/usr/sbin/sysctl -n machdep.cpu.brand_string)
case "$cpu" in
  "Apple M1"|"Apple M1 "*) echo 'KeyboardMonitor M1' ;;
  "Apple M4"|"Apple M4 "*) echo 'KeyboardMonitor M4' ;;
  *) echo "未配置签名的芯片 $cpu" >&2; exit 1 ;;
esac
