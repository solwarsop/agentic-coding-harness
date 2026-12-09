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
      if ($agent_id == "" and ($norm_cwd | contains($b.worktree_marker))) then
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
