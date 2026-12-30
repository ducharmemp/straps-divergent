# straps-divergent

This repo is a plugin for Straps. It adds a `fork` tool and a `:StrapsFork` command; both copy a session transcript into a new session through `fn.fork` in `lua/straps-divergent/init.lua`. It also appends one line naming `fork` to the result of a `spawn` whose task names three or more files the session read or is 1500 bytes or longer (`hook.after_tool.divergent`). Every entry is a registry `define_default`, so the rules in straps' own AGENTS.md apply: an edit to `lua/straps-divergent/init.lua` on disk does not change a running session, and `registry_define` in a session does not change `lua/straps-divergent/init.lua`.

## Conventions

- Do not vendor straps. CONTRIBUTING.md states how the tests locate it.
- Call `require("straps-divergent").setup()` after `require("straps").setup()`. `register()` enforces that order.
- Behavior changes go in `doc/straps-divergent.txt` in the same change. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases.
- Version control is jujutsu (`jj`). Create no commits unless asked.

## Tests

Each `tests/*_spec.lua` is a self-contained busted spec run by `nlua` inside a headless Neovim. Run one busted process per spec in the development shell, which provides `busted` and sets `STRAPS_ROOT` to the flake's Straps input. Give any other `STRAPS_ROOT` as an absolute path. CONTRIBUTING.md holds the full test commands and the known issue.

```sh
nix develop --no-write-lock-file -c busted tests/fork_spec.lua
nix develop --no-write-lock-file -c env STRAPS_ROOT=/absolute/path/to/straps busted tests/fork_spec.lua
```

`nix flake check --no-write-lock-file` runs every spec against the straps input recorded in `flake.lock`.
