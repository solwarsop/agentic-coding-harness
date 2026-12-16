#!/usr/bin/env bash
# PreToolUse hook: enforces agent role and worktree coordinator boundaries
# declared in generated hooks/boundaries.json.
set -euo pipefail

hook_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
boundaries_file="${BOUNDARIES_JSON:-$hook_dir/boundaries.json}"

if [[ ! -f "$boundaries_file" ]]; then
  echo "enforce-agent-boundaries: missing $boundaries_file" >&2
  exit 2
fi

input="$(cat)"

deny() {
  echo "$1" >&2
  exit 2
}

allow() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"%s"}}\n' "$1"
  exit 0
}

progress_deny=$(python3 -c '
import sys, json, re, os, shlex

try:
    payload = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)

tool = payload.get("tool_name")
if tool not in ("Bash", "shell"):
    sys.exit(0)

cmd = payload.get("tool_input", {}).get("command", "")
if not cmd or "gh" not in cmd or "comment" not in cmd:
    sys.exit(0)

cwd = payload.get("cwd", os.getcwd())

def unquote(s):
    if s.startswith("$'") and s.endswith("'"):
        s = s[2:-1]
        s = s.replace("\\n", "\n").replace("\\t", "\t").replace("\\r", "\r")
        return s
    return s

segments = re.split(r"(?:&&|\|\||;|\||\n|\(|\))", cmd)
for seg in segments:
    seg = seg.strip()
    if not seg:
        continue
        
    try:
        lex = shlex.shlex(seg, posix=True)
        lex.whitespace_split = True
        lex.escape = ""
        tokens = list(lex)
    except Exception:
        try:
            tokens = shlex.split(seg)
        except Exception:
            continue
            
    if "gh" not in tokens or "comment" not in tokens:
        continue
        
    try:
        gh_idx = tokens.index("gh")
        comment_idx = tokens.index("comment")
        if comment_idx <= gh_idx:
            continue
        if "pr" not in tokens[gh_idx:comment_idx] and "issue" not in tokens[gh_idx:comment_idx]:
            continue
    except ValueError:
        continue

    def extract_arg(flags):
        for i, tok in enumerate(tokens):
            for flag in flags:
                if tok == flag and i + 1 < len(tokens):
                    return tokens[i+1]
                if tok.startswith(flag + "="):
                    return tok[len(flag)+1:]
                if flag in ("-F", "-b") and tok.startswith(flag) and len(tok) > 2 and tok[2] != "=":
                    return tok[2:]
        return None

    body_text = extract_arg(["--body", "-b"])
    body_file = extract_arg(["--body-file", "-F"])
    
    content = ""
    if body_text is not None:
        content = unquote(body_text)
    elif body_file is not None and body_file != "-":
        abs_path = os.path.abspath(os.path.join(cwd, unquote(body_file)))
        if os.path.exists(abs_path):
            try:
                with open(abs_path, "r", encoding="utf-8") as f:
                    content = f.read()
            except Exception:
                pass
                
    if content:
        for line in content.splitlines():
            line = line.strip()
            if line:
                if line.startswith("**🤖 Agent — Progress") or line.startswith("**🤖 Claude — Progress"):
                    print("Please use tick-progress.sh --upsert <owner/repo> <pr> <file> (or .opencode/scripts/tick-progress.sh --upsert from project root) to create or update Progress PR comments instead of gh pr comment / gh issue comment.")
                    sys.exit(0)
                break
                
    if "**🤖 Agent — Progress" in cmd or "**🤖 Claude — Progress" in cmd:
        print("Please use tick-progress.sh --upsert <owner/repo> <pr> <file> (or .opencode/scripts/tick-progress.sh --upsert from project root) to create or update Progress PR comments instead of gh pr comment / gh issue comment.")
        sys.exit(0)
sys.exit(0)
' <<<"$input")

if [ -n "$progress_deny" ]; then
  deny "$progress_deny"
fi

# Evaluate payload against boundaries.json using jq (single source of truth).
decision="$(
  jq -r --slurpfile cfg "$boundaries_file" --arg tmpdir "${TMPDIR:-}" --arg home "${HOME:-}" '
    ($cfg[0]) as $b
    | (.tool_name // "") as $tool
    | (.agent_type // "") as $agent
    | (.agent_id // "") as $agent_id
    | (.cwd // "") as $cwd
    | (.tool_input.file_path // .tool_input.notebook_path // .tool_input.path // "") as $raw_path
    | (.tool_input.command // "") as $cmd

    | def clean_path($p):
        if $p == "" then ""
        else
          ($p | gsub("\\\\"; "/")) as $s
          | ($s | startswith("/")) as $abs
          | (reduce ($s | split("/")[]) as $seg ([];
              if $seg == "" or $seg == "." then .
              elif $seg == ".." then (if length > 0 and .[-1] != ".." then .[:-1] else (if $abs then . else . + [".."] end) end)
              else . + [$seg]
              end
            )) as $parts
          | (if $abs then "/" + ($parts | join("/")) else ($parts | join("/")) end)
        end;

    def resolve_abs($p; $base):
      if $p == "" then ""
      elif ($p | startswith("/")) then clean_path($p)
      elif $base != "" then clean_path($base + "/" + $p)
      else clean_path($p)
      end;

    (clean_path($cwd) | sub("/+$"; "")) as $norm_cwd
    | (resolve_abs($raw_path; $norm_cwd)) as $abs_path
    | (clean_path($tmpdir) | sub("/+$"; "")) as $norm_tmp
    | (clean_path($home) | sub("/+$"; "")) as $norm_home
    | (
        ($abs_path != "") and (
          ([$b.path_classes.scratch.prefixes[] as $pre | select($abs_path | startswith($pre))] | length > 0)
          or (
            ($b.path_classes.scratch.include_tmpdir == true)
            and ($norm_tmp != "")
            and (($norm_home == "") or (($norm_home + "/") | startswith($norm_tmp + "/") | not))
            and (
              ($abs_path | startswith($norm_tmp + "/"))
              or ($abs_path | startswith("/private" + $norm_tmp + "/"))
              or (($norm_tmp | startswith("/private/")) and ($abs_path | startswith(($norm_tmp | sub("^/private"; "")) + "/")))
            )
          )
        )
      ) as $is_scratch
    | (
        ($abs_path != "")
        and ($norm_cwd != "")
        and (($abs_path == $norm_cwd) or ($abs_path | startswith($norm_cwd + "/")))
        and ($is_scratch | not)
      ) as $in_repo
    | (
        if $raw_path == "" then ""
        elif $in_repo then
          (if $abs_path == $norm_cwd then "." else ($abs_path | ltrimstr($norm_cwd + "/")) end)
        else clean_path($raw_path)
        end
      ) as $rel_path

    | def under_dir($p; $d):
        ($p == $d) or ($p | startswith($d + "/")) or ($p | contains("/" + $d + "/")) or ($p | endswith("/" + $d));
    def basename_is($p; $name):
        (($p | split("/") | last) // "") == $name;
    def is_plan($p):
        ($p != "") and (
          ([$b.path_classes.plans.directories[] as $d | select(under_dir($p; $d))] | length > 0)
          or ([$b.path_classes.plans.basenames[] as $n | select(basename_is($p; $n))] | length > 0)
        );
    def is_doc($p):
        ($p != "")
        and (([$b.path_classes.docs.exclude_directories[] as $d | select(under_dir($p; $d))] | length) == 0)
        and (
          ([$b.path_classes.docs.directories[] as $d | select(under_dir($p; $d))] | length > 0)
          or ([$b.path_classes.docs.basenames[] as $n | select(basename_is($p; $n))] | length > 0)
        );
    def is_markdown($p):
        ($p != "") and ([$b.path_classes.markdown.extensions[] as $ext | select($p | endswith($ext))] | length > 0);
    def matches_class($p; $cls):
        if $cls == "plans" then is_plan($p)
        elif $cls == "docs" then (is_doc($p) and (is_plan($p) | not))
        elif $cls == "markdown" then is_markdown($p)
        elif $cls == "code" then ((is_doc($p) | not) and (is_plan($p) | not))
        else false
        end;
    def is_own_memory($p):
        ($p != "") and ($agent != "") and under_dir($p; ($b.agent_memory_prefix + $agent));

    def is_mutating_shell($c):
        ($c != "") and (
          ([$b.shell_guards.mutating_substrings[] as $sub | select($c | contains($sub))] | length > 0)
          or (($c | contains("ruff")) and ($c | contains("--fix")))
          or ([$b.shell_guards.mutating_tokens[] as $t | select($c | test("(^|[;&|({`[:space:]])" + $t + "([[:space:]]|$)"))] | length > 0)
          or (
            ($c | gsub("[0-9]*>&[0-9]+"; "") | gsub("[0-9]*>+[[:space:]]*/dev/null"; ""))
            | test("(^|[^>-])>+[[:space:]]*[^[:space:]&]")
          )
        );

    def is_orchestrator_shell_violation($c):
        if $c == "" then false
        elif ($c | test("git[[:space:]]+show[[:space:]]+[^[:space:]]+:[^[:space:]]+")) then
          (
            [$c | scan("git[[:space:]]+show[[:space:]]+[^[:space:]]+:([^[:space:]\"'"'"']+)") | .[0] as $gp
             | select((is_markdown($gp) or is_doc($gp) or is_plan($gp)) | not)] | length > 0
          )
        else
          (
            # Check mutating commands outside /tmp and plans/
            (($c | contains("sed -i")) or ($c | contains("perl -i")) or (($c | contains("ruff")) and ($c | contains("--fix"))))
            or (
              # Check source-reading commands (cat, head, tail, grep, rg, etc.) when not a heredoc to /tmp
              (($c | test("cat[[:space:]]*>+[[:space:]]*(/tmp/|/private/tmp/|\"?\\$TMPDIR)")) | not)
              and (
                [
                  ($c | split("\n")[0] | splits("[;&|]+") | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $seg
                  | ([$seg | splits("[[:space:]]+") | select(. != "")]) as $toks
                  | select(($toks | length) > 1)
                  | ($toks[0] | split("/") | last) as $bin
                  | select([$b.shell_guards.source_read_commands[] as $sc | select($sc == $bin)] | length > 0)
                  | $toks[1:][]
                  | select((startswith("-") or startswith(">") or startswith("<") or startswith("$")) | not)
                  | gsub("^[\"'"'"']|[\"'"'"']$"; "") as $arg
                  | select(($arg | contains("/")) or ($arg | contains(".")))
                  | select((($arg | startswith("/tmp/")) or ($arg | startswith("/private/tmp/")) or ($arg | startswith("/dev/"))) | not)
                  | select((is_markdown($arg) or is_doc($arg) or is_plan($arg)) | not)
                ] | length > 0
              )
            )
          )
        end;

    if (($tool == "Edit" or $tool == "Write" or $tool == "NotebookEdit") and is_own_memory($rel_path)) then
      "ALLOW\tOwn agent-memory path is always writable (hooks/enforce-agent-boundaries.sh)."
    elif ($agent != "" and ($b.agents | has($agent))) then
      ($b.agents[$agent]) as $rule
      | if ($tool == "Read") then
          if $rule.read == "none" then
            "DENY\t" + $rule.messages.read
          elif ($rule.read | type) == "array" then
            if ($is_scratch or ($rel_path == "") or ([$rule.read[] as $cls | select(matches_class($rel_path; $cls))] | length > 0)) then
              "OK"
            else
              "DENY\t" + $rule.messages.read
            end
          else "OK"
          end
        elif ($tool == "Grep" or $tool == "Glob") then
          if $rule.read == "none" then
            "DENY\t" + $rule.messages.read
          elif ($rule.read | type) == "array" then
            if ($rel_path != "" and $rel_path != "." and ($is_scratch | not) and ([$rule.read[] as $cls | select(matches_class($rel_path; $cls))] | length == 0)) then
              "DENY\t" + $rule.messages.read
            else "OK"
            end
          else "OK"
          end
        elif ($tool == "Edit" or $tool == "Write" or $tool == "NotebookEdit") then
          if $rule.write == "none" then
            "DENY\t" + $rule.messages.write
          elif ($rule.write | type) == "array" then
            if (($in_repo | not) and ($rule.write_outside_repo == true)) then
              "OK"
            elif ([$rule.write[] as $cls | select(matches_class($rel_path; $cls))] | length > 0) then
              "OK"
            else
              "DENY\t" + $rule.messages.write
            end
          else "OK"
          end
        elif ($tool == "Bash") then
          if $rule.shell == "none" then
            "DENY\t" + $rule.messages.shell
          elif $rule.shell == "readonly" then
            if is_mutating_shell($cmd) then "DENY\t" + $rule.messages.shell else "OK" end
          elif $rule.shell == "orchestrator" then
            if is_orchestrator_shell_violation($cmd) then "DENY\t" + $rule.messages.shell else "OK" end
          else "OK"
          end
        else "OK"
        end
    else
      if (($agent_id == "" or ($b.agents[$agent] == null)) and ($norm_cwd | contains($b.worktree_marker))) then
        if ($tool == "Edit" or $tool == "Write" or $tool == "NotebookEdit") then
          if ($in_repo and ([$b.worktree_coordinator.allow_write_classes[] as $cls | select(matches_class($rel_path; $cls))] | length == 0)) then
            "DENY\t" + $b.worktree_coordinator.deny_message
          else "OK"
          end
        else "OK"
        end
      else "OK"
      end
    end
  ' <<<"$input"
)"

kind="${decision%%$'\t'*}"
reason="${decision#*$'\t'}"

case "$kind" in
  ALLOW) allow "$reason" ;;
  DENY) deny "$reason" ;;
  *) exit 0 ;;
esac
