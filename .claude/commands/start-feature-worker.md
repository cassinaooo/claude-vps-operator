Start a named worker for a feature task and print the standard prompt to paste into the session.

Usage: /start-feature-worker <worker-name> <repo-url> <one-line feature description>

Steps:

1. Run the worker:
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/start-worker.sh <worker-name> <repo-url>
```

2. Tell the user to connect to the **<worker-name>** session in claude.ai/code and paste the following prompt (fill in FEATURE and BRANCH from the arguments):

---

```
**Branch:** `feature/<BRANCH>`
**Task:** <FEATURE>

## Step 0 — Branch
Create branch `feature/<BRANCH>` from `main` and verify you're on it before doing anything else.

## Step 1 — Understand current behavior
Use the `adhoc-ui-screenshot` or `screenshot` skill to capture the current state. Pass the screenshot to `interpret-screenshot-with-gemini` and report back with:
- Your understanding of the current behavior
- Your implementation plan
- Any meaningful options (present them and wait for confirmation before proceeding)

## Step 2 — Write failing tests (TDD)
Write Vitest tests (API/unit) and/or Playwright tests (UI) that assert the desired behavior. Run them and confirm they **fail**. Do not invoke Gemini or read screenshots into context during automated test runs.

## Step 3 — Implement
Implement the feature. Run the tests after each meaningful change. **Commit after each logical step** — don't accumulate everything into one commit.

## Step 4 — Ship
Once all tests pass, push the branch and open a PR with a clear description of what changed and why.
```

---

Note: if the worker needs /login first (fresh VM after recreation), remind the user to SSH in as the claude user and run `/login` before starting workers.
