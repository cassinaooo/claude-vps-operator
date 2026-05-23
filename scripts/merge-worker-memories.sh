#!/usr/bin/env bash
# Merge all reader-app worker memories into the canonical project memory.
# Run on the VM before backup so consolidated knowledge survives recreates.
# New workers get a copy of the canonical memory on start (start-worker.sh).
#
# Uses claude -p for intelligent deduplication: same-named files get the
# more complete version; new files are added; MEMORY.md index is updated.
set -euo pipefail

CANONICAL="$HOME/.claude/projects/-home-claude-projects-reader-app/memory"
mkdir -p "$CANONICAL"

# Collect worker memory dirs (everything reader-* except the canonical)
WORKER_DIRS=()
for d in "$HOME/.claude/projects/-home-claude-projects-reader-"*/memory; do
  [[ "$d" == "$CANONICAL" ]] && continue
  [[ -d "$d" ]] && WORKER_DIRS+=("$d")
done

if [[ ${#WORKER_DIRS[@]} -eq 0 ]]; then
  echo "No worker memories to merge — nothing to do."
  exit 0
fi

echo ">>> Merging ${#WORKER_DIRS[@]} worker memory dir(s) into canonical..."

# Build a readable list of all source files for the prompt
FILE_LIST=""
for d in "${WORKER_DIRS[@]}"; do
  for f in "$d"/*.md; do
    [[ -f "$f" ]] || continue
    FILE_LIST="$FILE_LIST\n$f"
  done
done

if [[ -z "$FILE_LIST" ]]; then
  echo "Worker memory dirs exist but contain no .md files — nothing to merge."
  exit 0
fi

bash -l -c "claude -p --permission-mode bypassPermissions '
You are consolidating project memory files from multiple worker clones of the
same repository into a single canonical memory directory.

Canonical memory dir: $CANONICAL

Worker memory files to merge (read each one):
$(echo -e "$FILE_LIST")

For each worker file:
1. If a file with the same name does not exist in the canonical dir, copy it there.
2. If a file with the same name already exists, keep whichever version has more
   content or is more specific. You may merge complementary information from both.
3. After all files are processed, rewrite $CANONICAL/MEMORY.md so it accurately
   indexes every .md file now in the canonical dir (one bullet per file:
   \"- [Title](filename.md) — one-line hook\").

Report what was added, updated, or skipped.
' --output-format text 2>&1" || {
  echo "WARN: claude merge failed — falling back to simple copy (newer file wins)"
  for d in "${WORKER_DIRS[@]}"; do
    for f in "$d"/*.md; do
      [[ -f "$f" ]] || continue
      fname=$(basename "$f")
      dest="$CANONICAL/$fname"
      if [[ ! -f "$dest" ]] || [[ "$f" -nt "$dest" ]]; then
        cp "$f" "$dest"
        echo "  copied: $fname from $(basename "$(dirname "$d")")"
      fi
    done
  done
}

echo ">>> Memory merge complete."
