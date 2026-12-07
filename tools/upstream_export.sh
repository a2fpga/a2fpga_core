#!/usr/bin/env bash
# Stage a tree for the public upstream (a2fpga/a2fpga_core) with UPSTREAM_EXCLUDE.txt
# applied, then gate it: no '/Users/' path may remain in the documentation and every
# relative markdown link must resolve. Prints the removed-file list for review.
#
# Usage:
#   tools/upstream_export.sh                 # dry run from HEAD: build, gate, report, clean up
#   tools/upstream_export.sh --rev <commit>  # export a different commit (e.g. the squash commit)
#   tools/upstream_export.sh --keep          # keep the export worktree and commit it on an
#                                            # orphan branch (upstream-export) for review/push
#   tools/upstream_export.sh --onto <ref>    # commit the filtered tree as ONE commit whose
#                                            # parent is <ref> (e.g. upstream/main) on branch
#                                            # 'upstream-export', so it can be opened as a PR
#   tools/upstream_export.sh --branch <name> # branch name for --keep / --onto
#   tools/upstream_export.sh --message-file <f>  # commit message for --onto
#   tools/upstream_export.sh --lenient       # do not fail on '/Users/' outside the docs
#
# Nothing is pushed. With --onto (or --keep) the filtered tree is committed on branch
# 'upstream-export'; push it yourself after review:
#   git push origin upstream-export:<pr-branch>
set -euo pipefail

REV=HEAD
KEEP=0
STRICT=1
ONTO=
BRANCH=upstream-export
MSGFILE=
while [ $# -gt 0 ]; do
  case "$1" in
    --rev) REV="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --strict) STRICT=1; shift ;;
    --lenient) STRICT=0; shift ;;
    --onto) ONTO="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --message-file) MSGFILE="$2"; shift 2 ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

REPO=$(git rev-parse --show-toplevel)
MANIFEST="$REPO/UPSTREAM_EXCLUDE.txt"
CHECKER="$REPO/tools/check_doc_links.py"
[ -f "$MANIFEST" ] || { echo "missing $MANIFEST" >&2; exit 2; }
[ -f "$CHECKER" ] || { echo "missing $CHECKER" >&2; exit 2; }

SHA=$(git rev-parse --verify "$REV^{commit}")
EXPORT=$(mktemp -d "${TMPDIR:-/tmp}/upstream-export.XXXXXX")
rmdir "$EXPORT"   # git worktree add wants to create it

cleanup() {
  if [ "$KEEP" -eq 0 ] && [ -d "$EXPORT" ]; then
    git -C "$REPO" worktree remove --force "$EXPORT" >/dev/null 2>&1 || rm -rf "$EXPORT"
    git -C "$REPO" worktree prune >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "export: $SHA -> $EXPORT"
git -C "$REPO" worktree add --quiet --detach "$EXPORT" "$SHA"

# --- apply the manifest -------------------------------------------------------
# Each non-comment line is a pathspec with :(glob) semantics; a trailing slash
# means the whole directory. Patterns that match nothing are fine.
REMOVED=$(mktemp "${TMPDIR:-/tmp}/upstream-export-removed.XXXXXX")
: > "$REMOVED"
while IFS= read -r line; do
  line="${line%%#*}"; line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  [ -z "$line" ] && continue
  case "$line" in */) line="${line}**" ;; esac
  git -C "$EXPORT" ls-files -z -- ":(glob)$line" | tr '\0' '\n' >> "$REMOVED" || true
done < "$MANIFEST"
sort -u -o "$REMOVED" "$REMOVED"

if [ -s "$REMOVED" ]; then
  # Remove from the index and from the worktree so the gates see what upstream would.
  tr '\n' '\0' < "$REMOVED" | xargs -0 git -C "$EXPORT" rm -r -q --cached --
  while IFS= read -r f; do rm -rf "$EXPORT/$f"; done < "$REMOVED"
  # Drop directories the removals emptied.
  find "$EXPORT" -mindepth 1 -type d -empty -not -path "$EXPORT/.git*" -delete 2>/dev/null || true
fi

# --- markdown that pointed at what was removed ----------------------------------
# 1. A block between <!-- fork-only --> and <!-- /fork-only --> is dropped (use it for a
#    README's index of fork-only documents).
# 2. Any remaining relative link whose target was removed by the manifest is reduced to
#    its text, and listed, so the published page has no dead links.
REMOVED="$REMOVED" python3 - "$EXPORT" <<'PY'
import os, re, subprocess, sys
root = sys.argv[1]
removed = set(open(os.environ["REMOVED"]).read().split("\n")) - {""}
removed_dirs = {os.path.dirname(p) for p in removed}
md = subprocess.check_output(["git", "-C", root, "ls-files", "-z", "--", "*.md"]).decode().split("\0")
block = re.compile(r"[ \t]*<!-- fork-only -->.*?<!-- /fork-only -->[ \t]*\n?", re.S)
link = re.compile(r"\[([^\]\n]+)\]\(([^)\s#]+)(#[^)\s]*)?\)")
changed, delinked = [], []
for f in filter(None, md):
    p = os.path.join(root, f)
    try:
        src = open(p, encoding="utf-8").read()
    except (OSError, UnicodeDecodeError):
        continue
    out = block.sub("", src)
    def fix(m, f=f):
        t = m.group(2)
        if re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:", t) or t.startswith("/"):
            return m.group(0)
        tgt = os.path.normpath(os.path.join(os.path.dirname(f), t))
        if tgt in removed or tgt in removed_dirs or any(r.startswith(tgt.rstrip("/") + "/") for r in removed):
            if not os.path.exists(os.path.join(root, tgt)):
                delinked.append(f"{f}: {t}")
                return m.group(1)
        return m.group(0)
    out = link.sub(fix, out)
    if out != src:
        open(p, "w", encoding="utf-8").write(out)
        changed.append(f)
if changed:
    subprocess.check_call(["git", "-C", root, "add", "--"] + changed)
print(f"\nfork-only blocks dropped / links to excluded files reduced to text: {len(changed)} files, {len(delinked)} links")
for d in delinked:
    print("  ~ " + d)
PY

echo
echo "removed by UPSTREAM_EXCLUDE.txt ($(wc -l < "$REMOVED" | tr -d ' ') files):"
sed 's/^/  - /' "$REMOVED"
echo

# --- gates --------------------------------------------------------------------
FAIL=0

echo "gate 1: '/Users/' in the staged documentation"
DOC_HITS=$(git -C "$EXPORT" grep -n '/Users/' -- '*.md' '*.txt' ':!*/impl/*' ':!impl/*' || true)
if [ -n "$DOC_HITS" ]; then
  echo "$DOC_HITS" | sed 's/^/  FAIL /'
  FAIL=1
else
  echo "  clean"
fi
OTHER_HITS=$(git -C "$EXPORT" grep -ln '/Users/' -- ':!*.md' ':!*.txt' ':!*.fs' ':!*/impl/*' ':!impl/*' ':!*.pyc' ':!tools/upstream_export.sh' || true)
if [ -n "$OTHER_HITS" ]; then
  if [ "$STRICT" -eq 1 ]; then
    echo "  FAIL (--strict): '/Users/' outside the documentation:"; FAIL=1
  else
    echo "  warning: '/Users/' outside the documentation (--lenient, not gated):"
  fi
  echo "$OTHER_HITS" | sed 's/^/    /'
fi
IMPL_HITS=$( (git -C "$EXPORT" grep -l '/Users/' -- '*/impl/*' || true) | wc -l | tr -d ' ')
[ "$IMPL_HITS" != "0" ] && echo "  note: $IMPL_HITS tracked build reports under impl/ carry the builder's absolute paths (vendor output, not gated)"

echo
echo "gate 2: markdown links in the staged tree"
if python3 "$CHECKER" --root "$EXPORT" --quiet; then
  :
else
  FAIL=1
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "EXPORT GATES FAILED - fix the findings above before exporting."
  KEEP=0
  exit 1
fi
echo "export gates passed."

if [ -n "$ONTO" ]; then
  # One commit carrying the filtered tree, parented on $ONTO: a PR against upstream
  # then shows exactly the difference between upstream and the filtered fork.
  PARENT=$(git -C "$REPO" rev-parse --verify "$ONTO^{commit}")
  if ! git -C "$REPO" merge-base --is-ancestor "$PARENT" "$SHA"; then
    echo "$ONTO is not an ancestor of $SHA: merge it into the fork first, or the export would revert it." >&2
    exit 1
  fi
  TREE=$(git -C "$EXPORT" write-tree)
  if [ -n "$MSGFILE" ]; then
    COMMIT=$(git -C "$REPO" commit-tree "$TREE" -p "$PARENT" -F "$MSGFILE")
  else
    COMMIT=$(git -C "$REPO" commit-tree "$TREE" -p "$PARENT" -m "Upstream export of $SHA (UPSTREAM_EXCLUDE.txt applied)")
  fi
  git -C "$REPO" branch -f "$BRANCH" "$COMMIT"
  echo "branch '$BRANCH' -> $(git -C "$REPO" rev-parse --short "$COMMIT") (parent $ONTO $(git -C "$REPO" rev-parse --short "$PARENT"))."
  git -C "$REPO" diff --shortstat "$PARENT" "$COMMIT"
elif [ "$KEEP" -eq 1 ]; then
  git -C "$EXPORT" checkout --quiet --orphan "$BRANCH"
  git -C "$EXPORT" commit --quiet -m "Upstream export of $SHA (UPSTREAM_EXCLUDE.txt applied)"
  echo "export worktree kept at $EXPORT on orphan branch '$BRANCH' ($(git -C "$EXPORT" rev-parse --short HEAD))."
  echo "review it, then push it yourself; remove with: git worktree remove --force $EXPORT"
else
  echo "dry run: export worktree removed. Re-run with --keep to retain it."
fi
rm -f "$REMOVED"
