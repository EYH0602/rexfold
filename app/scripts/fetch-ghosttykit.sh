#!/usr/bin/env bash
# Downloads the pinned GhosttyKit.xcframework (app/GhosttyKit.lock), verifies its SHA-256,
# and unpacks it to app/.build/vendor/GhosttyKit.xcframework. Re-runs are no-ops when current.
#
# Env:
#   GHOSTTYKIT_ZIP  Use a local copy of the zip instead of downloading (still checksum-verified).
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../GhosttyKit.lock
source "${APP_DIR}/GhosttyKit.lock"

VENDOR_DIR="${APP_DIR}/.build/vendor"
DEST="${VENDOR_DIR}/GhosttyKit.xcframework"
STAMP="${VENDOR_DIR}/GhosttyKit.sha256"
ZIP="${VENDOR_DIR}/GhosttyKit.xcframework.zip"

if [[ -d "${DEST}" && -f "${STAMP}" && "$(cat "${STAMP}")" == "${GHOSTTYKIT_SHA256}" ]]; then
    echo "GhosttyKit up to date: ${DEST}"
    exit 0
fi

mkdir -p "${VENDOR_DIR}"

if [[ -n "${GHOSTTYKIT_ZIP:-}" ]]; then
    echo "Using local zip: ${GHOSTTYKIT_ZIP}"
    cp "${GHOSTTYKIT_ZIP}" "${ZIP}.part"
else
    echo "Downloading ${GHOSTTYKIT_URL}"
    curl --fail --location --retry 3 --proto '=https' --tlsv1.2 -o "${ZIP}.part" "${GHOSTTYKIT_URL}"
fi

ACTUAL="$(shasum -a 256 "${ZIP}.part" | awk '{print $1}')"
if [[ "${ACTUAL}" != "${GHOSTTYKIT_SHA256}" ]]; then
    rm -f "${ZIP}.part"
    echo "error: GhosttyKit checksum mismatch" >&2
    echo "  expected ${GHOSTTYKIT_SHA256}" >&2
    echo "  actual   ${ACTUAL}" >&2
    exit 1
fi
mv "${ZIP}.part" "${ZIP}"

STAGING="$(mktemp -d "${VENDOR_DIR}/unpack.XXXXXX")"
trap 'rm -rf "${STAGING}"' EXIT
ditto -x -k "${ZIP}" "${STAGING}"

UNPACKED="$(find "${STAGING}" -maxdepth 2 -type d -name 'GhosttyKit.xcframework' | head -n 1)"
if [[ -z "${UNPACKED}" ]]; then
    echo "error: GhosttyKit.xcframework not found inside ${ZIP}" >&2
    exit 1
fi

rm -rf "${DEST}"
mv "${UNPACKED}" "${DEST}"
echo "${GHOSTTYKIT_SHA256}" > "${STAMP}"
rm -f "${ZIP}"
echo "GhosttyKit ready: ${DEST} (Ghostty ${GHOSTTYKIT_GHOSTTY_COMMIT:0:12}, module ${GHOSTTYKIT_MODULE})"
