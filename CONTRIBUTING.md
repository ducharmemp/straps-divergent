# Contributing to straps-divergent

This file holds the test commands for straps-divergent. `AGENTS.md` holds the repository conventions.

## Run the tests

Each `tests/*_spec.lua` is a self-contained busted spec. The flake's development shell provides `busted`, `nlua`, `curl` and Neovim, and sets `STRAPS_ROOT` to the flake's Straps input. Run one busted process per spec:

```sh
nix develop --no-write-lock-file -c busted tests/fork_spec.lua
nix develop --no-write-lock-file -c env STRAPS_ROOT=/absolute/path/to/straps busted tests/fork_spec.lua
nix develop --no-write-lock-file -c bash -c 'fail=0; for s in tests/*_spec.lua; do busted "$s" || fail=1; done; exit "$fail"'
```

Give `STRAPS_ROOT` as an absolute path: `tests/contextual_prompt_attest_spec.lua` changes the working directory, so a relative path such as `../straps` fails to load `straps.contextual`. `STRAPS_DIR` remains a compatibility fallback for `STRAPS_ROOT`. Without either, the specs look for a Straps checkout next to this repository, at `../straps`.

`nix flake check --no-write-lock-file` runs every spec, one busted process each, against the Straps input recorded in `flake.lock`.

## Known issue

Against the sibling `../straps` checkout, `tests/fork_spec.lua` (2 errors) and `tests/contextual_fork_spec.lua` (1 error) fail with `straps.registry.define: tool.<name>: declare exactly one of capability or capability_resolver`. With the development shell's default `STRAPS_ROOT`, the flake's Straps input, `tests/retention_fork_spec.lua` fails with `attempt to call field 'transcript_lines' (a nil value)`, so `nix flake check --no-write-lock-file path:.` fails too. The other specs pass in both cases. Fixing the specs is a separate code change.

## Verify the result

Apart from the known issue above, each busted run reports no failures. `:checkhealth straps-divergent` reports setup and registration without forking.

## Documentation

Behavior changes go in `doc/straps-divergent.txt` in the same change. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases. This repository tracks `doc/tags`; regenerate it after editing the help file:

```sh
nvim --clean --headless -c 'helptags doc' -c q
```
