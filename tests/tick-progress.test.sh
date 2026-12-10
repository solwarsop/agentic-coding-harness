#!/usr/bin/env bash
set -eo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export TMPDIR="$tmp"
export HOME="/var/empty"

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/scripts/tick-progress.sh"

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# Mock gh
export PATH="$tmp:$PATH"
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
set -eo pipefail

if [ "$1" = "api" ]; then
  shift
  method="GET"
  paginate=false
  jq_filter=""
  input_file=""
  endpoint=""
  
  jq_args=()
  
  while [ $# -gt 0 ]; do
  case "$1" in
    --method) method="$2"; shift 2 ;;
    --paginate) paginate=true; shift ;;
    --jq) jq_filter="$2"; shift 2 ;;
    --arg) jq_args+=("--arg" "$2" "$3"); shift 3 ;;
    -F) input_file="${2#body=@}"; shift 2 ;;
    repos/*) endpoint="$1"; shift ;;
    *) echo "Unknown arg $1" >&2; exit 1 ;;
  esac
  done
  
  if [ "$method" = "GET" ] && [[ "$endpoint" == repos/*/issues/155/comments ]]; then
    if [ "$FAIL_GH_GET" = "1" ]; then
      echo "simulated error" >&2
      exit 1
    fi
    if [ "$paginate" = true ]; then
      cat "$TMPDIR/gh_comments_page1.json"
      cat "$TMPDIR/gh_comments_page2.json"
    else
      cat "$TMPDIR/gh_comments_page1.json"
    fi | (if [ -n "$jq_filter" ]; then jq -r "${jq_args[@]}" "$jq_filter"; else cat; fi)
    exit 0
  fi
  
  if [ "$method" = "POST" ] && [[ "$endpoint" == repos/*/issues/155/comments ]]; then
    if [ -n "$jq_filter" ]; then echo '{"id": 999}' | jq -r "${jq_args[@]}" "$jq_filter"; else echo '{"id": 999}'; fi
    exit 0
  fi
  
  if [ "$method" = "PATCH" ] && [[ "$endpoint" == repos/*/issues/comments/* ]]; then
    if [ -n "$jq_filter" ]; then echo '{}' | jq -r "${jq_args[@]}" "$jq_filter"; else echo '{}'; fi
    exit 0
  fi
  
  if [ "$method" = "GET" ] && [[ "$endpoint" == repos/*/issues/comments/888 ]]; then
    if [ -n "$jq_filter" ]; then printf '{"body": "**🤖 Agent — Progress**\\n- [ ] Implement\\n  - [ ] 1. test\\n"}\n' | jq -r "${jq_args[@]}" "$jq_filter"; else printf '{"body": "**🤖 Agent — Progress**\\n- [ ] Implement\\n  - [ ] 1. test\\n"}\n'; fi
    exit 0
  fi
fi
echo "Mock not implemented: $@" >&2
exit 1
EOF
chmod +x "$tmp/gh"

# Create fake comments DB
cat >"$tmp/gh_comments_page1.json" <<'EOF'
[
  {"id": 111, "body": "**🤖 Agent — Plan**\nstuff"},
  {"id": 222, "body": "**🤖 Agent — Progress**\nold progress"}
]
EOF
cat >"$tmp/gh_comments_page2.json" <<'EOF'
[
  {"id": 333, "body": "**🤖 Agent — Progress (Follow-up round 1)**\nround 1"},
  {"id": 444, "body": "**🤖 Agent — Progress**\nnewer progress"}
]
EOF

echo "**🤖 Agent — Progress**" > "$tmp/prog_basic.md"
echo "**🤖 Agent — Progress (Follow-up round 1)**" > "$tmp/prog_r1.md"
echo "**🤖 Agent — Progress (Follow-up round 2)**" > "$tmp/prog_r2.md"
echo "**🤖 Agent — Plan**" > "$tmp/plan.md"
echo "**🤖 Agent — Progress**
  - [ ] 1. test
  - [ ] 2. test2" > "$tmp/to_tick.md"

# Test 1: POST new comment when no matching signature
out=$("$script" --upsert owner/repo 155 "$tmp/prog_r2.md")
if [ "$out" = "999" ]; then ok "upsert POSTs when no match"; else bad "upsert POST failed, got: $out"; fi

# Test 2: PATCH existing comment when exact matching signature
out=$("$script" --upsert owner/repo 155 "$tmp/prog_basic.md")
if [ "$out" = "444" ]; then ok "upsert PATCHes last match (id 444)"; else bad "upsert PATCH failed, got: $out"; fi

# Test 3: PATCH existing round 1 comment
out=$("$script" --upsert owner/repo 155 "$tmp/prog_r1.md")
if [ "$out" = "333" ]; then ok "upsert PATCHes round 1 match (id 333)"; else bad "upsert PATCH failed, got: $out"; fi

# Test 4: Rejects non-Progress body files
set +e
out=$("$script" --upsert owner/repo 155 "$tmp/plan.md" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 2 ] && [[ "$out" == *"must start with"* ]]; then ok "upsert rejects non-progress body"; else bad "upsert non-progress failed"; fi

# Test 5: Existing tick modes work
out=$("$script" owner/repo 888 1)
if [[ "$out" == "ticked step 1" ]]; then ok "tick existing step 1"; else bad "tick existing failed, got $out"; fi

# Test 6: Fails when gh GET errors out
set +e
FAIL_GH_GET=1 "$script" --upsert owner/repo 155 "$tmp/prog_basic.md" >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ]; then ok "upsert GET failure propagates non-zero exit ($rc)"; else bad "upsert GET failure swallowed!"; fi

cat > "$tmp/prog_heading.md" <<'EOF'
**🤖 Agent — Progress**
### [ ] Implement
EOF

cat > "$tmp/prog_heading2.md" <<'EOF'
**🤖 Agent — Progress**
### [x] Implement
EOF

# Test 7: Rejects heading checkboxes on upsert
set +e
out=$("$script" --upsert owner/repo 155 "$tmp/prog_heading.md" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 2 ] && [[ "$out" == *"must be list items (- [ ]), not headings (### [ ])"* ]]; then ok "upsert rejects heading checkboxes"; else bad "upsert did not reject heading checkboxes correctly (rc=$rc, out=$out)"; fi

# Test 8: Rejects heading checkboxes on set-body
set +e
out=$("$script" --set-body owner/repo 888 "$tmp/prog_heading2.md" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 2 ] && [[ "$out" == *"must be list items (- [ ]), not headings (### [ ])"* ]]; then ok "set-body rejects heading checkboxes"; else bad "set-body did not reject heading checkboxes correctly (rc=$rc, out=$out)"; fi

exit "$fail"
