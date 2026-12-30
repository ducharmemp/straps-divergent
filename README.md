# straps-divergent

Fork a session into a new one that keeps the full transcript, from `:StrapsFork` or the agent's `fork` tool. An extension for [Straps](https://github.com/ducharmemp/straps).

```
:StrapsFork -- try the same refactor with a visitor instead
fork{ task = "Write the migration tests while I finish the schema" }
```

The first line is the command you type; the second is the tool call the agent makes, written as a Lua table. A fork starts with everything the source session holds: the files read, the findings, the decisions. Use a fork when the task needs the source's context and restating it would take more text than the task itself.

A subagent is a child session that reports its final reply to the agent that started it. Straps' own `spawn` tool starts one with an empty context. A fork from the agent runs as its subagent, in parallel with the source. A fork from `:StrapsFork` is an independent session in a new split.

straps-divergent makes no network requests of its own. Straps sends this extension's tool definition, tool results, prompt text and the one line it appends to a `spawn` result to your session's provider with the rest of the session. With Messenger session sync enabled, the phone receives a fork's task and session title when the fork starts, and for a fork the agent starts, the source session's title and conversation ID and the fork's last known run status. The phone then receives the fork's replies, questions and permission requests, as for any synced session. Sync does not send the copied transcript. The extension sends nothing else. Each request a fork makes resends the copied transcript to the fork's provider. A fork inherits images from the copied blocks. Straps checks permission to send those images for the fork. Approval in the source session does not carry over. That provider is the source session's, unless a Lua caller of `fn.fork` sets `provider`. The agent's `fork` call can pick another model of that provider, which changes the price per token. Usage charges may apply; the copied transcript counts as input tokens on every request. See `:help straps-divergent-data`.

## Requirements

Neovim 0.11 or newer, Straps at revision `c5b24f0` or newer (the first with `registry.child_can_call`) set up before this extension, `curl` and an API key or provider login for Straps.

## Install

Included in [straps-suite](https://github.com/ducharmemp/straps-suite) as `extensions.divergent`.

Try it: `nix run github:ducharmemp/straps-divergent#trynix`. `trynix` is a flake package that starts Neovim with Straps and this extension configured. Inside it, run `:StrapsLogin` to enter an Anthropic API key, then `:Straps` to open a session.

## Quick start

On a session buffer with no run in progress, run `:StrapsFork`. It prompts for an instruction, opens the fork in a split and starts its run; Neovim reports `straps-divergent: forked into buffer N`. `:StrapsFork!` opens the fork idle so you can edit it before pressing `<CR>`.

## Standalone install

lazy.nvim:

```lua
{
  'ducharmemp/straps-divergent',
  lazy = false,
  dependencies = { 'ducharmemp/straps' },
  main = 'straps-divergent',
  opts = {},
}
```

Keep your Straps spec with its `setup()` call; lazy.nvim runs it before this extension's setup. `setup()` errors when Straps is not set up.

vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({
  'https://github.com/ducharmemp/straps',
  'https://github.com/ducharmemp/straps-divergent',
})
require('straps').setup()
require('straps-divergent').setup()
```

Nixvim flake inputs:

```nix
{
  inputs.straps.url = "github:ducharmemp/straps";
  inputs.straps-divergent.url = "github:ducharmemp/straps-divergent";
}
```

Nixvim configuration:

```nix
{
  imports = [
    inputs.straps.nixvimModules.default
    inputs.straps-divergent.nixvimModules.default
  ];
  plugins.straps.enable = true;
  plugins.straps-divergent.enable = true;
}
```

## Configuration

`setup()` takes no options. The agent sets `fork` parameters per call, such as `max_turns` (default 24) and `timeout_ms` (default 600000). `:help straps-divergent-tool` lists every parameter, and `:help straps-divergent-registry` describes the registry entries, the Straps definitions behind forking that you can redefine at runtime.

## Documentation

`:help straps-divergent` covers `:StrapsFork`, the `fork` tool, context archives and costs. `:checkhealth straps-divergent` reports setup order and registration without forking.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).
