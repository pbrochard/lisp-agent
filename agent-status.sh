#!/bin/bash
#
# Print the status of every running session on one line, for a status bar:
#   LISP_AGENT_STATUS=$(/path/to/lisp-agent/agent-status.sh [--pango|--status2d])
# The main session's status comes as is, a named one's with its name inside
# the brackets ([second:AI:...]). Only the first line of a status file is shown,
# the others are for recall-session-status (common.lisp). run.sh moves a
# session's data dir away on exit, so only running sessions show up.
#
# Colors, one per session, idle or thinking:
#   --pango     <span foreground='#...'>...</span>, for swaybar with `pango_markup enabled`
#               (or an i3bar JSON block with "markup": "pango")
#   --status2d  ^c#...^...^d^, for dwm with the status2d patch
#   (none)      plain text, as before
# AGENT_STATUS_IDLE_COLOR and AGENT_STATUS_THINKING_COLOR override the colors (#rrggbb).

IDLE_COLOR=${AGENT_STATUS_IDLE_COLOR:-#88cc88}
THINKING_COLOR=${AGENT_STATUS_THINKING_COLOR:-#ffaa00}

case "$1" in
	--pango | --status2d | "") MARKUP=${1#--} ;;
	*)
		echo "usage: $0 [--pango|--status2d]" >&2
		exit 2
		;;
esac

cd "$(dirname "$(readlink -f "$0")")" || exit 1

status_color() {
	case "$1" in
		*" thinking..."*) echo "$THINKING_COLOR" ;;
		*) echo "$IDLE_COLOR" ;;
	esac
}

escape_pango() {
	local TEXT=${1//&/"&amp;"}
	TEXT=${TEXT//</"&lt;"}
	echo "${TEXT//>/"&gt;"}"
}

colorize() {
	local COLOR
	COLOR=$(status_color "$1")
	case "$MARKUP" in
		pango) echo "<span foreground='$COLOR'>$(escape_pango "$1")</span>" ;;
		status2d) echo "^c$COLOR^$1^d^" ;;
		*) echo "$1" ;;
	esac
}

STATUSES=()
for STATUS_FILE in data/status data-*/status; do
	[ -f "$STATUS_FILE" ] || continue
	DATA_DIR=${STATUS_FILE%/status}
	STATUS=$(head -n 1 "$STATUS_FILE")
	if [ "$DATA_DIR" != data ]; then
		STATUS="[${DATA_DIR#data-}:${STATUS#[}"
	fi
	STATUSES+=("$(colorize "$STATUS")")
done

echo "${STATUSES[*]}"
