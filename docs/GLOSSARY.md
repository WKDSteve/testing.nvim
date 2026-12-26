# Glossary

The words this repository uses, explained as far as they matter here. It is not
a manual: each entry says what the term means in testing.nvim and where to read
more. All subcommands and options are in [CLI.md](CLI.md).

- [Runs and verdicts](#runs-and-verdicts)
- [Isolation and safety](#isolation-and-safety)
- [Cache and selection](#cache-and-selection)
- [Pipeline and CI](#pipeline-and-ci)
- [Sheets and reports](#sheets-and-reports)
- [Family libraries](#family-libraries)

## Runs and verdicts

| Term | Meaning here | More |
| --- | --- | --- |
| **spec** | A test file of the project, by default `TESTS/**/*_spec.lua`; its single checks are reported as cases. | [CONFIG.md](CONFIG.md) |
| **dialect** | The shim that gives a spec file the helpers it was written against (`busted`, the shared harness styles, `script`, ...), so it runs unchanged. | [DIALECTS.md](DIALECTS.md) |
| **verdict** | What a run says about itself: `green`, `green-partial` or `red`. | [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-verdict) |
| **green-partial** | Exit `0`, but not everything was looked at: a selection, a case filter, a skipped case or files left unrun. | [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-verdict) |
| **sentinel** | The "all green" last line that only a complete green run prints (`testing ci`: `TESTING_CI_OK`); a CI step may search for it. | [EXIT-CODES.md](EXIT-CODES.md) |
| **flaky** | A case that failed and then passed on a retry (`--retry-failed`); the run stays red unless `--allow-flaky` is given. | [CLI.md](CLI.md#retry-and-flaky) |

## Isolation and safety

| Term | Meaning here | More |
| --- | --- | --- |
| **child editor** | A separate headless Neovim in which a spec file, or one case, runs. | [ISOLATION.md](ISOLATION.md#isolated) |
| **isolation mode** | What runs where: `none`, `soft`, `file`, `case` or `auto` (`--isolated`). | [ISOLATION.md](ISOLATION.md#isolated) |
| **RPC child** | A child editor that a spec drives like a user: keys, screen, notifications (`testing.rpc`). | [CHILD.md](CHILD.md) |
| **warm pool** | Opt-in reuse of child editors from file to file, each reset and checked in between (`--pool-reuse`). | [ISOLATION.md](ISOLATION.md#the-warm-pool) |
| **linked temp folder** | Opt-in run in which the temp folder of every child is behind a link, and proves it (`--linked-tmp`). | [ISOLATION.md](ISOLATION.md#a-temp-folder-behind-a-link---linked-tmp) |
| **guard** | A safety net around a spec that reports what it leaves behind, writes, spawns or asks. Not a sandbox. | [GUARDS.md](GUARDS.md) |
| **effects ledger** | The record of what a case did to the outside world: processes, network, writes outside the temp directory. | [GUARDS.md](GUARDS.md#the-effects-ledger) |
| **trusted root** | A project whose Lua the command-line runner may run; any other root ends with exit `2` before anything of it is loaded. | [CONFIG.md](CONFIG.md#workspace-trust) |

## Cache and selection

| Term | Meaning here | More |
| --- | --- | --- |
| **result cache** | Opt-in (`--cached`): a spec file whose inputs are unchanged since a green run does not run, and its cases are marked `cached`. | [CACHE.md](CACHE.md) |
| **affected selection** | Runs only the spec files that the git changes can reach (`--changed`, `--since`, `--affected`). Always a partial run. | [CACHE.md](CACHE.md#affected-selection) |
| **stale pass** | A cached result that a new run does not reproduce; `--cache-audit` re-runs cache hits to find them. | [CACHE.md](CACHE.md#the-cache-proves-itself-audit-and-key-flip) |
| **stamp** | The statement written after a complete green run; `testing verify` compares the tree with it and runs no spec. | [CACHE.md](CACHE.md#stamp) |

## Pipeline and CI

| Term | Meaning here | More |
| --- | --- | --- |
| **pipeline** | The checks of a repository (stylua, luacheck, the specs, conformance, own steps), run by `testing ci`. | [CI.md](CI.md) |
| **step, profile, preset** | A step is one check of the pipeline, a preset is a ready-made step, a profile is a named list of steps such as `fast` or `full`. | [CI.md](CI.md#the-ci-section) |
| **proof** | The record that a tree passed a profile; `testing ci verify` checks that it still holds. | [CI.md](CI.md#verify-is-this-state-already-proven) |
| **ci commit** | Checks a commit in a git worktree of its own, not the working tree, and compares red results with its parent. | [CI.md](CI.md#check-a-commit-testing-ci-commit) |
| **regression / known-red** | Verdicts of `ci commit`: something is newly broken / it is red, but nothing of it is new. | [CI.md](CI.md#check-a-commit-testing-ci-commit) |
| **land** | `testing ci land`: the commit goes to a check branch, and `main` moves only after the hosted CI is green. | [CI.md](CI.md#land-through-the-hosted-ci-testing-ci-land) |
| **queue** | Heavy runs of one machine wait for each other instead of running at once. | [CI.md](CI.md#one-heavy-run-at-a-time-the-queue) |
| **runner guard** | A hook on a self-hosted GitHub runner that refuses a job unless its rules allow the event, the actor and the commit. | [RUNNER-GUARD.md](RUNNER-GUARD.md) |

## Sheets and reports

| Term | Meaning here | More |
| --- | --- | --- |
| **test sheet** | A live check written as data (`TESTS/sheets/*.sheet.lua`): the machine part runs, the judgement is left to a person. | [SHEETS.md](SHEETS.md) |
| **feature sheet** | A sheet that checks one functionality the way its user meets it; the functionalities are listed in a catalog. | [SHEETS.md](SHEETS.md#feature-sheets-and-the-catalog-feature-testssheetsfeatureslua) |
| **conformance** | The checks K1 to K17 that run on every plugin with a `.testing.lua`, without spec code; report only until gated. | [CONFORMANCE.md](CONFORMANCE.md) |
| **surface** | What a plugin offers its user (keymaps, commands, autocommands, API, config keys) and how much of it the specs exercised. | [SURFACE.md](SURFACE.md) |
| **Result-IR** | The result of a run as JSON; every reporter and the cache read it. | [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#result-ir) |
| **testing-export** | The versioned documents about a repository or a fleet that other programs read; no absolute paths. | [OUTPUT-FORMATS.md](OUTPUT-FORMATS.md#the-contract-testing-export1) |

## Family libraries

| Term | Meaning here | More |
| --- | --- | --- |
| **lib.nvim** | Shared base of the plugins of this family: command layer, notifications, file writes, progress. | [lib.nvim](https://github.com/WKDSteve/lib.nvim) |
| **ui.nvim** | Optional here: it draws the dialog that asks a question (`vim.ui.select` without it), and its right-click menu shows this plugin's entries. | [ui.nvim](https://github.com/WKDSteve/ui.nvim) |
