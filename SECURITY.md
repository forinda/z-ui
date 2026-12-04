# Security policy

## Supported versions

z-ui is in early development (pre-alpha, no releases yet). Security fixes go into `main` only.

| Version | Supported |
|---|---|
| `main` | yes |
| anything else | no |

## Reporting a vulnerability

Please **do not open a public issue** for security problems.

Report privately through GitHub: open the repository's **Security** tab and choose
**[Report a vulnerability](https://github.com/forinda/z-ui/security/advisories/new)**. Include:

- what the problem is and what an attacker could do with it;
- the commit, your OS, compositor or window system, and Zig version;
- a minimal input (font file, text file, steps) that reproduces it.

You can expect an acknowledgement within a few days and an assessment within two weeks. When a fix is ready, we
publish it with a GitHub security advisory and credit you, unless you'd rather stay anonymous.

## What counts

z-ui parses data it didn't create, so these matter most:

- **Font parsing:** a crafted font file that makes the font engine read or write out of bounds, hang, or crash.
- **Text:** crafted text (huge lines, invalid UTF-8) given to zui's text layout or widgets causing memory corruption
  or hangs. Problems in swala, the editor, go to [forinda/swala](https://github.com/forinda/swala).
- **Clipboard and drag-and-drop:** data from other applications handled unsafely.
- **Platform messages:** malformed messages or file descriptors from the compositor or OS causing memory corruption.
- **Later:** collaboration and AI agent connections (remote peers or agents running commands they shouldn't).

A panic on malformed input is a bug; memory corruption or code execution is a vulnerability. Bugs in an application
built with zui are that application's responsibility, unless zui caused them.
