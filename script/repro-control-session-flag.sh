#!/usr/bin/env bash
# Usage:
#   PI_CLI=/absolute/path/to/coding-agent/dist/cli.js \
#     script/repro-control-session-flag.sh [control-extension-path]
#
# Defaults assume the local pi-mono checkout under ~/workspace/aidev.
set -euo pipefail

real_home=${HOME}
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pi_cli=${PI_CLI:-"${real_home}/workspace/aidev/pi-mono/.tree/mainjarre/packages/coding-agent/dist/cli.js"}
extension_path=${1:-${CONTROL_EXTENSION_PATH:-"${repo_root}/pi-extensions/control.ts"}}
max_wait=${MAX_WAIT_SECONDS:-10}
keep_session=${KEEP_SESSION:-0}

tmp_base=${TMP_BASE:-"/tmp/pi-control-repro-$$"}
tmp_home="${tmp_base}/h"
tmp_cwd="${tmp_base}/c"
session_name="pi-control-repro-$$"

mkdir -p "${tmp_home}" "${tmp_cwd}"

cleanup() {
	if [[ "${keep_session}" != "1" ]]; then
		tmux kill-session -t "${session_name}" >/dev/null 2>&1 || true
	fi
}
trap cleanup EXIT

if ! command -v tmux >/dev/null 2>&1; then
	echo "tmux is required" >&2
	exit 2
fi

if [[ ! -f "${pi_cli}" ]]; then
	echo "pi cli not found: ${pi_cli}" >&2
	exit 2
fi

if [[ ! -f "${extension_path}" ]]; then
	echo "control extension not found: ${extension_path}" >&2
	exit 2
fi

extension_path=$(cd -- "$(dirname -- "${extension_path}")" && pwd)/$(basename -- "${extension_path}")

pane_id=$(tmux new-session -dP -F '#{pane_id}' -s "${session_name}" \
	"cd '${tmp_cwd}' && HOME='${tmp_home}' PI_TMUX_IMAGES=1 node '${pi_cli}' -e '${extension_path}' --session-control")

sock_dir="${tmp_home}/.pi/session-control"
socket_count=0
sockets=()
deadline=$((SECONDS + max_wait))
while (( SECONDS < deadline )); do
	shopt -s nullglob
	sockets=("${sock_dir}"/*.sock)
	shopt -u nullglob
	socket_count=${#sockets[@]}
	if [[ "${socket_count}" -eq 1 ]]; then
		break
	fi
	sleep 0.2
done

if [[ "${socket_count}" -eq 1 ]]; then
	session_id=$(basename -- "${sockets[0]}" .sock)
	if ! node - "${sockets[0]}" <<'NODE'
const net = require("node:net");

const socketPath = process.argv[2];
const socket = net.createConnection(socketPath);
socket.setEncoding("utf8");
socket.setTimeout(2000);

let buffer = "";
const fail = (message) => {
	console.error(message);
	socket.destroy();
	process.exit(1);
};

socket.on("connect", () => {
	socket.write(JSON.stringify({ type: "get_message" }) + "\n");
});

socket.on("data", (chunk) => {
	buffer += chunk;
	const newlineIndex = buffer.indexOf("\n");
	if (newlineIndex === -1) return;
	const line = buffer.slice(0, newlineIndex);
	let response;
	try {
		response = JSON.parse(line);
	} catch (error) {
		fail(error instanceof Error ? error.message : String(error));
		return;
	}
	if (response.success !== true) {
		fail("rpc call failed");
		return;
	}
	socket.end();
	process.exit(0);
});

socket.on("timeout", () => fail("rpc timeout"));
socket.on("error", (error) => fail(error instanceof Error ? error.message : String(error)));
NODE
	then
		echo "RED: socket path exists but did not answer RPC" >&2
		echo "home: ${tmp_home}" >&2
		echo "cwd: ${tmp_cwd}" >&2
		echo "socket: ${sockets[0]}" >&2
		if [[ "${keep_session}" == "1" ]]; then
			echo "tmux session kept: ${session_name}" >&2
		fi
		exit 1
	fi

	startup_output=$(tmux capture-pane -ep -t "${pane_id}" -S -120)
	if [[ "${startup_output}" == *"Extension \""* && "${startup_output}" == *" error:"* ]]; then
		printf '%s\n' "${startup_output}"
		echo "RED: extension startup reported an error" >&2
		echo "home: ${tmp_home}" >&2
		echo "cwd: ${tmp_cwd}" >&2
		echo "socket: ${sockets[0]}" >&2
		if [[ "${keep_session}" == "1" ]]; then
			echo "tmux session kept: ${session_name}" >&2
		fi
		exit 1
	fi

	tmux send-keys -t "${pane_id}" '/control-sessions' Enter
	deadline=$((SECONDS + max_wait))
	control_sessions_output=""
	while (( SECONDS < deadline )); do
		control_sessions_output=$(tmux capture-pane -ep -t "${pane_id}" -S -120)
		if [[ "${control_sessions_output}" == *"${session_id} (current)"* ]]; then
			break
		fi
		sleep 0.2
	done
	if [[ "${control_sessions_output}" != *"${session_id} (current)"* ]]; then
		printf '%s\n' "${control_sessions_output}"
		echo "RED: /control-sessions did not list the current live session" >&2
		echo "home: ${tmp_home}" >&2
		echo "cwd: ${tmp_cwd}" >&2
		echo "socket: ${sockets[0]}" >&2
		if [[ "${keep_session}" == "1" ]]; then
			echo "tmux session kept: ${session_name}" >&2
		fi
		exit 1
	fi

	echo "GREEN: created 1 live control socket with only control.ts loaded"
	echo "home: ${tmp_home}"
	echo "cwd: ${tmp_cwd}"
	echo "socket: ${sockets[0]}"
	if [[ "${keep_session}" == "1" ]]; then
		echo "tmux session kept: ${session_name}"
	fi
	exit 0
fi

tmux send-keys -t "${pane_id}" '/control-sessions' Enter
output=""
deadline=$((SECONDS + max_wait))
while (( SECONDS < deadline )); do
	output=$(tmux capture-pane -ep -t "${pane_id}" -S -120)
	if [[ "${output}" == *"Session control not enabled (use --session-control)"* ]] \
		|| [[ "${output}" == *"No live sessions found."* ]]; then
		break
	fi
	sleep 0.2
done

printf '%s\n' "${output}"

echo >&2

echo "RED: expected exactly 1 control socket, found ${socket_count}" >&2
echo "home: ${tmp_home}" >&2
echo "cwd: ${tmp_cwd}" >&2
if [[ "${keep_session}" == "1" ]]; then
	echo "tmux session kept: ${session_name}" >&2
fi

exit 1
