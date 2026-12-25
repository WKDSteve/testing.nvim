# win-link-probes

For measuring only, never to be landed. On Windows Neovim is said to keep the name of a junction in the names of its
buffers and in `getcwd()`, where Linux and macOS resolve it. Each script puts one plugin into that situation.

```
nvim --clean -l win-link-probes/<script>.lua <folder of the plugin> <folder of lib.nvim>
```

The folders can also be given as `<NAME>_NVIM_DIR` and `LIB_NVIM_DIR`, e.g. `LANGUAGE_NVIM_DIR`. A checkout of the branch
is enough, nothing is installed. No window is needed.

| script | run against | what a `FEHLER` means |
| --- | --- | --- |
| `names.lua` (no arguments) | Neovim alone | start here: the `#` lines say what Neovim does with the link |
| `language.lua` | `esp/scan-folder-boundary` 3702dd2 | the open buffers of the folder are not spell-checked |
| `mdview.lua` | `esp/linked-folder` b487284 | the tab of the file has no group color |

lib.nvim: `main` 60aaac2c.

Each case prints one line, `OK` or `FEHLER`, then the name Neovim reports and the name it is compared with. `n/a` when
no link can be made or a folder is missing. Exit: 0 all `OK`, 1 a `FEHLER`, 2 a folder is missing.

A script makes its folder below Neovim's own temp folder and takes it away again: the link first and by itself, then the
rest, and nothing at all when the link is still there.

`WINLINK_SIMULATE=1` makes up the names on a system that resolves links. It shows that a probe can fail, it measures
nothing: do not set it on Windows.
