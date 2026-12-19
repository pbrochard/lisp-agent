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

# ./follow-claude-tools.sh [NAME]: the tool trace of the session started
# with ./run.sh NAME, of the main one without NAME.
SESSION=${1:-main}
if [ "$SESSION" = main ]; then
	TOOLS_FILE="$(pwd)/data/claudecode-tools.md"
else
	TOOLS_FILE="$(pwd)/data-$SESSION/claudecode-tools.md"
fi

cls
echo "Following logs in $TOOLS_FILE"
echo "____"

tail -F -n 0 "$TOOLS_FILE" | batcat --paging=never --language=md --unbuffered --plain
