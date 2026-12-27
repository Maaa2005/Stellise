#!/bin/bash
# bash tests/swift/event-tracker.sh（Mac。Firebase・署名・通信は不要）
set -euo pipefail
cd "$(dirname "$0")/../.."
# アプリの実装と代用品を同じモジュールで実行する。変更するのは Firebase の import だけ。
awk '$0 != "import FirebaseAuth"' Stellise/EventTracker.swift tests/swift/event-tracker.swift | xcrun swift -
