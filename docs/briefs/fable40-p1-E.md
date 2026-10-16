# Brief P1-E: split tools/vectors/generate.py (fable-40 Phase 1, #25)

Implementer: generic `implementer` agent (the `meshkit-implementer` rule "do not read tools/vectors" exists for independence of the two implementations; this batch is a pure mechanical move of the generator and changes no vector). Sonnet, medium. No Swift, no build folder, no `swift test`.

## Goal
`tools/vectors/generate.py` is one 3526-line file. Split it into a small package plus the same entry point, with ZERO change to the generated output.

## Constraints
- `spec/vectors/*.json` must stay BYTE-IDENTICAL. You may not edit anything under `spec/`, `Sources/`, `Tests/`, `tools/ref_python/`, `docs/`.
- `tools/ref_python/.venv/bin/python tools/vectors/generate.py` must still work from the repo root exactly as `CLAUDE.md` documents (including `--out DIR`). Keep `generate.py` as the entry point (argparse + `main()`); it imports the package (`sys.path[0]` is `tools/vectors/` when run as a script, so a package directory next to it, e.g. `tools/vectors/vecgen/`, imports cleanly; keep it importable when run from any cwd).
- Layout, one module per vector file plus shared helpers, following the existing section banners (`# ---- primitives`, `bodies`, `envelope`, `oracle`, `keys`, `crew_key.json`, `envelope.json`, `qr.json`, `replay.json`, `review cases and Draft 2` (lines ~1172-1998, they feed envelope/qr/replay), `node_config.json (spec 13)`, `main`): e.g. `common.py` (or `primitives.py`, `bodies.py`, `codec.py`, `oracle.py`, `keys.py` as you find natural), `crew_key.py`, `envelope.py` (+ `envelope_extra.py` for the review/Draft 2/chat-ui/Draft 9 additions if `envelope.py` would still be huge), `qr.py`, `replay.py`, `node_config.py`. No circular imports; shared constants (TS, NOW, FN, K1..K4 ...) live in the lowest module that needs them. Move code VERBATIM (do not refactor, rename or reformat; at most add imports). Prefer a throwaway script (in the scratchpad dir, not the repo) that slices the original by line range and writes the modules, over retyping text.
- Keep a module docstring at the top of each new file saying what vector file it produces and which spec sections it follows (one or two lines, taken from the original comments).

## Files you may create/edit
Only under `tools/vectors/`: `generate.py` and the new package. Keep the original as `generate.py` (rewritten thin). If the repo has `tools/vectors/__pycache__`, it is gitignored.

## Proof (all must be shown in your report)
1. Before you start: `tools/ref_python/.venv/bin/python tools/vectors/generate.py --out <scratch>/before` and keep it.
2. After: the same into `<scratch>/after`; `diff -r <scratch>/before <scratch>/after` is empty AND `diff -r <scratch>/after spec/vectors` is empty AND `git diff --exit-code -- spec/vectors` is clean after running it with the default `--out`.
3. `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` still passes (run from repo root).
4. `wc -l` of each new module and of `generate.py`; no module over ~1300 lines unless the original section forces it (say which).
(The `.venv` under `tools/ref_python/` is a symlink: never stage or edit it.)

## Report
New files, line counts, the proofs above verbatim, anything you could not keep verbatim.
