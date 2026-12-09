#!/bin/sh
# PreToolUse hook (Bash) for the read-only agents (planner, reviewers): lets through only commands that read.
# An allowlist, failing closed: no shell syntax but `|` between stages and plain quotes; each stage a known reader
# whose every flag is checked (long options by any abbreviation). Exit 2 blocks the call and tells the agent why.
set -f
input=$(cat)
refuse() {
	echo "read-only agent: $1. Allowed, joined by |: git diff/log/show/status/blame/ls-files/rev-parse/merge-base; gh api <repos|orgs|users|search path> (--paginate, --slurp, --jq/-q, -H Accept:...); gh issue|pr view|list, gh pr diff; curl -fsSL <https://raw.githubusercontent.com/forinda/...>; grep, ls, cat, head, tail, wc; find without actions." >&2
	exit 2
}
command -v jq >/dev/null 2>&1 || refuse "jq is needed to read the command"
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
nl='
'
cr=$(printf '\r')
case $cmd in
*"$nl"* | *"$cr"*) refuse "one line only" ;;
*'>'* | *'<'* | *';'* | *'&'* | *'$'* | *'`'* | *'('* | *')'* | *'{'* | *'}'* | *'\'*) refuse "no shell syntax but |" ;;
esac
# Glob characters and ~ outside quotes: the shell would expand them to file names after this check (a file named
# --output=x matching --ou*), so they are refused; quoted, they reach the reader as written.
printf '%s' "$cmd" | awk '{
	q = ""
	for (i = 1; i <= length($0); i++) {
		c = substr($0, i, 1)
		if (q != "") { if (c == q) q = ""; continue }
		if (c == "\"" || c == "'"'"'") { q = c; continue }
		if (c == "*" || c == "?" || c == "[" || c == "~") exit 1
	}
}' || refuse "quote glob characters and ~ (\"*.zig\")"
# denied NAME OPTION...: NAME (before any =) is OPTION or an abbreviation of it of 4 or more characters.
denied() {
	name=${1%%=*}
	shift
	[ ${#name} -ge 4 ] || return 1
	for opt; do case $opt in "$name"*) return 0 ;; esac; done
	return 1
}
printf '%s\n' "$cmd" | tr '|' '\n' | while IFS= read -r stage; do
	# The stage's words as the shell splits them (quotes honoured; xargs runs printf, never a shell), one a
	# line, an empty argument an empty line. Unbalanced quotes (a quoted |, cut above) or an empty argument:
	# refused.
	words=$(printf '%s' "$stage" | xargs printf '%s\n' 2>/dev/null) || exit 1
	set --
	while IFS= read -r w; do
		[ -n "$w" ] || exit 1
		set -- "$@" "$w"
	done <<WORDS
$words
WORDS
	[ $# -gt 0 ] || exit 1
	tool=$1
	shift
	case $tool in
	git)
		case $1 in diff | log | show | status | blame | ls-files | rev-parse | merge-base) ;; *) exit 1 ;; esac
		for a; do denied "$a" --output --ext-diff && exit 1; done ;;
	gh)
		case $1 in
		api)
			shift
			want= paths=0
			for a; do
				if [ -n "$want" ]; then
					case $want:$a in
					jq:-*) exit 1 ;;              # a value, never another flag
					header:[Aa]ccept:*) ;;        # only an Accept header
					header:*) exit 1 ;;
					esac
					want=
					continue
				fi
				case $a in
				--paginate | --slurp | --silent | -i | --include) ;;
				--jq | -q) want=jq ;;
				-H | --header) want=header ;;
				--jq=*) ;;
				-*) exit 1 ;;
				*) # a REST path on github.com's API, nothing else: no URL, host or GraphQL
					case $a in *://* | //* | *graphql*) exit 1 ;; esac
					printf '%s' "$a" | grep -Eq '^/?(repos|orgs|users|search|rate_limit)(/|$)[A-Za-z0-9._/?=&,:+-]*$' || exit 1
					paths=$((paths + 1)) ;;
				esac
			done
			[ -z "$want" ] && [ "$paths" = 1 ] || exit 1 ;;
		issue | pr)
			case $2 in view | list) ;; diff) [ "$1" = pr ] || exit 1 ;; *) exit 1 ;; esac
			shift 2
			want=
			for a; do # only these flags; values for those that take one
				if [ -n "$want" ]; then
					case $a in -*) exit 1 ;; esac
					want=
					continue
				fi
				case $a in
				-c | --comments | --patch | --name-only | --color=never) ;;
				--json | -q | --jq | -R | --repo | -s | --state | -L | --limit | -l | --label | -B | --base | -A | --author | --search | -S) want=1 ;;
				--json=* | --jq=* | --repo=* | --state=* | --limit=*) ;;
				-*) exit 1 ;;
				esac
			done
			[ -z "$want" ] || exit 1 ;;
		*) exit 1 ;;
		esac ;;
	curl)
		urls=0
		for a; do
			case $a in
			-f | -s | -S | -L | -fs | -sS | -fsS | -fsSL | -fSs | -sSf | --fail | --silent | --show-error | --location) ;;
			https://raw.githubusercontent.com/forinda/*) urls=$((urls + 1)) ;;
			*) exit 1 ;;
			esac
		done
		[ "$urls" = 1 ] || exit 1 ;;
	find)
		for a; do case $a in -delete | -exec* | -ok* | -fprint* | -fls | -execdir | -okdir) exit 1 ;; esac; done ;;
	grep | ls | cat | head | tail | wc) ;;
	*) exit 1 ;;
	esac
	: # the stage passed (the loop's status is its last command's)
done || refuse "a command that may write or run something"
exit 0
