#! /bin/bash

# ./run.sh [-r|--resume [--as NEW]] [-e ENTRYPOINT] [NAME]
#
#   ./run.sh                 the main session
#   ./run.sh second          the session named second, beside the main one
#   ./run.sh -e /bin/bash    the main session, with /bin/bash as entry point
#   ./run.sh -r second       the session named second, on the data it left
#                            on its last exit (see last-data-NAME below)
#   ./run.sh -r second --as kpi
#                            the same, renamed kpi: second's last data and
#                            published conversation id go to kpi
#
# Each session has its own container, keyproxy, network, data and
# clipboard, and shares home/ (so ~/.claude, its memory, ~/src) with every
# other one. The main session keeps the plain names they always had
# (lisp-agent, data/...), a named one adds -NAME to them (lisp-agent-second,
# data-second/...).

usage() {
	echo "Usage: $0 [-r|--resume [--as NEW]] [-e ENTRYPOINT] [NAME]" >&2
	exit 1
}

MAIN_SESSION=main
SESSION=""
ENTRYPOINT=""
RESUME=""
NEW_SESSION=""
while [ $# -gt 0 ]; do
	case $1 in
		-e) [ $# -ge 2 ] || usage; ENTRYPOINT=$2; shift 2 ;;
		-r|--resume) RESUME=1; shift ;;
		--as) [ $# -ge 2 ] || usage; NEW_SESSION=$2; shift 2 ;;
		-*) usage ;;
		*) [ -z "$SESSION" ] || usage; SESSION=$1; shift ;;
	esac
done
SESSION=${SESSION:-$MAIN_SESSION}
[ -z "$NEW_SESSION" ] || [ -n "$RESUME" ] || usage

# Docker container and network names, and a directory name here.
check_session_name() {
	if ! [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
		echo "Session name must match [a-z0-9][a-z0-9_-]*: $1" >&2
		exit 1
	fi
	# Its data-history would be the directory every session's data is moved to.
	if [ "$1" = history ]; then
		echo "Session name history is reserved: data-history holds the past sessions' data" >&2
		exit 1
	fi
}

set_session_names() {
	if [ "$1" = "$MAIN_SESSION" ]; then
		SUFFIX=""
	else
		SUFFIX=-$1
	fi
	CONTAINER=lisp-agent$SUFFIX
	KEYPROXY=keyproxy$SUFFIX
	NETWORK=lisp-agent-net$SUFFIX
	DATA_DIR=data$SUFFIX
	CLIPBOARD_DIR=clipboard$SUFFIX
	# Points to the session's data last moved to data-history/ on exit.
	LAST_DATA=last-data$SUFFIX
}

# Checked before anything is removed or moved: going on would tear down the
# keyproxy and network of the session already running under this name, and
# move its data/ to data-history/ on exit.
refuse_running_session() {
	if docker container inspect "$CONTAINER" > /dev/null 2>&1; then
		echo "Session $1 is already running ($CONTAINER)${2:+; $2}" >&2
		exit 1
	fi
}

# What agent-claudecode.lisp publishes in the shared home, for (cc:fork "NAME").
published_session_file() {
	echo "home/.local/state/lisp-agent/sessions/$1"
}

check_session_name "$SESSION"
# Resuming OLD as NEW: OLD's names are only needed to find its last data, and
# it must not be running, since it would move a data-OLD/ away on exit and
# publish its conversation id under OLD again.
if [ -n "$NEW_SESSION" ]; then
	check_session_name "$NEW_SESSION"
	if [ "$NEW_SESSION" = "$SESSION" ]; then
		echo "Session $SESSION is already named $NEW_SESSION: drop --as" >&2
		exit 1
	fi
	set_session_names "$SESSION"
	refuse_running_session "$SESSION" "stop it before renaming it"
	RESUME_FROM=$LAST_DATA
	OLD_SESSION=$SESSION
	SESSION=$NEW_SESSION
fi
set_session_names "$SESSION"
RESUME_FROM=${RESUME_FROM:-$LAST_DATA}
refuse_running_session "$SESSION" "pick another name: $0 NAME"

# NEW's own last data or published conversation id would be lost under OLD's.
refuse_existing_new_session() {
	local PUBLISHED FOUND
	PUBLISHED=$(published_session_file "$SESSION")
	if [ -L "$LAST_DATA" ] || [ -e "$LAST_DATA" ]; then FOUND=$LAST_DATA; fi
	if [ -e "$PUBLISHED" ]; then FOUND="${FOUND:+$FOUND, }$PUBLISHED"; fi
	if [ -n "$FOUND" ]; then
		echo "Session $SESSION already exists ($FOUND): not renaming $OLD_SESSION to it" >&2
		exit 1
	fi
}

move_published_session() {
	local FROM TO
	FROM=$(published_session_file "$OLD_SESSION")
	TO=$(published_session_file "$SESSION")
	[ -e "$FROM" ] || return 0
	echo "Moving $FROM to $TO"
	mv "$FROM" "$TO"
}

# Named sessions that have run here: a running or left-over data-NAME/, or a
# data-history/data-NAME-DATE/ (the main session's is data-history/data-DATE/).
known_session_names() {
	local DIR NAME
	for DIR in data-*/ data-history/data-*/; do
		[ -d "$DIR" ] || continue
		NAME=$(basename "$DIR")
		NAME=${NAME#data-}
		[[ "$NAME" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && continue
		NAME=$(sed -E 's/-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+$//' <<< "$NAME")
		[ "$NAME" = history ] || echo "$NAME"
	done | sort -u
}

# A mistyped name (thrid for third) would otherwise silently start a new
# session beside the intended one.
confirm_new_session_name() {
	local KNOWN ANSWER
	KNOWN=$(known_session_names)
	grep -qxF -- "$SESSION" <<< "$KNOWN" && return
	KNOWN=$(echo $KNOWN | sed 's/ /, /g')
	read -r -p "New session name \"$SESSION\" (known: ${KNOWN:-none}). Start it? [y/N] " ANSWER
	[[ "$ANSWER" =~ ^[yY] ]] || exit 1
}

# Moved back rather than linked: on exit, $DATA_DIR is moved to data-history/
# again, under the new date, and $LAST_DATA pointed to it.
resume_last_data() {
	local LAST
	if ! [ -L "$RESUME_FROM" ] || ! LAST=$(readlink "$RESUME_FROM") || ! [ -d "$LAST" ]; then
		echo "Nothing to resume: $RESUME_FROM is not a link to a data directory" >&2
		exit 1
	fi
	rmdir "$DATA_DIR" 2> /dev/null
	if [ -e "$DATA_DIR" ]; then
		echo "Not resuming $LAST over $DATA_DIR, which is not empty: move it aside first" >&2
		exit 1
	fi
	echo "Resuming $LAST"
	mv "$LAST" "$DATA_DIR" && rm "$RESUME_FROM" || exit 1
}

# A new session starts on the agent, model, effort and directory this name was
# left with: recall-session-status (common.lisp) reads them from these two
# files. Data left over in $DATA_DIR by an unclean exit is newer, and kept.
carry_over_last_settings() {
	[ ! -e "$DATA_DIR/status" ] || return 0
	[ -f "$LAST_DATA/status" ] && [ -f "$LAST_DATA/agent" ] || return 0
	cp "$LAST_DATA/status" "$LAST_DATA/agent" "$DATA_DIR/"
}

if [ -n "$RESUME" ]; then
	[ -z "$NEW_SESSION" ] || refuse_existing_new_session
	resume_last_data
	[ -z "$NEW_SESSION" ] || move_published_session
else
	[ "$SESSION" = "$MAIN_SESSION" ] || confirm_new_session_name
fi

mkdir -p "$DATA_DIR"
[ -n "$RESUME" ] || carry_over_last_settings
DATA_PATH=$(ls -ld "$DATA_DIR" | awk '{print $9, $10, $11}')
echo "Running session $SESSION ($CONTAINER) in: $DATA_PATH"

echo "____"

API_KEY_CLAUDE=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/api.anthropic.com/ {print $6}')
API_KEY_GEMINI=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine generativelanguage.googleapis.com/ {print $6}')
API_KEY_OPENROUTER=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine openrouter.ai/ {print $6}')
API_KEY_DEEPSEEK=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine api.deepseek.com/ {print $6}')
API_KEY_MISTRAL=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine api.mistral.ai/ {print $6}')
API_KEY_THAURA=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine backend.thaura.ai/ {print $6}')
# Long-lived token from `claude setup-token`, for agent-claudecode.lisp (subscription auth, no API key).
CLAUDE_CODE_OAUTH_TOKEN=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine claude-code/ {print $6}')
API_KEY_OPENAI=$(gpg -d ~/.authinfo.gpg 2> /dev/null | awk '/^machine api.openai.com/ {print $6}')

mkdir -p "$(pwd)/home"

# --network=host \

# lisp-agent hands EVAL to an unsupervised model, so nothing in its own
# process environment should be a real API key -- it would just be a value
# for that model to read and try to exfiltrate. The real keys instead live
# only in keyproxy: lisp-agent's code only ever calls $KEYPROXY_URL, never a
# provider host directly, so keyproxy is the sole holder of real credentials
# regardless of lisp-agent's own network access. See
# keyproxy/nginx.conf.template for the seven pinned upstream hosts.
#
# lisp-agent keeps normal internet access on this network (as it always
# has) -- eval shelling out to lynx/curl/git is an intended capability, not
# an accident, and cutting it off would protect nothing here: there is no
# key in this container to exfiltrate either way.
#
# Each session has its own keyproxy and network ($KEYPROXY, $NETWORK), so
# starting or leaving one never cuts another off. The keyproxy answers to
# the alias "keyproxy" on its network, so KEYPROXY_URL is the same in every
# session.

docker rm -f "$KEYPROXY" > /dev/null 2>&1
# Recreated every run rather than reused: a network left over from an
# earlier version of this script (e.g. one made --internal) would otherwise
# silently keep whatever flags it was created with.
docker network rm "$NETWORK" > /dev/null 2>&1
docker network create "$NETWORK" > /dev/null

# No --rm here: if keyproxy dies on startup we want `docker logs` to still
# have something to show below, instead of it vanishing and leaving
# lisp-agent to fail on an unresolvable hostname with no clue why.
docker run -d --name "$KEYPROXY" \
	   --network "$NETWORK" \
	   --network-alias keyproxy \
	   -e API_KEY_OPENROUTER=$API_KEY_OPENROUTER \
	   -e API_KEY_GEMINI=$API_KEY_GEMINI \
	   -e API_KEY_CLAUDE=$API_KEY_CLAUDE \
	   -e API_KEY_DEEPSEEK=$API_KEY_DEEPSEEK \
	   -e API_KEY_MISTRAL=$API_KEY_MISTRAL \
	   -e API_KEY_THAURA=$API_KEY_THAURA \
	   -e API_KEY_OPENAI=$API_KEY_OPENAI \
	   keyproxy:latest > /dev/null

# The container's wl-copy drops each copied text in $CLIPBOARD_DIR/; this hands
# it to the host's own clipboard command. Moved aside before copying, so a
# text written meanwhile waits for the next round instead of being lost.
CLIPBOARD_COPY=${CLIPBOARD_COPY:-wl-copy}
relay_clipboard() {
	while sleep 0.3; do
		if mv "$CLIPBOARD_DIR/clipboard" "$CLIPBOARD_DIR/.copying" 2> /dev/null; then
			$CLIPBOARD_COPY < "$CLIPBOARD_DIR/.copying"
			rm -f "$CLIPBOARD_DIR/.copying"
		fi
	done
}
mkdir -p "$CLIPBOARD_DIR"
rm -f "$CLIPBOARD_DIR/clipboard" "$CLIPBOARD_DIR/.copying" "$CLIPBOARD_DIR"/.writing.*
relay_clipboard &
RELAY_PID=$!

# rename-window also turns the window's automatic-rename off, so its own
# setting is saved and put back too (unset when it only inherited the global one).
name_tmux_pane_and_window() {
	PANE_TITLE=$(tmux display-message -p -t "$TMUX_PANE" '#{pane_title}')
	WINDOW_NAME=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}')
	WINDOW_AUTOMATIC_RENAME=$(tmux show-options -wqv -t "$TMUX_PANE" automatic-rename)
	tmux select-pane -t "$TMUX_PANE" -T "ai-$SESSION"
	tmux rename-window -t "$TMUX_PANE" "ai-$SESSION"
}

restore_tmux_names() {
	tmux select-pane -t "$TMUX_PANE" -T "$PANE_TITLE"
	tmux rename-window -t "$TMUX_PANE" "$WINDOW_NAME"
	if [ -n "$WINDOW_AUTOMATIC_RENAME" ]; then
		tmux set-option -w -t "$TMUX_PANE" automatic-rename "$WINDOW_AUTOMATIC_RENAME"
	else
		tmux set-option -w -u -t "$TMUX_PANE" automatic-rename
	fi
}

# Detached, so the agent's own window keeps the focus. Numbered N+10 when the
# agent's window is N, so both are easy to reach by number; right after the
# agent's window when that index is already taken.
open_tmux_tools_window() {
	local AGENT_WINDOW AGENT_SESSION AGENT_INDEX
	read -r AGENT_WINDOW AGENT_SESSION AGENT_INDEX <<< \
		"$(tmux display-message -p -t "$TMUX_PANE" '#{window_id} #{session_id} #{window_index}')"
	TOOLS_WINDOW=$(new_tmux_tools_window -t "$AGENT_SESSION:$((AGENT_INDEX + 10))" 2> /dev/null \
		|| new_tmux_tools_window -a -t "$AGENT_WINDOW")
}

new_tmux_tools_window() {
	tmux new-window -d "$@" -P -F '#{window_id}' \
		-n "ai-$SESSION-tools" -c "$(pwd)" "./follow-claude-tools.sh $SESSION"
}

cleanup() {
	kill $RELAY_PID 2> /dev/null
	rm -f "$CLIPBOARD_DIR/clipboard" "$CLIPBOARD_DIR/.copying" "$CLIPBOARD_DIR"/.writing.*
	docker rm -f "$KEYPROXY" > /dev/null 2>&1;
	docker network rm "$NETWORK" > /dev/null 2>&1
	[ -z "$PANE_TITLE" ] || restore_tmux_names
	[ -z "$TOOLS_WINDOW" ] || tmux kill-window -t "$TOOLS_WINDOW" 2> /dev/null

	DATE=$(date +%FT%T)
	echo "Moving $DATA_DIR to data-history/$DATA_DIR-$DATE"
	mkdir -p data-history
	mv "$DATA_DIR" "data-history/$DATA_DIR-$DATE" \
		&& ln -sfn "data-history/$DATA_DIR-$DATE" "$LAST_DATA"
}
trap cleanup EXIT

# nginx binds its listening port synchronously during startup, before the
# entrypoint even gets to "start worker processes" -- so a container still
# in state Running a moment later has the port open. No probe tool (nc,
# wget, ...) is assumed to exist inside the image, since nginx:alpine
# doesn't ship one.
sleep 1
if [ "$(docker inspect -f '{{.State.Running}}' "$KEYPROXY" 2>/dev/null)" != "true" ]; then
	echo "$KEYPROXY exited on startup:"
	docker logs "$KEYPROXY"
	exit 1
fi
echo "$KEYPROXY up."

# Tells the terminal windows, or the tmux panes and windows, of two sessions
# apart. In tmux the pane title is set by tmux itself rather than by an escape
# sequence, which tmux would only read from the pane later and could apply
# after it.
if [ -n "$TMUX" ]; then
	name_tmux_pane_and_window
	open_tmux_tools_window
else
	printf '\033]0;%s\007' "$CONTAINER"
fi

# mongo-bridge.js and ollama-bridge.js run inside this container and relay
# a local port to a service on the host (mongod, ollama serve). lisp-agent
# isn't on the default "bridge" network where that's reachable at a fixed
# 172.17.0.1 -- it's on its own $NETWORK -- so the host has no address here
# unless we hand it one explicitly.
docker run -it --rm \
	   --network "$NETWORK" \
	   --add-host=host.docker.internal:host-gateway \
	   -e KEYPROXY_URL=http://keyproxy:8080 \
	   -e CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_CODE_OAUTH_TOKEN \
	   -e "ENTRYPOINT=$ENTRYPOINT" \
	   -e AGENT_SESSION_NAME=$SESSION \
	   -v "$(pwd)/home:/home/user" \
	   -v "$(pwd)/$DATA_DIR:/agent/data" \
	   -v "$(pwd)/skills:/agent/skills" \
	   -v "$(pwd)/$CLIPBOARD_DIR:/agent/clipboard" \
	   --name "$CONTAINER" \
	   lisp-agent
