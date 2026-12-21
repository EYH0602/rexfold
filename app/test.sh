#!/usr/bin/env bash
# Builds and runs ReGroup unit tests. Needs no GhosttyKit and shows no window.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/.build/tests"
mkdir -p "${OUT_DIR}"

xcrun swiftc \
    -parse-as-library \
    -swift-version 6 \
    -module-cache-path "${OUT_DIR}/ModuleCache" \
    "${SCRIPT_DIR}/ReGroup/Models.swift" \
    "${SCRIPT_DIR}/ReGroup/ConfigStore.swift" \
    "${SCRIPT_DIR}/ReGroup/JSONText.swift" \
    "${SCRIPT_DIR}/ReGroup/LaunchArgs.swift" \
    "${SCRIPT_DIR}/ReGroup/ConfigReload.swift" \
    "${SCRIPT_DIR}/ReGroup/ConfigNotice.swift" \
    "${SCRIPT_DIR}/ReGroup/ConfigNoticeView.swift" \
    "${SCRIPT_DIR}/ReGroup/ActionButton.swift" \
    "${SCRIPT_DIR}/ReGroup/SessionBackend.swift" \
    "${SCRIPT_DIR}/ReGroup/TabReconciler.swift" \
    "${SCRIPT_DIR}/ReGroup/SSHForwarder.swift" \
    "${SCRIPT_DIR}/ReGroup/Theme.swift" \
    "${SCRIPT_DIR}/ReGroup/TabBarView.swift" \
    "${SCRIPT_DIR}/ReGroup/TabBarView+Drag.swift" \
    "${SCRIPT_DIR}/ReGroup/ConnectionStatus.swift" \
    "${SCRIPT_DIR}/ReGroup/EndpointStatusStripView.swift" \
    "${SCRIPT_DIR}"/Tests/*.swift \
    -o "${OUT_DIR}/ReGroupTests"

"${OUT_DIR}/ReGroupTests"
