#! /bin/sh

cls() {
	rows=$(tput lines 2>/dev/null) || rows=24
	i=0
	while [ "$i" -lt "$rows" ]; do
		printf '\n'
		i=$((i + 1))
	done
	tput cup 0 0 2>/dev/null
}

# ./follow-claude-tools.sh [NAME]: the tool trace of the current agent in the
# session started with ./run.sh NAME, of the main one without NAME.
SESSION=${1:-main}
if [ "$SESSION" = main ]; then
	DATA_DIR="$(pwd)/data"
else
	DATA_DIR="$(pwd)/data-$SESSION"
fi

current_log() {
	readlink "$DATA_DIR/current-log" || echo claudecode-tools.md
}

wait_for_other_log() {
	while [ "$(current_log)" = "$1" ]; do
		sleep 1
	done
}

WATCHER=
trap '[ -z "$WATCHER" ] || kill "$WATCHER" 2>/dev/null' EXIT
trap 'exit' HUP INT TERM

cls
while :; do
	LOG=$(current_log)
	echo "Following logs in $DATA_DIR/$LOG"
	echo "____"
	# Not tail -F on the link: on a switch it would print the whole new file.
	wait_for_other_log "$LOG" &
	WATCHER=$!
	tail -F -n 0 --pid="$WATCHER" "$DATA_DIR/$LOG" | batcat --paging=never --language=md --unbuffered --plain
done
