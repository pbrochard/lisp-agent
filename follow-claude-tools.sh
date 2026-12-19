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

# ./follow-claude-tools.sh [NAME]: NAME is the session given to run.sh -i.
TOOLS_FILE="$(pwd)/data${1:+-$1}/claudecode-tools.md"

cls
echo "Following logs in $TOOLS_FILE"
echo "____"

tail -F -n 0 "$TOOLS_FILE" | batcat --paging=never --language=md --unbuffered --plain
