# Cursor model fallback, 2026-10-07

Claude and GPT credits were unavailable. Only `.cursor/agents/` model lines were switched to Grok 4.7 high and Composer 2.5. `.claude/agents/` and `CLAUDE.md` were left unchanged.

Put the model lines below back, then delete this file.

| File | Restore to |
|---|---|
| agents/meshkit-implementer.md | claude-sonnet-5-5-high |
| agents/meshkit-code-reviewer.md | claude-opus-5-5-high |
| agents/meshkit-spec-adversary.md | claude-opus-5-5-high |
| agents/meshkit-python-reference.md | gpt-5.3-codex |
| agents/meshkit-cross-reviewer.md | gpt-5.3-codex |
| agents/meshkit-verifier.md | composer-2.5[] (never changed) |

Orchestrator chat: set the picker back to Sonnet 5.5 high. While this fallback is in effect, set that picker to Grok 4.7 high. `CLAUDE.md` still names Sonnet, Opus, and Codex; do not launch subagents on those models until the lines above are restored.

While this fallback is in effect, do not launch `meshkit-cross-reviewer`. It is not on a different model family from the code reviewer, so the second review is a second bill for the same pass.
