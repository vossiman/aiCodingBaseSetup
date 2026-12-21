{
  "version": 1,
  "_comment": "Defaults for dev-process-lite. A repo pins its own in .dev-process/routes.json. A route names a family (resolved to the newest installed model by routes.sh) or an exact model, which wins. merge, docs and review are read by review-by-harness/tier.sh; a repo file may set any of them, and may hold nothing else. review.docs is a list of plain-docs paths, not of file types: a file it does not name counts as code.",
  "merge": "auto",
  "docs": "pr",
  "review": {
    "none_max_lines": 10,
    "council_lines": 800,
    "sensitive_council_lines": 200,
    "sensitive": ["*auth*", "*secret*", "*credential*", "*redact*", "*hook*", "*migration*", "*install*", "*release*", "*deploy*"],
    "docs": ["*README.md", "*README.rst", "*CHANGELOG.md", "*CONTRIBUTING.md", "*TODO.md", "docs/*.md", "docs/*.rst", "docs/*.adoc", "*/docs/*.md", "*/docs/*.rst", "*/docs/*.adoc"],
    "docs_as_code": ["*CLAUDE.md", "*AGENTS.md", "*AGENTS.override.md", "*SKILL.md", "*SHIP_CHECK.md", "*REQUIREMENTS.md", "*DEV_PROCESS.md", "*.tpl", "skills/*", "*/skills/*", "prompts/*", "*/prompts/*", "*/agents/*", ".claude/*", ".codex/*", ".cursor/*", ".agents/*"],
    "docs_review": ["specs/*", "*/specs/*", "plans/*", "*/plans/*", "spec.*", "*/spec.*", "*-spec.*", "*_spec.*", "design.*", "*/design.*", "*-design.*", "*_design.*", "plan.*", "*/plan.*", "*-plan.*", "*_plan.*", "*privacy*", "*terms*", "*legal*", "*imprint*", "*impressum*", "*datenschutz*", "*license*", "*notice*", "*store-listing*", "*/play/listing*"],
    "ignore": ["*.lock", "*-lock.json", "*-lock.yaml", "go.sum", "*/go.sum", "*.min.js", "*.min.css", "*.snap", "*.png", "*.jpg", "*.jpeg", "*.gif", "*.webp", "*.ico", "*.pdf", "*.woff", "*.woff2", "*.ttf", "*.zip", "*.gz", "*.mp3", "*.mp4"]
  },
  "routes": {
    "claude": {
      "overseer": { "harness": "claude", "family": "opus", "effort": "high" },
      "implementer": { "harness": "claude", "family": "sonnet", "effort": "low", "note": "low since 2026-10-03: phase 1 low/medium pairs were byte-identical for plans that carry the code; use medium when the brief leaves design to the implementer." },
      "complex-implementer": { "harness": "claude", "family": "opus", "effort": "high" },
      "reviewer": { "harness": "codex", "family": "sol", "effort": "high" },
      "assessor": { "harness": "claude", "family": "opus", "effort": "high" },
      "council-1": { "harness": "codex", "family": "astra", "effort": "high" },
      "council-2": { "harness": "antigravity", "family": "neon", "effort": "high" },
      "council-fallback": { "harness": "cursor", "family": "grok", "effort": "xhigh", "note": "Owner decision 2026-12-21: takes the seat of a council reviewer whose subscription is used up. Not in the cursor table, where Grok is the entry." }
    },
    "codex": {
      "overseer": { "harness": "codex", "family": "sol", "effort": "high" },
      "implementer": { "harness": "codex", "family": "luna", "effort": "medium", "note": "Owner choice as the Sonnet-level counterpart; unproven, revisit with own evals." },
      "complex-implementer": { "harness": "codex", "family": "sol", "effort": "high" },
      "reviewer": { "harness": "claude", "family": "opus", "effort": "high" },
      "assessor": { "harness": "codex", "family": "sol", "effort": "high" },
      "council-1": { "harness": "claude", "family": "opus", "effort": "high" },
      "council-2": { "harness": "antigravity", "family": "neon", "effort": "high" },
      "council-fallback": { "harness": "cursor", "family": "grok", "effort": "xhigh", "note": "Owner decision 2026-12-21: takes the seat of a council reviewer whose subscription is used up. Not in the cursor table, where Grok is the entry." }
    },
    "cursor": {
      "overseer": { "harness": "cursor", "family": "grok", "effort": "xhigh" },
      "implementer": { "harness": "cursor", "family": "grok", "effort": "medium" },
      "complex-implementer": { "harness": "cursor", "family": "grok", "effort": "xhigh" },
      "reviewer": { "harness": "codex", "family": "astra", "effort": "high", "note": "Owner override 2026-10-03: the only frontier row. Alternative: harness claude, family fable." },
      "assessor": { "harness": "cursor", "family": "grok", "effort": "xhigh" },
      "council-1": { "harness": "codex", "family": "astra", "effort": "high" },
      "council-2": { "harness": "antigravity", "family": "neon", "effort": "high" }
    }
  }
}
