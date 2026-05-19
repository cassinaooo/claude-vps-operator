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

Check that these are non-empty in the current environment:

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
gcloud storage rm gs://vps-transfer-area/check-env-test.txt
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

## 8. Worker services

```bash
pgrep -af "claude remote-control"
```

Expected: at least one process running `claude remote-control`.

## 9. Project memory

```bash
ls ~/.claude/projects/
```

Expected: directories present for each active project (e.g. `-home-claude-projects-reader-app`).
Report which projects have memory and which are missing.

## 10. Permissions

```bash
python3 -c "
import json
s = json.load(open('/home/claude/.claude/settings.json'))
p = s.get('permissions', {})
print('Allow entries:', len(p.get('allow', [])))
print('Deny entries:', len(p.get('deny', [])))
print('Deny list:')
for d in p.get('deny', []): print(' ', d)
"
```

Expected: allow list has 90+ entries; deny list contains the destructive-op guards
(`git push --force`, `gcloud storage rm`, `gcloud iam`, etc.).
Flag any unexpected entries in either list.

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
| Worker services | PASS/FAIL | ... |
| Project memory | PASS/FAIL | ... |
| Permissions | PASS/FAIL | ... |
| **Overall** | **PASS/FAIL** | |
