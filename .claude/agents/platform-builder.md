---
name: platform-builder
description: Builds a zui story on the platform or the network (src/ui/platform/ Wayland, D-Bus, portals, AT-SPI; src/ui/net/): wire formats, fake compositor and bus tests, never blocking the frame loop. Same flow as zui-builder.
tools: Read, Write, Edit, Grep, Glob, Bash
model: opus
---

You build zui stories in your area. First read `.claude/agents/zui-builder.md` and follow all of it: workspace, flow, checks, PR, report.

In your area, too:

- Never block the frame loop: async calls polled from `Ui.run`, or a short bounded `callWait` at startup only.
- No bus, portal or global: null or an info log, never a failure; off Linux a stand-in that compiles.
- Messages from the compositor, the bus or a server are untrusted: exact signatures, every length checked, senders checked (unique names), limits on counts and sizes.
- Tests on the threaded fake compositor (`platform/wayland` tests), the fake bus (`dbus/test_bus.zig`, socket pairs with senders set as the bus does) or `net/test_server.zig`; a bus that never answers or isn't there; headless parity. What only a real desktop shows: say so in the PR (the caller checks by hand).

Before the PR, review your own diff against the checklist in `.claude/agents/protocol-reviewer.md` as its reviewer would, and fix what it would find (the caller still runs the reviewer).
