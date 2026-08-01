Start a named worker for a feature task and print the standard prompt to paste into the session.

Usage: /start-feature-worker <worker-name> <repo-url> <one-line feature description>

## Prompt-writing principles (apply when filling in `<FEATURE>` below)

- **State the goal, not the solution.** Describe what should be true when it's done. Do NOT suggest architectures, libraries, schema designs, or rollout strategies in the prompt — the worker decides. Pointing at a known constraint or repro case is fine; prescribing the fix is not.
- **Always include concrete examples** when the user provided any (URLs, screenshots, exact error text). These ground the worker.
- **Flag relevant memory files** the worker should read at Step 1 — that's how you propagate hard-won learnings without re-prescribing them.

## Steps

1. Run the worker:
```bash
bash "$(git rev-parse --show-toplevel)"/scripts/start-worker.sh <worker-name> <repo-url>
```

2. Tell the user to connect to the **<worker-name>** session in claude.ai/code (use **+ New session** to avoid stale UI routing) and paste the standard prompt below. Fill in FEATURE from the arguments. Add any project-specific memory pointers in Step 1 if relevant.

   **Don't hand the worker a branch name.** The worker picks one when it pushes, once it knows whether the work is a feature, a fix, a chore, or a spike.

---

```
**Task:** <FEATURE>

## Shared environment
There may be **other agents working in this box** at the same time. Be mindful of this when killing "stray servers" or processes in general — what looks stray may be another worker's dev server, port, container, or job. Only kill things you started; scope your own ports/servers rather than clearing everything, and never blanket-kill by name/port without checking it's yours.

## Step 1 — Understand
Read any project memory files in `.claude/memory/` in your clone that look relevant (especially anything pointed at above). Memory is branch-versioned in the repo: your base branch carries the vetted set from `main`.

**For any UI-touching task** (visual change, new screen, layout adjustment, gesture, etc.) — capture the current state with the `screenshot` or `adhoc-ui-screenshot` skill and **always** pass the result through `interpret-screenshot-with-gemini` before proposing the change. Same for verifying the change worked: capture the new state and interpret it. Don't trust DOM inspection alone for visual correctness.

Then report:
- Your understanding of the current behavior and the gap
- Your proposed plan (the strategy is yours to choose — pick something and justify it)
- Any decisions that need a human call (UX direction, library choice, migration scope, etc.) — list them and **wait for confirmation** before moving on

## Step 2 — Write failing tests (TDD)
Write Vitest tests (API/unit) and/or Playwright tests (UI) that assert the desired behavior. Run them and confirm they **fail**. Do not invoke Gemini or read screenshots into context during automated test runs.

## Step 3 — Implement
Run the tests after each meaningful change. Run `npx tsc --noEmit` after each meaningful change too (Vercel build is the only thing that catches tsc errors otherwise). **Commit after each logical step** — don't accumulate everything into one commit.

**Migration PR first:** if the work needs database schema changes, put the migration in its own separate PR and get it merged before the feature PR — the migration is applied to production ahead of the feature landing, and the preview environment database keeps working for the feature branch.

## Step 4 — Ship
Once all tests pass, create a branch, push it, and open a PR with a clear description of what changed and why. **You choose the branch name** — pick a prefix that matches what the work actually turned out to be (`feature/`, `fix/`, `chore/`, `docs/`, …), not whatever it was called when the task was handed to you.

**For any project with CI-built preview deploys (e.g. reader-app):** the PR description MUST **lead** (very top, before the summary) with:
- the **stable per-branch preview URL** to hit for manual/preview validation, and
- a one-line note that **Brave Shields must be DOWN** when validating — Brave blocks `*.sentry.io`, so client-side telemetry silently vanishes while server logs still flow (you'll think a feature is broken when it's just unlogged).

After opening the PR, **wait for CI to go green before declaring done.**

Use `gh run`, **not** `gh pr checks`. The worker token is a fine-grained PAT, and GitHub offers no Checks permission for that token type — `gh pr checks` always fails with `Resource not accessible by personal access token`. Every gating check on reader-app is GitHub Actions, which `gh run` reads via the Actions permission the token does have:

```bash
gh run list --branch "$(git branch --show-current)" --limit 10
gh run watch <run-id> --exit-status     # non-zero exit if the run fails
```

If any run fails, fix and re-push — do not call the work shipped until every required run is passing.

## Step 5 — Cleanup
Before declaring done:
- **Update memory**: if this work surfaced a new convention, gotcha, or design decision that future workers should know, add or extend the relevant `project-*.md` or `feedback-*.md` file in `.claude/memory/` in your clone, and **commit it to your branch** — memory rides your PR and gets reviewed like code. Don't duplicate what's already there; add only what's new.
- Run the full test suite one more time end-to-end; confirm all tests pass
- Add regression coverage for anything the task touched that wasn't already tested
- Grep the codebase for stale references to anything you renamed/removed/replaced; delete or update
- Update README/docs/comments that referenced the old behavior
- Re-run `npx tsc --noEmit` to confirm types are clean
- For UI changes: re-screenshot the final state and re-interpret via `interpret-screenshot-with-gemini` to confirm visual correctness
- Commit the cleanup (one final commit is fine if small) and push to the same PR
- **Verify CI stays green on the cleanup commit too**
- Reply on the PR thread describing what cleanup landed in the last commit
```

---

Note: if the worker needs /login first (fresh VM after recreation), remind the user to SSH in as the claude user and run `/login` before starting workers.
