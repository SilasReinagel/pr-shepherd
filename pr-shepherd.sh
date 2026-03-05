#!/usr/bin/env bash
set -euo pipefail

# pr-shepherd — Auto-fix CI failures on your PRs with AI coding agents.
#
# Watches GitHub Actions check results for a PR in a polling loop.
# When failures are detected, gathers logs and hands them to your
# coding agent (Claude Code, Aider, Codex, or any custom command)
# to analyze, fix, lint, commit, and push.
# Loops until all checks pass or max attempts are exhausted.
#
# Usage:
#   pr-shepherd [OPTIONS]
#
# Options:
#   -r, --repo OWNER/REPO     GitHub repo (default: auto-detect)
#   -p, --pr PR_NUMBER         PR number (default: auto-detect from current branch)
#   -a, --agent AGENT          Agent preset: claude, aider, codex (default: claude)
#       --agent-cmd CMD        Custom agent command. Use {prompt_file} placeholder.
#   -m, --model MODEL          Model to pass to the agent (default: opus)
#   -b, --budget AMOUNT        Max budget per fix attempt in USD (default: 5.00)
#   -n, --max-attempts N       Max fix attempts before giving up (default: 10)
#   -i, --interval SECONDS     Poll interval when checks are pending (default: 30)
#   -w, --post-push-wait S     Wait after push before re-checking (default: 90)
#   -l, --max-log-chars N      Max chars of failure log per check (default: 12000)
#       --dry-run              Show what would happen without running the agent
#   -v, --verbose              Verbose output
#   -h, --help                 Show this help
#
# Prerequisites:
#   - gh CLI authenticated (https://cli.github.com)
#   - jq installed (https://jqlang.github.io/jq/)
#   - A coding agent CLI (claude, aider, codex, or custom)
#   - Run from within the target git repo

# --- Defaults ---
POLL_INTERVAL=30
POST_PUSH_WAIT=90
MAX_FIX_ATTEMPTS=10
MAX_LOG_CHARS=12000
MODEL="opus"
BUDGET="5.00"
AGENT="claude"
AGENT_CMD=""
REPO=""
PR=""
DRY_RUN=false
VERBOSE=false

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
DIM='\033[2m'
BOLD='\033[1m'
NC='\033[0m'

log_info()    { echo -e "${CYAN}[shepherd]${NC} $*"; }
log_success() { echo -e "${GREEN}[shepherd]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[shepherd]${NC} $*"; }
log_error()   { echo -e "${RED}[shepherd]${NC} $*"; }
log_debug()   { $VERBOSE && echo -e "${DIM}[shepherd]${NC} $*" || true; }
log_step()    { echo -e "${BOLD}${CYAN}[shepherd]${NC} ${BOLD}$*${NC}"; }

usage() {
  cat <<'EOF'
pr-shepherd — Auto-fix CI failures with AI coding agents.

Usage:
  pr-shepherd [OPTIONS]

Options:
  -r, --repo OWNER/REPO     GitHub repo (default: auto-detect)
  -p, --pr PR_NUMBER         PR number (default: auto-detect from current branch)
  -a, --agent AGENT          Agent preset: claude, aider, codex (default: claude)
      --agent-cmd CMD        Custom agent command. Use {prompt_file} as placeholder.
  -m, --model MODEL          Model to pass to the agent (default: opus)
  -b, --budget AMOUNT        Max budget per fix attempt in USD (default: 5.00)
  -n, --max-attempts N       Max fix attempts before giving up (default: 10)
  -i, --interval SECONDS     Poll interval when checks are pending (default: 30)
  -w, --post-push-wait S     Wait after push before re-checking (default: 90)
  -l, --max-log-chars N      Max chars of failure log per check (default: 12000)
      --dry-run              Show what would happen without running the agent
  -v, --verbose              Verbose output
  -h, --help                 Show this help

Agent Presets:
  claude    Claude Code CLI (default). Requires: claude
  aider     Aider CLI. Requires: aider
  codex     OpenAI Codex CLI. Requires: codex

Custom Agent:
  --agent-cmd "my-agent run --file {prompt_file}"
  The {prompt_file} placeholder is replaced with a temp file containing the fix prompt.

Examples:
  pr-shepherd                                    # Auto-detect everything, use Claude
  pr-shepherd -a aider -m gpt-4o                 # Use Aider with GPT-4o
  pr-shepherd -r owner/repo -p 123 -n 5          # Explicit repo/PR, max 5 attempts
  pr-shepherd --agent-cmd "my-tool {prompt_file}" # Custom agent

Prerequisites:
  - gh CLI authenticated (https://cli.github.com)
  - jq installed (https://jqlang.github.io/jq/)
  - A coding agent CLI installed and authenticated
  - Run from within the target git repo

More info: https://github.com/SilasReinagel/pr-shepherd
EOF
  exit 0
}

die() { log_error "$@"; exit 1; }

# --- Argument Parsing ---
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -r|--repo)           REPO="$2"; shift 2 ;;
      -p|--pr)             PR="$2"; shift 2 ;;
      -a|--agent)          AGENT="$2"; shift 2 ;;
      --agent-cmd)         AGENT_CMD="$2"; AGENT="custom"; shift 2 ;;
      -m|--model)          MODEL="$2"; shift 2 ;;
      -b|--budget)         BUDGET="$2"; shift 2 ;;
      -n|--max-attempts)   MAX_FIX_ATTEMPTS="$2"; shift 2 ;;
      -i|--interval)       POLL_INTERVAL="$2"; shift 2 ;;
      -w|--post-push-wait) POST_PUSH_WAIT="$2"; shift 2 ;;
      -l|--max-log-chars)  MAX_LOG_CHARS="$2"; shift 2 ;;
      --dry-run)           DRY_RUN=true; shift ;;
      -v|--verbose)        VERBOSE=true; shift ;;
      -h|--help)           usage ;;
      *) die "Unknown option: $1" ;;
    esac
  done
}

# --- Prerequisite Checks ---
check_prerequisites() {
  command -v gh >/dev/null 2>&1 || die "gh CLI not found. Install: https://cli.github.com"
  command -v jq >/dev/null 2>&1 || die "jq not found. Install: https://jqlang.github.io/jq/"
  command -v git >/dev/null 2>&1 || die "git not found"

  gh auth status >/dev/null 2>&1 || die "gh CLI not authenticated. Run: gh auth login"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Not inside a git repository"

  case "$AGENT" in
    claude)
      command -v claude >/dev/null 2>&1 \
        || die "claude CLI not found. Install: https://docs.anthropic.com/en/docs/claude-code" ;;
    aider)
      command -v aider >/dev/null 2>&1 \
        || die "aider not found. Install: pip install aider-chat" ;;
    codex)
      command -v codex >/dev/null 2>&1 \
        || die "codex CLI not found. Install: npm install -g @openai/codex" ;;
    custom)
      [[ -n "$AGENT_CMD" ]] || die "--agent-cmd is required when using --agent custom" ;;
    *) die "Unknown agent preset: $AGENT. Use: claude, aider, codex, or --agent-cmd" ;;
  esac
}

# --- Auto-detect repo and PR ---
detect_repo() {
  if [[ -z "$REPO" ]]; then
    REPO=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null) \
      || die "Could not auto-detect repo. Use -r OWNER/REPO"
  fi
  log_info "Repo:  ${BOLD}$REPO${NC}"
}

detect_pr() {
  if [[ -z "$PR" ]]; then
    PR=$(gh pr view --json number -q '.number' 2>/dev/null) \
      || die "Could not auto-detect PR from current branch. Use -p PR_NUMBER"
  fi
  log_info "PR:    ${BOLD}#$PR${NC}"
}

# --- Check Status Polling ---
fetch_checks() {
  gh pr checks "$PR" -R "$REPO" --json name,state,bucket,link,workflow 2>/dev/null
}

classify_checks() {
  local checks_json="$1"

  PASSED=()
  FAILED=()
  PENDING=()
  SKIPPED=()

  while IFS= read -r line; do
    local name bucket link
    name=$(echo "$line" | jq -r '.name')
    bucket=$(echo "$line" | jq -r '.bucket')
    link=$(echo "$line" | jq -r '.link // ""')

    case "$bucket" in
      pass)             PASSED+=("$name") ;;
      fail)             FAILED+=("$name|$link") ;;
      pending)          PENDING+=("$name") ;;
      skipping|cancel)  SKIPPED+=("$name") ;;
      *)                PENDING+=("$name") ;;
    esac
  done < <(echo "$checks_json" | jq -c '.[]')
}

print_check_summary() {
  local total=$(( ${#PASSED[@]} + ${#FAILED[@]} + ${#PENDING[@]} + ${#SKIPPED[@]} ))
  echo ""
  log_step "Check Status (${total} total)"
  [[ ${#PASSED[@]} -gt 0 ]]  && log_success "  Passed:  ${#PASSED[@]}"
  [[ ${#FAILED[@]} -gt 0 ]]  && log_error   "  Failed:  ${#FAILED[@]}"
  [[ ${#PENDING[@]} -gt 0 ]] && log_warn    "  Pending: ${#PENDING[@]}"
  [[ ${#SKIPPED[@]} -gt 0 ]] && log_debug   "  Skipped: ${#SKIPPED[@]}"

  if [[ ${#FAILED[@]} -gt 0 ]]; then
    for entry in "${FAILED[@]}"; do
      local name="${entry%%|*}"
      log_error "    - $name"
    done
  fi
  echo ""
}

# --- Failure Log Extraction ---
extract_run_id() {
  local link="$1"
  echo "$link" | grep -oE '/runs/[0-9]+' | head -1 | sed 's|/runs/||'
}

fetch_run_failed_logs() {
  local run_id="$1"
  local logs

  logs=$(gh run view "$run_id" -R "$REPO" --log-failed 2>/dev/null) || {
    log_warn "Could not fetch logs for run $run_id"
    echo "(log fetch failed)"
    return
  }

  if [[ ${#logs} -gt $MAX_LOG_CHARS ]]; then
    echo "${logs:0:$MAX_LOG_CHARS}"
    echo ""
    echo "... (truncated at $MAX_LOG_CHARS chars, full log at: https://github.com/$REPO/actions/runs/$run_id)"
  else
    echo "$logs"
  fi
}

gather_failure_report() {
  local report=""
  local seen_runs=()

  for entry in "${FAILED[@]}"; do
    local name="${entry%%|*}"
    local link="${entry#*|}"
    local run_id

    run_id=$(extract_run_id "$link")

    if [[ -z "$run_id" ]]; then
      report+="### Check: $name"$'\n'
      report+="(could not extract run ID from link: $link)"$'\n\n'
      continue
    fi

    local already_seen=false
    for seen in "${seen_runs[@]+"${seen_runs[@]}"}"; do
      [[ "$seen" == "$run_id" ]] && already_seen=true && break
    done

    if $already_seen; then
      log_debug "Skipping duplicate run $run_id for check: $name"
      continue
    fi
    seen_runs+=("$run_id")

    log_info "Fetching failure logs for: $name (run $run_id)..."
    local logs
    logs=$(fetch_run_failed_logs "$run_id")

    report+="### Check: $name (run $run_id)"$'\n'
    report+='```'$'\n'
    report+="$logs"$'\n'
    report+='```'$'\n\n'
  done

  echo "$report"
}

# --- Fix Prompt ---
build_prompt() {
  local failure_report="$1"
  local pr_url="https://github.com/$REPO/pull/$PR"
  local branch
  branch=$(git branch --show-current)

  cat <<PROMPT
You are fixing CI check failures on PR #${PR} (${pr_url}) in repo ${REPO}, branch "${branch}".

## Failed Checks and Logs

${failure_report}

## Your Task

1. **Analyze** the failure logs above carefully. Determine the root cause of each failure.
2. **Fix** the code. Make minimal, targeted changes to resolve the failures.
3. **Lint** your changes using the project's linter if one is configured.
4. **Commit** with a clear message describing what was fixed and why.
   - Use format: \`fix(ci): <description of what was fixed>\`
   - Keep commits atomic — one logical fix per commit.
5. **Push** to the current branch (\`git push\`).

## Rules

- Do NOT create new PRs or branches.
- Do NOT make unrelated changes — fix only what's broken.
- Do NOT modify CI configuration files unless the CI config itself is the problem.
- If a test is flaky (passes locally but fails in CI), note it but don't skip the test.
- If you cannot determine the fix, commit a no-op and explain in the commit message.
PROMPT
}

# --- Agent Runners ---
run_agent_claude() {
  local prompt_file="$1"
  claude -p "$(cat "$prompt_file")" \
    --model "$MODEL" \
    --dangerously-skip-permissions \
    --verbose \
    --max-budget-usd "$BUDGET" \
    2>&1 | while IFS= read -r line; do
      echo -e "${DIM}  [claude] $line${NC}"
    done
}

run_agent_aider() {
  local prompt_file="$1"
  aider \
    --message-file "$prompt_file" \
    --model "$MODEL" \
    --yes-always \
    --no-auto-commits \
    2>&1 | while IFS= read -r line; do
      echo -e "${DIM}  [aider] $line${NC}"
    done
}

run_agent_codex() {
  local prompt_file="$1"
  codex \
    --quiet \
    --approval-mode full-auto \
    --model "$MODEL" \
    "$(cat "$prompt_file")" \
    2>&1 | while IFS= read -r line; do
      echo -e "${DIM}  [codex] $line${NC}"
    done
}

run_agent_custom() {
  local prompt_file="$1"
  local cmd="${AGENT_CMD//\{prompt_file\}/$prompt_file}"
  log_debug "Running custom command: $cmd"
  eval "$cmd" 2>&1 | while IFS= read -r line; do
    echo -e "${DIM}  [agent] $line${NC}"
  done
}

run_fix() {
  local failure_report="$1"
  local attempt="$2"
  local prompt

  prompt=$(build_prompt "$failure_report")

  log_step "Launching fix session (attempt $attempt/$MAX_FIX_ATTEMPTS)"
  log_info "Agent: $AGENT | Model: $MODEL | Budget: \$$BUDGET"

  if $DRY_RUN; then
    log_warn "[DRY RUN] Would send the following prompt to $AGENT:"
    echo "---"
    echo "$prompt" | head -30
    echo "... (truncated)"
    echo "---"
    return 0
  fi

  local prompt_file
  prompt_file=$(mktemp /tmp/pr-shepherd-prompt.XXXXXX)
  echo "$prompt" > "$prompt_file"
  trap "rm -f '$prompt_file'" RETURN

  local exit_code=0
  case "$AGENT" in
    claude) run_agent_claude "$prompt_file" || exit_code=$? ;;
    aider)  run_agent_aider "$prompt_file"  || exit_code=$? ;;
    codex)  run_agent_codex "$prompt_file"  || exit_code=$? ;;
    custom) run_agent_custom "$prompt_file" || exit_code=$? ;;
  esac

  rm -f "$prompt_file"

  if [[ $exit_code -ne 0 ]]; then
    log_warn "$AGENT exited with code $exit_code"
  fi

  return $exit_code
}

# --- Main Loop ---
main() {
  parse_args "$@"
  check_prerequisites
  detect_repo
  detect_pr

  local attempt=0
  local consecutive_empty=0

  log_step "PR Shepherd starting"
  log_info "Watching PR #$PR on $REPO"
  log_info "Agent: $AGENT | Model: $MODEL | Max attempts: $MAX_FIX_ATTEMPTS | Poll: ${POLL_INTERVAL}s"
  echo ""

  while true; do
    log_info "Polling checks..."
    local checks_json
    checks_json=$(fetch_checks) || {
      log_warn "Failed to fetch checks, retrying in ${POLL_INTERVAL}s..."
      sleep "$POLL_INTERVAL"
      continue
    }

    local check_count
    check_count=$(echo "$checks_json" | jq 'length')
    if [[ "$check_count" -eq 0 ]]; then
      consecutive_empty=$((consecutive_empty + 1))
      if [[ $consecutive_empty -ge 5 ]]; then
        die "No checks found after ${consecutive_empty} polls. Is CI configured for this repo?"
      fi
      log_info "No checks found yet, waiting ${POLL_INTERVAL}s... ($consecutive_empty/5)"
      sleep "$POLL_INTERVAL"
      continue
    fi
    consecutive_empty=0

    classify_checks "$checks_json"
    print_check_summary

    local actionable_total=$(( ${#PASSED[@]} + ${#FAILED[@]} + ${#PENDING[@]} ))

    if [[ ${#FAILED[@]} -eq 0 && ${#PENDING[@]} -eq 0 && $actionable_total -gt 0 ]]; then
      echo ""
      log_success "All checks passed! PR #$PR is green."
      echo ""
      break
    fi

    if [[ ${#FAILED[@]} -gt 0 ]]; then
      attempt=$((attempt + 1))

      if [[ $attempt -gt $MAX_FIX_ATTEMPTS ]]; then
        echo ""
        log_error "Max fix attempts ($MAX_FIX_ATTEMPTS) exhausted. Giving up."
        log_error "PR #$PR still has ${#FAILED[@]} failing check(s)."
        echo ""
        exit 1
      fi

      log_step "Failures detected — gathering logs for fix attempt $attempt/$MAX_FIX_ATTEMPTS"

      local failure_report
      failure_report=$(gather_failure_report)

      run_fix "$failure_report" "$attempt" || {
        log_warn "Fix session encountered an error, but continuing watch loop..."
      }

      log_info "Fix attempt complete. Waiting ${POST_PUSH_WAIT}s for checks to restart..."
      sleep "$POST_PUSH_WAIT"
      continue
    fi

    if [[ ${#PENDING[@]} -gt 0 ]]; then
      log_info "Checks still pending, waiting ${POLL_INTERVAL}s..."
      sleep "$POLL_INTERVAL"
      continue
    fi
  done

  log_success "PR Shepherd complete. $attempt fix attempt(s) used."
}

main "$@"
