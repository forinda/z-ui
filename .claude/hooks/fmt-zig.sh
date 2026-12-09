#!/bin/sh
# PostToolUse hook (Edit|Write): `zig fmt --check` on the edited file when it is a .zig file.
# Reads the hook's JSON on stdin; exit 2 with zig fmt's message on stderr sends it back to Claude.
input=$(cat)
if command -v jq >/dev/null 2>&1; then
	file=$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty')
else
	# ponytail: no jq, a plain parse: a path holding an escaped quote is missed.
	file=$(printf '%s' "$input" | tr -d '\n' | sed -n 's/.*"file_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
fi
case $file in
*.zig) ;;
*) exit 0 ;;
esac
[ -f "$file" ] || exit 0
if ! out=$(zig fmt --check "$file" 2>&1); then
	printf 'zig fmt --check failed on %s; run `zig fmt %s`.\n%s\n' "$file" "$file" "$out" >&2
	exit 2
fi
exit 0
