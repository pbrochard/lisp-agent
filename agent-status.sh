#!/bin/bash
#
# Print the status of every running session on one line, for a status bar:
#   LISP_AGENT_STATUS=$(/path/to/lisp-agent/agent-status.sh)
# The main session's status comes as is, a named one's with its name inside
# the brackets ([second:AI:...]). run.sh moves a session's data dir away on exit, so only
# running sessions show up.

cd "$(dirname "$(readlink -f "$0")")" || exit 1

STATUSES=()
for STATUS_FILE in data/status data-*/status; do
	[ -f "$STATUS_FILE" ] || continue
	DATA_DIR=${STATUS_FILE%/status}
	if [ "$DATA_DIR" = data ]; then
		STATUSES+=("$(cat "$STATUS_FILE")")
	else
		STATUS=$(cat "$STATUS_FILE")
		STATUSES+=("[${DATA_DIR#data-}:${STATUS#[}")
	fi
done

echo "${STATUSES[*]}"
