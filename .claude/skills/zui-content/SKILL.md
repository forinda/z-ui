---
name: zui-content
description: "Plans and writes YouTube content for zui, the desktop UI kit built from scratch in Zig - stream titles (human and emotional, provocative when the stream backs it up), descriptions, tags, thumbnail text and five thumbnail variants, a content plan for zui streams, and posters (SVG). Give it what the stream builds or explores and what you want back. Drafts only; publishes nothing. Inline, in this conversation, without spawning an agent: the `zui-content` agent's instructions run here."
---

# zui-content, inline

The `zui-content` agent (`.claude/agents/zui-content.md`) run in this conversation instead of as a subagent: for when its
work should stay in view, or when no agent should be spawned.

1. Read `.claude/agents/zui-content.md` and follow everything below its frontmatter as your instructions for this task.
   That file is the one source: this skill only says how to run it here.
2. It drafts files only where its instructions say (Write for drafts); it publishes nothing, and Bash stays to commands that only read.
3. Give back what the agent would: its report in the form its instructions ask for, and nothing done past it.
4. Inline, Bash may also render the thumbnails to PNG (the command in its Thumbnail section) into the drafts' folder,
   and the PNGs are looked at before they're recommended.
