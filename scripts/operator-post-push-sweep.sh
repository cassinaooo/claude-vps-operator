#!/usr/bin/env bash
# Operator-side cleanup sweep reminder.
#
# Wired as a PostToolUse hook in ~/.claude/settings.json on the operator
# machine. Fires after every Bash tool call; only does anything if the
# command was a git push. Exits with code 2 + stderr so the operator (me)
# sees a system reminder with the sweep checklist.
#
# Mirrors the worker-side post-push-cleanup.sh on the VPS, but tailored to
# operator-side concerns (README, skills, operator memory).

set -euo pipefail

INPUT=$(cat)
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")

# Match `git push` only when the WHOLE command starts with it (after optional
# whitespace). This avoids false-positives from `git push` appearing as text
# inside arguments (e.g. `gh pr create --body "see git push docs"`) or inside
# loop strings (e.g. `for x in 'cd /; git push'; do ...`).
#
# Trade-off: chained pushes like `git add . && git push` won't trigger. In
# practice we push as a standalone command, so this is acceptable.
if [[ ! "$CMD" =~ ^[[:space:]]*git[[:space:]]+push([[:space:]]|$) ]]; then
  exit 0
fi

cat >&2 <<'REMIND'
You just pushed on the operator side. Run the operator sweep before declaring done:

1. **Watch CI green** on the PR you opened — `gh pr checks --watch`. If
   anything fails, fix and re-push.

2. **README sweep**: did this change anything architectural that a future
   reader would need to understand from cold? If yes, fold it into
   README.md — existing sections (Architecture, Persistence, Secret
   management, Worker permissions, Gotchas, Layout) or a new section.

3. **Memory sweep**: did this surface a new convention, gotcha, or design
   decision for operator-side work? Add or extend a memory file at
   ~/.claude/projects/-home-cassiano-claude-code-vps-operator/memory/.
   Don't duplicate; only add what's genuinely new. The auto-backup hook
   pushes the memory repo on each Edit/Write — no manual push needed.

4. **Skill sweep**: did this change how /create-vps, /destroy-vps,
   /sync-secrets, /start-feature-worker, or any other skill should behave?
   Update the corresponding .md in .claude/commands/.

5. **PR thread reply**: describe what landed in the cleanup commit(s) so
   the user can review the chain without diffing.
REMIND
exit 2
