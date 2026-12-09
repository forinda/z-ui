#!/bin/sh
# PreToolUse hook (Bash): refuses a `git commit` or `gh` command whose text, or a message or body file it passes
# (git -F/--file/-t/--template, gh --body-file/--input/--notes-file, gh api field=@file), mentions a project
# outside this work. Exit 2 blocks the command and tells Claude why. Other files a command names (pathspecs) are
# not read.
set -f # words of the command are not globs
input=$(cat)
gate='(^|[^[:alnum:]_.-])(git[[:space:]].*commit|gh)([[:space:]]|$)'
if ! command -v jq >/dev/null 2>&1; then
	# Without a JSON parser: the command string alone, by its key, so the call's other fields (a description)
	# don't count. A commit or gh command is then held, with the reason.
	# Inside JSON strings quotes are escaped, so `"command":` matches only the real key.
	cmd=$(printf '%s' "$input" | sed -nE 's/.*"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | head -n 1)
	printf '%s' "$cmd" | grep -Eq "$gate" || exit 0
	echo 'refuse-names: jq is needed to check git commit and gh commands; install jq.' >&2
	exit 2
fi
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
printf '%s' "$cmd" | grep -Eq "$gate" || exit 0
text=$cmd
next=
# The command's words as the shell would split them, quotes and all, by xargs (which runs printf, never a shell):
# a quoted path with spaces is one word. Unbalanced quotes (a command the shell would refuse too): split on spaces.
words=$(printf '%s' "$cmd" | xargs printf '%s\n' 2>/dev/null) ||
	words=$(printf '%s' "$cmd" | tr -d "\"'" | tr ' ' '\n')
while IFS= read -r word; do
	file=
	if [ -n "$next" ]; then
		file=$word
		next=
	fi
	case $word in
	-F | -t | --file | --body-file | --template | --input | --notes-file) next=1 ;;
	--file=* | --body-file=* | --template=* | --input=* | --notes-file=*) file=${word#*=} ;;
	-F?* | -t?*) file=${word#-?} ;;
	esac
	case $file in *=@*) file=${file#*=@} ;; @*) file=${file#@} ;; esac
	case $word in *=@*) file=${word#*=@} ;; esac
	[ -n "$file" ] && [ -f "$file" ] && text="$text
$(cat "$file")"
done <<EOF
$words
EOF
if printf '%s' "$text" | grep -Eiq 'kview|clarusjs'; then
	echo 'Refused: the commit or gh text names a project outside this work. Take the name out.' >&2
	exit 2
fi
exit 0
