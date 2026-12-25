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
| `language.lua` | **`esp/link-named-buffers` 49f637d** | the open buffers of the folder are not spell-checked |
| `mdview.lua` | **`esp/link-named-buffers-2` 6aba0b5** | the tab of the file has no group color |
| `lsp.lua` | **`esp/link-named-buffers` 35ba6c4** | the diagnostics of a project that is switched off are shown |
| `open.lua` | **`esp/link-named-buffers` 5bcbae4** | `:Open viewer` shows the whole path instead of the short one |
| `gopath.lua` | **`esp/link-named-buffers` 1253d4a** | the text on disk is read instead of the unsaved one |
| `pickers.lua` | **`esp/link-named-buffers` 1868152** | long `../..` links; a renamed file leaves its buffer at the old name; no rank for a visited file |
| `lib.lua` | **`esp/lib-entry-key` c187267a** | a saved module is not loaded again |
| `tasks.lua` | **`esp/link-named-buffers` 1d45c47** | the tree shows no task counts |
| `filetree.lua` (third argument: ui.nvim) | **`esp/link-named-buffers` 7971277** | the own tree marks no open file, or no error |
| `replacer.lua` (third argument: ui.nvim) | **`esp/link-named-buffers` 1412078** | a renamed folder leaves its buffers at the old name |

**Bold: not `main`, but this branch at this commit.** With another commit the script prints a `#    WARNING` line and goes on.
Each of them has the fix: every line should be `OK`.

lib.nvim: **`esp/lib-entry-key` c187267a** for all of them, the fixes need its `lib.nvim.fs.entry_key`. ui.nvim: any current `main` (`UI_NVIM_DIR`). `lib.lua` takes only the folder of lib.nvim.

`rules`, `debugging`, `github_stats` and `testing` have no script: nothing was found there.

Each case prints one line, `OK` or `FEHLER`, then the name Neovim reports and the name it is compared with. `n/a` when
no link can be made or a folder is missing. Exit: 0 all `OK`, 1 a `FEHLER`, 2 a folder is missing.

A script makes its folder below Neovim's own temp folder and takes it away again: the link first and by itself, then the
rest, and nothing at all when the link is still there.

`WINLINK_SIMULATE=1` makes up the names on a system that resolves links. It shows that a probe can fail, it measures
nothing: do not set it on Windows.
