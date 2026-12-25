# win-link-probes

For measuring only, never to be landed. On Windows Neovim keeps the name of a junction in the names of its
buffers and in `getcwd()`, where Linux and macOS resolve it. Each script puts one plugin into that situation.

```
nvim --clean -l win-link-probes/<script>.lua <folder of the plugin> <folder of lib.nvim>
```

The folders can also be given as `<NAME>_NVIM_DIR` and `LIB_NVIM_DIR`, e.g. `LANGUAGE_NVIM_DIR`. A checkout of the branch
is enough, nothing is installed. No window is needed.

| script | run against | what a `FEHLER` means |
| --- | --- | --- |
| `names.lua` (no arguments) | Neovim alone | start here: the `#` lines say what Neovim does with the link |
| `language.lua` | **`esp/link-named-buffers` 054ad0a** | the open buffers of the folder are not spell-checked |
| `mdview.lua` | **`esp/link-named-buffers` fcdf285** | the tab of the file has no group color |
| `lsp.lua` | **`esp/linked-folder` aa51fca** | the diagnostics of a project that is switched off are shown |
| `open.lua` | **`esp/linked-folder` 5caeacc** | `:Open viewer` shows the whole path instead of the short one |
| `gopath.lua` | `main` 42f92f1 | the text on disk is read instead of the unsaved one |
| `pickers.lua` | `main` a001811 | long `../..` links; a renamed file leaves its buffer at the old name; no rank for a visited file |
| `lib.lua` | `main` 60aaac2c | a saved module is not loaded again |
| `tasks.lua` | **`esp/linked-badges` f422d19** | the tree shows no task counts |
| `filetree.lua` (third argument: ui.nvim) | `main` ea93206 | the own tree marks no open file, or no error |
| `replacer.lua` (third argument: ui.nvim) | **`esp/asked-linked-path` 335f268** | a renamed folder leaves its buffers at the old name |

**Bold: not `main`, but this branch at this commit.** With another commit the script prints a `#    WARNING` line and goes on.
`language` and `mdview` have the fix there: every line should be `OK`. Without it, `esp/scan-folder-boundary` 3702dd2 and
`esp/linked-folder` b487284, the file opened through the link is a `FEHLER`.

lib.nvim: `main` 60aaac2c. ui.nvim: any current `main` (`UI_NVIM_DIR`). `lib.lua` takes only the folder of lib.nvim.

`rules`, `debugging`, `github_stats` and `testing` have no script: nothing was found there.

Each case prints one line, `OK` or `FEHLER`, then the name Neovim reports and the name it is compared with. `n/a` when
no link can be made or a folder is missing. Exit: 0 all `OK`, 1 a `FEHLER`, 2 a folder is missing.

A script makes its folder below Neovim's own temp folder and takes it away again: the link first and by itself, then the
rest, and nothing at all when the link is still there.

`WINLINK_SIMULATE=1` makes up the names on a system that resolves links. It shows that a probe can fail, it measures
nothing: do not set it on Windows.
