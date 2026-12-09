#!/bin/sh
# PreToolUse hook (Bash) for the read-only agents (planner, reviewers): lets through only commands that read.
# Each `|` stage must start with an allowed reader; redirects, `;`, `&`, `$(` and backquotes are refused, so
# nothing can write a file or chain another command. Exit 2 blocks the call and tells the agent why.
set -f
input=$(cat)
if command -v jq >/dev/null 2>&1; then
	cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
else
	cmd=$(printf '%s' "$input" | sed -nE 's/.*"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | head -n 1)
fi
refuse() {
	echo "read-only agent: $1. Allowed: git diff/log/show/status/blame/ls-files/rev-parse/merge-base, gh api (reads), gh issue/pr view, gh pr diff, curl -fsS from raw.githubusercontent.com/forinda, grep, rg, ls, cat, head, tail, wc, sort, find (no -delete/-exec), joined by |." >&2
	exit 2
}
case $cmd in
*'>'* | *';'* | *'&'* | *'$('* | *'`'*) refuse "no redirects, ';', '&', '\$(' or backquotes" ;;
esac
printf '%s\n' "$cmd" | tr '|' '\n' | while IFS= read -r stage; do
	# shellcheck disable=SC2086
	set -- $stage
	case $1 in
	git)
		case $2 in diff | log | show | status | blame | ls-files | rev-parse | merge-base) ;; *) exit 1 ;; esac
		case " $* " in *' --output'*) exit 1 ;; esac ;;
	gh)
		case $2 in
		api) case " $* " in *' -X '* | *' --method '* | *' -f '* | *' -F '* | *' --field '* | *' --raw-field '* | *' --input '*) exit 1 ;; esac ;;
		issue | pr) case $3 in view | diff | list) ;; *) exit 1 ;; esac ;;
		*) exit 1 ;;
		esac ;;
	curl)
		case " $* " in *' -o '* | *' -O '* | *' --output '* | *' -T '* | *' -d '* | *' --data'*) exit 1 ;; esac
		case " $* " in *' https://raw.githubusercontent.com/forinda/'*) ;; *) exit 1 ;; esac ;;
	find) case " $* " in *' -delete '* | *' -exec'* | *' -ok'* | *' -fprint'* | *' -fls '*) exit 1 ;; esac ;;
	sort) case " $* " in *' -o'* | *' --output'*) exit 1 ;; esac ;;
	grep | rg | ls | cat | head | tail | wc) ;;
	'') ;;
	*) exit 1 ;;
	esac
done || refuse "a command that may write"
exit 0
