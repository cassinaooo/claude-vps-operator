Start a named worker for a feature task and print the standard prompt to paste into the session.

Usage: /start-feature-worker <worker-name> <repo-url> <one-line feature description>

## Prompt-writing principles (apply when filling in `<FEATURE>` below)

- **State the goal, not the solution.** Describe what should be true when it's done. Do NOT suggest architectures, libraries, schema designs, or rollout strategies in the prompt — the worker decides. Pointing at a known constraint or repro case is fine; prescribing the fix is not.
- **Always include concrete examples** when the user provided any (URLs, screenshots, exact error text). These ground the worker.
- **Flag relevant memory files** the worker should read at Step 1 — that's how you propagate hard-won learnings without re-prescribing them.

## Steps

1. Run the worker:
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/start-worker.sh <worker-name> <repo-url>
```

2. Tell the user to connect to the **<worker-name>** session in claude.ai/code (use **+ New session** to avoid stale UI routing) and paste the standard prompt below. Fill in FEATURE and BRANCH from the arguments. Add any project-specific memory pointers in Step 1 if relevant.

---

```
**Branch:** `feature/<BRANCH>`
**Task:** <FEATURE>

## Step 1 — Understand
Read any project memory files in `~/.claude/projects/-home-claude-projects-<repo-name>/memory/` that look relevant (especially anything pointed at above). Use the `adhoc-ui-screenshot` or `screenshot` skill if UI is involved, and pass screenshots to `interpret-screenshot-with-gemini`. Then report:
- Your understanding of the current behavior and the gap
- Your proposed plan (the strategy is yours to choose — pick something and justify it)
- Any decisions that need a human call (UX direction, library choice, migration scope, etc.) — list them and **wait for confirmation** before moving on

## Step 2 — Write failing tests (TDD)
Write Vitest tests (API/unit) and/or Playwright tests (UI) that assert the desired behavior. Run them and confirm they **fail**. Do not invoke Gemini or read screenshots into context during automated test runs.

## Step 3 — Implement
Run the tests after each meaningful change. Run `npx tsc --noEmit` after each meaningful change too (Vercel build is the only thing that catches tsc errors otherwise). **Commit after each logical step** — don't accumulate everything into one commit.

## Step 4 — Ship
Once all tests pass, push the branch and open a PR with a clear description of what changed and why.

## Step 5 — Cleanup
Before declaring done:
- Run the full test suite one more time end-to-end; confirm all tests pass
- Add regression coverage for anything the task touched that wasn't already tested
- Grep the codebase for stale references to anything you renamed/removed/replaced; delete or update
- Update README/docs/comments that referenced the old behavior
- Re-run `npx tsc --noEmit` to confirm types are clean
- Commit the cleanup (one final commit is fine if small) and push to the same PR
- Reply on the PR thread describing what cleanup landed in the last commit
```

---

Note: if the worker needs /login first (fresh VM after recreation), remind the user to SSH in as the claude user and run `/login` before starting workers.
