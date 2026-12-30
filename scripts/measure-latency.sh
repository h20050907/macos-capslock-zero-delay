#!/usr/bin/env bash
set -euo pipefail

echo "=========================================="
echo " macOS Caps Lock 即時延遲監測 (log stream)"
echo "=========================================="
echo "請連續輕按 Caps Lock 5 次觀察延遲（單位：ns，1,000,000 ns = 1 ms）"
echo "按 Ctrl+C 結束監測。"
echo

exec /usr/bin/log stream --level info --style compact --predicate \
    '(subsystem == "com.apple.iohid" AND (eventMessage CONTAINS[c] "Set capslock state" OR eventMessage CONTAINS[c] "updateCapslockLED" OR (eventMessage CONTAINS[c] "Event latency" AND eventMessage CONTAINS[c] "type:3"))) OR (subsystem == "com.apple.universalcontrol" AND eventMessage CONTAINS[c] "Caps Lock") OR eventMessage CONTAINS[c] "Set LED 0x2"'
