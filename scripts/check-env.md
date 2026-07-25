# Environment Health Check

Run each check below and report PASS/FAIL/SKIP based on its output.
Each check is a single pre-installed script — invoke it exactly as shown,
do NOT inline or unwrap the script content. Run nothing else.

After all checks, write a fenced code block with one line per check:
`[PASS/FAIL/SKIP] <name> — <notes>`
Then a one-paragraph summary.

## 1. CLI tools
```bash
bash ~/.check-env/check-1.sh
```
Expected: all 9 tools print a version string.

## 2. Authentication
```bash
bash ~/.check-env/check-2.sh
```
Expected: gh shows account; gcloud prints a token.

## 3. CLI token env vars
```bash
bash ~/.check-env/check-3.sh
```
Expected: GH_TOKEN, VERCEL_TOKEN, SUPABASE_ACCESS_TOKEN each print `set`.

## 4. Docker (rootless)
```bash
bash ~/.check-env/check-4.sh
```
Expected: docker ps exits 0; hello-world greeting printed.

## 5. GitHub SSH
```bash
bash ~/.check-env/check-5.sh
```
Expected: "Hi <username>! You've successfully authenticated..."

## 6. GCS transfer bucket
```bash
bash ~/.check-env/check-6.sh
```
Expected: signed URL returns HTTP 200; object removed.

## 7. Gemini API
```bash
bash ~/.check-env/check-7.sh
```
Expected: prints `pong`.

## 8. Playwright infrastructure
```bash
bash ~/.check-env/check-8.sh
```
Expected: 5 OS packages installed; playwright version printed.

## 9. Project memory
```bash
bash ~/.check-env/check-9.sh
```
Expected: directories present for each active project.

## 10. Permissions
```bash
bash ~/.check-env/check-10.sh
```
Expected: deny >= 20, critical deny rules present, all worker units pass --permission-mode bypassPermissions. (No allow list — workers run under bypass; the deny list is the enforcement layer.)

## 11. Worker skill integrity
```bash
bash ~/.check-env/check-11.sh
```
Expected: PASS for all skill checks, or SKIP if no workers cloned.

## 12. Memory propagation
```bash
bash ~/.check-env/check-12.sh
```
Expected: PASS for every worker memory symlink resolving into its clone's .claude/memory (in-repo memory), or SKIP if no clones yet.

## 13. Deny enforcement under bypassPermissions
```bash
bash ~/.check-env/check-13.sh
```
Expected: PASS — canary command is blocked even with bypassPermissions active.
