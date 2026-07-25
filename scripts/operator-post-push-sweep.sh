#!/usr/bin/env bash
# Operator-side cleanup sweep reminder.
#
# Wired as a PostToolUse hook in this repo's .claude/settings.json (project
# scope — applies on any host that clones the repo). Fires after every Bash
# tool call; only does anything if the command was a git push. Exits with
# code 2 + stderr so the operator (me) sees a system reminder with the
# sweep checklist.
#
# Mirrors the worker-side post-push-cleanup.sh on the VPS, but tailored to
# operator-side concerns (README, skills, operator memory).

set -euo pipefail

INPUT=$(cat)
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")

# Fire on `git push` at command start OR after a shell chain operator
# (`;` `&&` `||` `|`). Catches the chained pattern (e.g. `git commit && git push`)
# which is genuinely common — agents are heavily inclined to chain.
#
# Trade-off: false-positives on text containing `&& git push` or `; git push`
# inside PR bodies, heredocs, or test strings. Harmless reminders; better to
# over-fire than miss a real push.
if ! echo "$CMD" | grep -qE '(^[[:space:]]*git[[:space:]]+push([[:space:]]|$))|([;&|]+[[:space:]]*git[[:space:]]+push([[:space:]]|$))'; then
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
   decision for operator-side work? Add or extend a memory file in the
   operator memory dir (this project's Claude memory path — git-backed).
   Don't duplicate; only add what's genuinely new. The auto-backup hook
   pushes the memory repo on each Edit/Write — no manual push needed.

4. **Skill sweep**: did this change how /create-vps, /destroy-vps,
   /sync-secrets, /start-feature-worker, or any other skill should behave?
   Update the corresponding .md in .claude/commands/.

5. **PR thread reply**: describe what landed in the cleanup commit(s) so
   the user can review the chain without diffing.
REMIND
exit 2
