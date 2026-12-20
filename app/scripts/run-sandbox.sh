#!/usr/bin/env bash
set -euo pipefail

# Spins up a strictly disposable, isolated Herdr 0.9.5 sandbox under /tmp/rg-*
# (never touches live user Herdr sessions), seeds 2 workspaces / 3 panes with
# realistic calm content + activity states, writes a temporary ReGroup
# workspace.json (including 1 simulated offline remote host), and launches ReGroup.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_BIN="${APP_DIR}/.build/ReGroup.app/Contents/MacOS/ReGroup"
BRIDGE_BIN="${BRIDGE_BIN:-${APP_DIR}/bridge/.build/regroup-herdr-bridge}"
HERDR_BIN="${HERDR_BIN:-/Users/yfhe/.local/bin/herdr}"

if [[ ! -x "${APP_BIN}" ]]; then
    echo "error: ReGroup.app not built yet. Run ./app/build.sh first." >&2
    exit 1
fi

if [[ ! -x "${HERDR_BIN}" ]]; then
    echo "error: herdr binary not found at ${HERDR_BIN}" >&2
    exit 1
fi

# Short /tmp path respects macOS 104-byte Unix domain socket sun_path limit.
SANDBOX="$(mktemp -d /tmp/rg-XXXXXX)"
SESSION="rgsb"
SOCK="${SANDBOX}/xdg/herdr/sessions/${SESSION}/herdr.sock"
mkdir -p "${SANDBOX}/home" "${SANDBOX}/xdg" "${SANDBOX}/state" "${SANDBOX}/run" "${SANDBOX}/proj"

echo "Sandbox dir: ${SANDBOX}"

# Build a clean minimal config for isolated Herdr server
cat > "${SANDBOX}/herdr.toml" << 'EOF'
[remote]
manage_ssh_config = false
EOF

cleanup() {
    echo "Cleaning up sandbox ${SANDBOX}..."
    if [[ -n "${HERDR_PID:-}" ]]; then
        env -i HOME="${SANDBOX}/home" XDG_CONFIG_HOME="${SANDBOX}/xdg" XDG_STATE_HOME="${SANDBOX}/state" \
            XDG_RUNTIME_DIR="${SANDBOX}/run" HERDR_HOME="${SANDBOX}/home/.herdr" \
            "${HERDR_BIN}" --session "${SESSION}" server stop >/dev/null 2>&1 || true
        kill "${HERDR_PID}" 2>/dev/null || true
    fi
    rm -rf "${SANDBOX}"
}
trap cleanup EXIT INT TERM

# Start isolated headless Herdr server
env -i \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" \
    LANG="en_US.UTF-8" \
    LC_ALL="en_US.UTF-8" \
    HOME="${SANDBOX}/home" \
    XDG_CONFIG_HOME="${SANDBOX}/xdg" \
    XDG_STATE_HOME="${SANDBOX}/state" \
    XDG_RUNTIME_DIR="${SANDBOX}/run" \
    HERDR_HOME="${SANDBOX}/home/.herdr" \
    HERDR_CONFIG_PATH="${SANDBOX}/herdr.toml" \
    HERDR_LOG="${SANDBOX}/herdr.log" \
    "${HERDR_BIN}" server --session "${SESSION}" >"${SANDBOX}/server.out" 2>&1 &
HERDR_PID=$!

# Wait for socket
for _ in $(seq 1 50); do
    if [[ -S "${SOCK}" ]]; then break; fi
    sleep 0.1
done
if [[ ! -S "${SOCK}" ]]; then
    echo "error: isolated Herdr socket never appeared at ${SOCK}" >&2
    cat "${SANDBOX}/server.out" >&2 || true
    exit 1
fi

hcli() {
    env -i \
        PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" \
        HOME="${SANDBOX}/home" \
        XDG_CONFIG_HOME="${SANDBOX}/xdg" \
        XDG_STATE_HOME="${SANDBOX}/state" \
        XDG_RUNTIME_DIR="${SANDBOX}/run" \
        HERDR_HOME="${SANDBOX}/home/.herdr" \
        "${HERDR_BIN}" --session "${SESSION}" "$@"
}

# Create workspace 1 (ReGroup) with 2 split panes in tab 1 + 1 background tab
WS1_JSON="$(hcli workspace create --label "ReGroup" --cwd "${SANDBOX}/proj")"
WS1_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["workspace"]["workspace_id"])' <<< "${WS1_JSON}")"
TAB1_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["tab"]["tab_id"])' <<< "${WS1_JSON}")"
PANE1_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' <<< "${WS1_JSON}")"

SPLIT_JSON="$(hcli pane split --direction right --pane "${PANE1_ID}" --cwd "${SANDBOX}/proj")"
PANE2_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["pane"]["pane_id"])' <<< "${SPLIT_JSON}")"

TAB2_JSON="$(hcli tab create --workspace "${WS1_ID}" --label "tests" --cwd "${SANDBOX}/proj")"
PANE3_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' <<< "${TAB2_JSON}")"

# Seed workspace 2 (DissClaimer) with 1 tab
WS2_JSON="$(hcli workspace create --label "DissClaimer" --cwd "${SANDBOX}/proj")"
WS2_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["workspace"]["workspace_id"])' <<< "${WS2_JSON}")"
PANE4_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' <<< "${WS2_JSON}")"

# Focus back on tab 1 and give realistic calm labels
hcli tab rename "${TAB1_ID}" "dev" >/dev/null 2>&1 || true
hcli pane rename "${PANE1_ID}" "shell" >/dev/null 2>&1 || true
hcli pane rename "${PANE2_ID}" "codex" >/dev/null 2>&1 || true
hcli pane rename "${PANE3_ID}" "pytest" >/dev/null 2>&1 || true
hcli tab focus "${TAB1_ID}" >/dev/null 2>&1 || true

# Seed calm demo terminal output via clean scripts (avoids shell echo / readline artifacts)
cat > "${SANDBOX}/p1.sh" << EOF
#!/bin/sh
clear
printf '\033[1;38;2;228;231;236mReGroup · Herdr 0.9.5 Live Session\033[0m\n\n'
printf '  \033[38;2;111;118;132mtransport\033[0m  NDJSON terminal session control\n'
printf '  \033[38;2;111;118;132mpane\033[0m       ${PANE1_ID}  (shell pid %s)\n' "\$PPID"
printf '  \033[38;2;111;118;132mrenderer\033[0m   GhosttyKit Metal + CoreText\n\n'
printf '  \033[38;2;117;169;143m●\033[0m isolated /tmp sandbox · zero live sessions touched\n\n'
EOF
cat > "${SANDBOX}/p2.sh" << EOF
#!/bin/sh
clear
printf '\033[1;38;2;228;231;236mSplit Pane · Independent Bridge\033[0m\n\n'
printf '  \033[38;2;111;118;132mpane\033[0m       ${PANE2_ID}  (shell pid %s)\n' "\$PPID"
printf '  \033[38;2;111;118;132mactivity\033[0m   \033[38;2;122;162;216m●\033[0m working (agent reported)\n\n'
printf '  \033[38;2;111;118;132m$\033[0m xcrun swiftc -swift-version 6 ... \033[38;2;117;169;143mOK\033[0m\n'
printf '  \033[38;2;111;118;132m$\033[0m regroup-herdr-bridge tests        \033[38;2;117;169;143mPASS\033[0m\n\n'
EOF
chmod +x "${SANDBOX}/p1.sh" "${SANDBOX}/p2.sh"

hcli pane run "${PANE1_ID}" "sh ${SANDBOX}/p1.sh" >/dev/null 2>&1 || true
hcli pane run "${PANE2_ID}" "sh ${SANDBOX}/p2.sh" >/dev/null 2>&1 || true
hcli pane run "${PANE3_ID}" "clear; echo 'Tests Tab (${PANE3_ID})'" >/dev/null 2>&1 || true
hcli pane run "${PANE4_ID}" "clear; echo 'DissClaimer (${PANE4_ID})'" >/dev/null 2>&1 || true

# Seed activity states for visual QA
hcli pane report-agent --source regroup-demo --agent codex --state working --seq 1 "${PANE2_ID}" >/dev/null 2>&1 || true
hcli pane report-agent --source regroup-demo --agent claude --state blocked --seq 1 "${PANE3_ID}" >/dev/null 2>&1 || true
hcli pane report-agent --source regroup-demo --agent agent --state working --seq 1 "${PANE4_ID}" >/dev/null 2>&1 || true
sleep 0.4

# Write isolated ReGroup workspace.json
CFG_PATH="${SANDBOX}/workspace.json"
cat > "${CFG_PATH}" << EOF
{
  "version": 1,
  "selectedProjectID": "prj_regroup",
  "endpoints": [
    {
      "id": "ep_local",
      "alias": "mac",
      "backendKind": "herdr",
      "socketPath": "${SOCK}",
      "sessionName": "${SESSION}",
      "herdrBin": "${HERDR_BIN}",
      "simulatedOffline": false
    },
    {
      "id": "ep_gpu",
      "alias": "gpu-01",
      "backendKind": "herdr",
      "sshTarget": "gpu-01.example",
      "simulatedOffline": true
    }
  ],
  "groups": [
    { "id": "grp_ara", "name": "ARA", "order": 0, "isCollapsed": false },
    { "id": "grp_misc", "name": "misc", "order": 1, "isCollapsed": false }
  ],
  "projects": [
    { "id": "prj_regroup", "groupID": "grp_ara", "name": "ReGroup", "isCollapsed": false, "tabOrder": [], "lastSelectedWorkRootID": "wr_mac_rg" },
    { "id": "prj_diss", "groupID": "grp_ara", "name": "DissClaimer", "isCollapsed": false, "tabOrder": [], "lastSelectedWorkRootID": "wr_mac_dc" },
    { "id": "prj_scratch", "groupID": "grp_misc", "name": "notes", "isCollapsed": true, "tabOrder": [], "lastSelectedWorkRootID": null }
  ],
  "workRoots": [
    { "id": "wr_mac_rg", "projectID": "prj_regroup", "alias": "mac", "endpointID": "ep_local", "remoteSessionID": "${WS1_ID}", "workingDirectory": "${SANDBOX}/proj", "branchHint": "main" },
    { "id": "wr_gpu_rg", "projectID": "prj_regroup", "alias": "gpu-01 · train", "endpointID": "ep_gpu", "remoteSessionID": "w_remote", "workingDirectory": "/srv/regroup", "branchHint": "exp/v2" },
    { "id": "wr_mac_dc", "projectID": "prj_diss", "alias": "mac", "endpointID": "ep_local", "remoteSessionID": "${WS2_ID}", "workingDirectory": "${SANDBOX}/proj", "branchHint": "draft" }
  ]
}
EOF

echo "Launching ReGroup (config: ${CFG_PATH})..."
echo "Bridge path: ${BRIDGE_BIN}"
"${APP_BIN}" --config "${CFG_PATH}" --bridge "${BRIDGE_BIN}"
