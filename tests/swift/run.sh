#!/bin/bash
# 二度寝防止の時刻の計算のテスト（Mac の swiftc だけで動く）
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -o "$OUT/test" Stellise/SnoozeGuardPlan.swift tests/swift/main.swift
"$OUT/test"
