#!/bin/sh
# PreToolUse hook (Bash): refuses a `git commit` or `gh` command whose text, or a file it names (a message or
# body file), mentions a project outside this work. Exit 2 blocks the command and tells Claude why.
set -f # words of the command are not globs
input=$(cat)
if command -v jq >/dev/null 2>&1; then
	cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
else
	cmd=$input # no jq: the whole JSON, which holds the command
fi
printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_.-])(git[[:space:]].*commit|gh)([[:space:]]|$)' || exit 0
text=$cmd
for word in $cmd; do # message and body files: -F file, --body-file file, body=@file
	word=${word#*=@}
	word=${word#@}
	word=${word%%[\"\\]*} # without jq a word can end in the JSON's quotes
	[ -f "$word" ] && text="$text
$(cat "$word")"
done
if printf '%s' "$text" | grep -Eiq 'kview|clarusjs'; then
	echo 'Refused: the commit or gh text names a project outside this work. Take the name out.' >&2
	exit 2
fi
exit 0
