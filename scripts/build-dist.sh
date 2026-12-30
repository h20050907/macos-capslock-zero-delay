#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${PROJECT_DIR}/dist"
TMP_DIR="$(mktemp -d)"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

mkdir -p "${DIST_DIR}"

build_universal() {
    local name="$1"
    local src="$2"
    shift 2
    local frameworks=("$@")

    local arm_bin="${TMP_DIR}/${name}-arm64"
    local x86_bin="${TMP_DIR}/${name}-x86_64"
    local out_bin="${DIST_DIR}/${name}"

    echo "=== 建置 ${name} ==="
    swiftc -O -swift-version 5 -target arm64-apple-macosx12.0 "${frameworks[@]}" "${src}" -o "${arm_bin}"

    if swiftc -O -swift-version 5 -target x86_64-apple-macosx12.0 "${frameworks[@]}" "${src}" -o "${x86_bin}"; then
        lipo -create "${arm_bin}" "${x86_bin}" -output "${out_bin}"
        echo "  架構：Universal (arm64 + x86_64)"
    else
        echo "  ⚠️ x86_64 切片建置失敗，改以 arm64 單架構輸出。"
        cp "${arm_bin}" "${out_bin}"
    fi

    chmod 755 "${out_bin}"
    codesign -f -s - "${out_bin}" >/dev/null 2>&1 || true
    file "${out_bin}"
    lipo -info "${out_bin}"
}

build_universal "capslock-guard" "${PROJECT_DIR}/src/capslock-guard.swift" -framework Cocoa -framework IOKit
build_universal "capslock-f18-switcher" "${PROJECT_DIR}/src/capslock-f18-switcher.swift" -framework Cocoa -framework Carbon -framework IOKit

echo
echo "✅ 預編譯產物已輸出至: ${DIST_DIR}"
