# `testing judge`: a Claude model as judge

Asks a model of the Anthropic API about a list of items: a verdict for an eval, or where an element is on a screenshot.
It is a command of its own; no run, pipeline or sheet calls it.

**Every call costs money** (the API account, not a Claude subscription). Without `--send` nothing leaves the machine,
and with `$CI` set `--send` is refused. The test suite replaces the transport and calls no API. Never send customer data.

## Setup

- The `ant` CLI, and `$TESTING_ANT` set to its **absolute** path. A bare `ant` on `PATH` is usually Apache Ant, so none
  is looked up.
- Sign in once with `ant auth login` (or set `ANTHROPIC_API_KEY`). A key in the environment wins over the signed-in
  profile, so check which account is billed.

## Use

```
testing judge items.json                                   # says what it would send
testing judge items.json --send --out=verdicts.json        # one call per item
testing judge items.json --batch --wait --send             # a batch, half the price
testing judge items.json --batch-id=msgbatch_... --send    # fetch a batch sent earlier
```

`--model`: `haiku` (default, `claude-haiku-5-5`, for mass work), `sonnet` (`claude-sonnet-5-6`, for judgment) or any
`claude-...` id. `--max-tokens` (default 1024). `--batch` without `--wait` prints the batch id on stderr and ends;
`--wait` asks every 20 s for up to an hour.

## Items

A JSON list:

```json
[
  { "id": "case-1", "system": "Answer with PASS or FAIL only.", "prompt": "Expected: 4. Actual: 4. Verdict?" },
  { "id": "ok-button", "prompt": "Give the pixel position of the OK button as x,y.", "image": "shot.png" }
]
```

`id` (1 to 64 of `A-Z a-z 0-9 _ -`, unique) is the `custom_id` of a batch: results are matched by it, never by position.
`image` (png, jpg, webp, gif) is sent before the prompt; a relative path is taken from the current directory.

## Result

One JSON object on stdout (or `--out`): `model`, `batch`, `results` in the order of the items (`id`, `ok`, `text`,
`error`, `usage`) and `usage` (tokens of all results, `usd` for the models with a known price; an estimate, the Console
has the bill). An answer that did not finish (`max_tokens`, a refusal) is `ok: false`.

Exit `0` every item answered (or nothing sent), `1` an item failed, `2` refused or usage, `3` the API call failed.
