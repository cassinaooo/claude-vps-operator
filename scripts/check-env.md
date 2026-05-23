# Environment Health Check

Run each check below and report **PASS** or **FAIL** with relevant output.
Give an overall verdict at the end. Fix nothing — report only.

## 1. CLI tools

```bash
claude --version
vercel --version
supabase --version
gh --version
gcloud --version
docker version --format '{{.Server.Version}}'
node --version
git --version
jq --version
```

Expected: all print a version string without error.

## 2. Authentication

```bash
gh auth status
gcloud auth print-access-token
```

Expected: gh shows an authenticated account; gcloud prints a token (not an error).

## 3. CLI token environment variables

```bash
echo "GH_TOKEN=${GH_TOKEN:+set}"
echo "VERCEL_TOKEN=${VERCEL_TOKEN:+set}"
echo "SUPABASE_ACCESS_TOKEN=${SUPABASE_ACCESS_TOKEN:+set}"
```

Expected: each prints `set`, not empty.

## 4. Docker (rootless)

```bash
docker ps
docker run --rm hello-world 2>&1 | grep "Hello from Docker"
```

Expected: `docker ps` exits 0; hello-world prints the greeting.

## 5. GitHub SSH

```bash
ssh -T git@github.com 2>&1 || true
```

Expected: `Hi <username>! You've successfully authenticated...`

## 6. GCS transfer bucket

```bash
SA="claude-vps@$(gcloud config get-value project 2>/dev/null).iam.gserviceaccount.com"
echo "check-env-$(date +%s)" | gcloud storage cp - gs://vps-transfer-area/check-env-test.txt
URL=$(gcloud storage sign-url gs://vps-transfer-area/check-env-test.txt \
  --duration=5m --region=us-central1 \
  --impersonate-service-account="$SA" \
  --format="value(signed_url)" 2>/dev/null)
curl -s -o /dev/null -w "%{http_code}" "$URL"
gsutil rm gs://vps-transfer-area/check-env-test.txt
```

Expected: signed URL returns HTTP 200; object cleaned up.

## 7. Gemini API

```bash
TOKEN=$(gcloud auth print-access-token)
PROJECT=$(gcloud config get-value project 2>/dev/null)
curl -sf -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  "https://us-central1-aiplatform.googleapis.com/v1/projects/${PROJECT}/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent" \
  -d '{"contents":[{"role":"user","parts":[{"text":"Reply with the single word pong"}]}]}' \
  | jq -r '.candidates[0].content.parts[0].text'
```

Expected: prints `pong`.

## 8. gcloud IAP tunnel (numpy)

```bash
/snap/google-cloud-cli/current/platform/bundledpythonunix/bin/python3 \
  -c "import numpy; print(numpy.__version__)" 2>&1
```

Expected: prints a version string. If numpy is missing, every gcloud IAP SSH
call emits a bandwidth warning to stderr that pollutes command output.

## 9. Playwright infrastructure

```bash
# OS libraries pre-installed by bootstrap
dpkg -l libatk1.0-0 libatk-bridge2.0-0 libcups2 libxkbcommon0 libgbm1 2>/dev/null \
  | awk '/^ii/{print $2, "installed"}' | sort
# Global playwright binary
playwright --version 2>/dev/null || echo "WARN: playwright not in PATH"
```

Expected: all 5 OS packages show installed; playwright binary responds with a version.

## 10. Project memory

```bash
ls ~/.claude/projects/
```

Expected: directories present for each active project.
Report which have memory and which are missing.

## 11. Permissions

```bash
python3 -c "
import json
s = json.load(open('/home/claude/.claude/settings.json'))
p = s.get('permissions', {})
allow = p.get('allow', [])
deny  = p.get('deny',  [])
print('Allow entries:', len(allow))
print('Deny entries:', len(deny))
checks = [
    ('Skill(*) in allow',               'Skill(*)' in allow),
    ('Bash(sleep:*) in allow',          'Bash(sleep:*)' in allow),
    ('Bash(timeout:*) in allow',        'Bash(timeout:*)' in allow),
    ('Bash(.claude/skills:*) in allow', 'Bash(.claude/skills:*)' in allow),
    ('Bash(DISABLE_AUTH=*) in allow',   'Bash(DISABLE_AUTH=*)' in allow),
    ('Bash(NODE_ENV=*) in allow',       'Bash(NODE_ENV=*)' in allow),
    ('vercel deploy denied',            'Bash(vercel deploy:*)' in deny),
    ('vercel --prod denied',            'Bash(vercel --prod:*)' in deny),
    ('vercel promote denied',           'Bash(vercel promote:*)' in deny),
    ('git push origin main denied',     'Bash(git push origin main:*)' in deny),
    ('npm install NOT denied',          'Bash(npm install:*)' not in deny),
]
for name, ok in checks:
    print(('  PASS' if ok else '  FAIL') + ': ' + name)
"
```

Expected: allow ≥ 120, deny ≥ 20, all 11 spot-checks pass.

## 12. Worker skill integrity

Checks that isolation logic is present in any cloned worker projects.
Reports SKIP if no workers are cloned yet — that is not a failure.

```bash
WORKER=$(find ~/projects -maxdepth 1 -type d -name 'reader-*' 2>/dev/null | head -1)
if [[ -z "$WORKER" ]]; then
  echo "SKIP: no worker projects cloned yet"
else
  echo "Checking skills in: $WORKER"
  RWL="$WORKER/.claude/skills/run-with-logs/scripts/run-with-logs.sh"
  SS="$WORKER/.claude/skills/start-supabase/scripts/start-supabase.sh"

  grep -q 'python3' "$RWL" 2>/dev/null \
    && echo "PASS: run-with-logs uses python3 random port" \
    || echo "FAIL: run-with-logs missing random-port logic"

  grep -q 'PID_FILE' "$RWL" 2>/dev/null \
    && echo "PASS: run-with-logs uses project-scoped PID file" \
    || echo "FAIL: run-with-logs may use global pkill"

  test -f "$SS" \
    && echo "PASS: start-supabase skill present" \
    || echo "FAIL: start-supabase skill missing (merge PR #17)"

  grep -q 'md5' "$SS" 2>/dev/null \
    && echo "PASS: start-supabase uses hash-based port isolation" \
    || echo "FAIL: start-supabase missing hash isolation"

  grep -q 'assume-unchanged' "$SS" 2>/dev/null \
    && echo "PASS: start-supabase marks config.toml assume-unchanged" \
    || echo "FAIL: start-supabase may leave config.toml dirty"
fi
```

## 13. Memory propagation

Verifies that canonical project memory has content (merge + backup + restore
worked) and that any running worker dirs were seeded from it.
Reports SKIP if this is a genuinely fresh VM with no prior state — not a failure.

```bash
CANONICAL=~/.claude/projects/-home-claude-projects-reader-app/memory
CANONICAL_COUNT=$(ls "$CANONICAL"/*.md 2>/dev/null | wc -l)
PROJECT_ID=$(curl -sf -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)
BACKUP_EXISTS=$(gcloud storage ls "gs://${PROJECT_ID}-vps-backups/vm-state-latest.tar.gz" \
  2>/dev/null && echo yes || echo no)

if [[ $CANONICAL_COUNT -eq 0 ]]; then
  if [[ "$BACKUP_EXISTS" == "no" ]]; then
    echo "SKIP: no GCS backup exists yet — this is the first ever boot"
  else
    echo "FAIL: GCS backup exists but canonical memory is empty — restore did not work"
  fi
else
  echo "PASS: canonical memory has $CANONICAL_COUNT files (survived destroy)"
  ls "$CANONICAL"/*.md 2>/dev/null | xargs -I{} basename {}

  # Check seeding only for workers with a live project clone (skip orphaned entries)
  UNSEEDED=0
  for d in ~/.claude/projects/-home-claude-projects-reader-*/memory; do
    [[ "$d" == "$CANONICAL" ]] && continue
    [[ -d "$d" ]] || continue
    worker=$(basename "$(dirname "$d")" | sed 's/-home-claude-projects-//')
    [[ -d ~/projects/"$worker" ]] || { echo "SKIP: $worker has no live clone (orphaned entry)"; continue; }
    count=$(ls "$d"/*.md 2>/dev/null | wc -l)
    if [[ $count -ge $CANONICAL_COUNT ]]; then
      echo "PASS: $worker seeded ($count files)"
    else
      echo "FAIL: $worker has only $count/$CANONICAL_COUNT canonical files — seeding did not work"
      UNSEEDED=$((UNSEEDED + 1))
    fi
  done
  [[ $UNSEEDED -eq 0 ]] && echo "PASS: all live worker memory dirs properly seeded"
fi
```

---

Report format:

| Check | Result | Notes |
|---|---|---|
| CLI tools | PASS/FAIL | ... |
| Authentication | PASS/FAIL | ... |
| Token env vars | PASS/FAIL | ... |
| Docker | PASS/FAIL | ... |
| GitHub SSH | PASS/FAIL | ... |
| GCS transfer | PASS/FAIL | ... |
| Gemini API | PASS/FAIL | ... |
| gcloud IAP numpy | PASS/FAIL | ... |
| Playwright infra | PASS/FAIL | ... |
| Project memory | PASS/FAIL | ... |
| Permissions | PASS/FAIL | ... |
| Worker skill integrity | PASS/FAIL/SKIP | ... |
| Memory propagation | PASS/FAIL/SKIP | ... |
| **Overall** | **PASS/FAIL** | |
