# Diff Speed v3 — SIMD128 WASM Myers Diff

[![make.fun · diff-speed-01-run-20261126](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/moonku-ai/diff-speed-01-run-20261126-v3/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126/leaderboard?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/moonku-ai/diff-speed-01-run-20261126-v3/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126?utm_source=github&utm_medium=readme&utm_campaign=diff-speed-01-run-20261126)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Entry for the make.fun bounty
[diff-speed-01-run-20261126 — "Diff two texts faster, 27 November 2026"](https://make.fun/competitions/diff-speed-01-run-20261126):
a faster drop-in for `makefun-diff 1.0.0`, byte-identical output, pure JS +
self-written WebAssembly, no third-party dependencies.

## How it works

`main.ts` (the harness driver) reads every case from `/input/cases.json`,
answers each with `run()` from `solve.js`, and writes `/output/answers.json`.

`solve.js` embeds a hand-written WebAssembly module (compiled from `myers.wat`,
written from the `makefun-diff 1.0.0` specification in the kit `RULES`):

1. **Line interning** — FNV-1a open-addressing hash table maps each distinct
   line to a small integer id, so line equality is one integer compare.
2. **Trim** — common prefix/suffix of lines, exactly as the reference does.
3. **Myers greedy forward pass** — `V[d][j]` = furthest old-lines consumed,
   deletion wins ties, no edge-diagonal pruning, snake follows every run of
   equal lines. All `V` rows are stored for the backtrack, which reproduces
   the reference's exact edit script (including its tie-breaks).
4. **SIMD128 over the (d, k) loop** — the interior of each row `d` is computed
   in groups of 4 diagonals: del/ins candidates and max as `i32x4` ops, a
   vectorised snake check (gather via `v128.load32_lane` + `i32x4.bitmask`),
   and a scalar snake fixup only for lanes that advance. Edge cells
   (`j = 0`, `j = d`) and the remainder are scalar.

## Local results (median of 5 warm runs, kit practice set)

| version | `run()` median |
|---|---|
| v2 (live entry) | 232 ms |
| v3 scalar WASM | 218 ms |
| v3 SIMD128 | 166 ms |
| v3 SIMD128 + vectorised snake | 145 ms |
| v3 + hoisted kvec, vector clamp, `lt_u` validity, termination pre-filter | **~115 ms** |

Differential test vs the kit oracle (`makefun-diff 1.0.0`): **326/326 cases
byte-identical** (practice 4/4, 12 generated sets, 300 tiny random cases,
10 edge cases).

## Files

- `solve.js` — the entry (`run(input)`), WASM embedded as base64.
- `main.ts` — the harness driver.
- `myers.wat` — the WebAssembly Text source of the embedded module.
- `myers.wasm` — the compiled module (also embedded in `solve.js`).
- `package.json`, `LICENSE` (MIT).

## License

MIT — see [LICENSE](LICENSE).
