# Contributing to straps-divergent

This file holds the test commands for straps-divergent. `AGENTS.md` holds the repository conventions.

## Run the tests

Each `tests/*_spec.lua` is a self-contained busted spec. The flake's development shell provides `busted`, `nlua`, `curl` and Neovim, and sets `STRAPS_ROOT` to the flake's Straps input. Run one busted process per spec:

```sh
nix develop --no-write-lock-file -c busted tests/fork_spec.lua
nix develop --no-write-lock-file -c env STRAPS_ROOT=/absolute/path/to/straps busted tests/fork_spec.lua
nix develop --no-write-lock-file -c env STRAPS_ROOT="$PWD/../straps" bash -c 'fail=0; for s in tests/*_spec.lua; do busted "$s" </dev/null || fail=1; done; exit "$fail"'
```

`STRAPS_DIR` remains a compatibility fallback for `STRAPS_ROOT`. Without either, the specs look for a Straps checkout next to this repository, at `../straps`.

`nix flake check --no-write-lock-file` runs every spec, one busted process each, against the Straps input recorded in `flake.lock`.

The `tests-nightly` check runs the same tests on the Neovim nightly that `flake.lock` pins, on every system except `x86_64-darwin`. A weekly CI run uses the newest nightly.

## Straps revision

`hook.after_tool.divergent` calls `registry.child_can_call`, which Straps added in revision `c5b24f0`. With an older Straps, `tests/fork_spec.lua` fails with `attempt to call field 'child_can_call' (a nil value)`. `flake.lock` pins Straps `b226401`, which has the function.

## Verify the result

Each busted run must report zero failures, errors and pending cases. `:checkhealth straps-divergent` reports setup and registration without forking.

## Documentation

Behavior changes go in `doc/straps-divergent.txt` in the same change. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases.
