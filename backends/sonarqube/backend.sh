#!/usr/bin/env bash
# backends/sonarqube/backend.sh — local SonarQube *server* backend (Lane B / sonar).
#
# Sourced by ci-local-laneB.sh. Implements the Lane-B backend contract:
#   sonar_local_up      → boot (or reuse) the server; echo an analysis token, or
#                         a reason + non-zero on failure (the dispatcher records
#                         cannot-run loudly — never silent).
#   sonar_local_run     → run the scanner container against the repo.
#   sonar_local_collect → fetch the quality gate + issues, write SARIF.
#   sonar_local_down    → stop + remove the server (separate Makefile target;
#                         not auto-called, so repeated runs reuse a warm server).
#
# A real SonarQube server is RAM- and disk-hungry, so sonar_local_up refuses to
# boot below safe thresholds (respecting the workspace's 10 GB disk guard) and
# emits a reason pointing at --sonar-cloud. Off-the-shelf image; no custom
# Dockerfile (containers/ is reserved for future custom backends).

CONTAINER_CMD="${CONTAINER_CMD:-podman}"
SONAR_IMAGE="${SONAR_IMAGE:-docker.io/library/sonarqube:community}"
SCANNER_IMAGE="${SCANNER_IMAGE:-docker.io/sonarsource/sonar-scanner-cli:latest}"
SONAR_CONTAINER="${SONAR_CONTAINER:-ci-local-sonarqube}"
SONAR_PORT="${SONAR_PORT:-9000}"
SONAR_URL="http://localhost:${SONAR_PORT}"
SONAR_ADMIN_USER="admin"
# Where the admin credential lives by default — the fleet's own k3s cluster,
# namespace "ci", Secret "sonarqube-admin-credentials" (key "password"). See
# _sonar_admin_password below for the read + the explicit-override escape
# hatch (SONARQUBE_LOCAL_PASSWORD).
SONAR_K8S_NAMESPACE="${SONAR_K8S_NAMESPACE:-ci}"
SONAR_K8S_SECRET_NAME="${SONAR_K8S_SECRET_NAME:-sonarqube-admin-credentials}"
SONAR_K8S_SECRET_KEY="${SONAR_K8S_SECRET_KEY:-password}"
SONAR_MIN_MEM_GB="${SONAR_MIN_MEM_GB:-4}"
SONAR_MIN_DISK_GB="${SONAR_MIN_DISK_GB:-10}"   # match the workspace check-disk guard
SONAR_BOOT_TRIES="${SONAR_BOOT_TRIES:-90}"     # × 3s ≈ 4.5 min (SonarQube first-boot is slow)

# the dispatcher reads stdout as either a token (rc 0) or a reason (rc != 0)
_sonar_emit() { printf '%s' "$1"; }

_sonar_status() { curl -fsS "${SONAR_URL}/api/system/status" 2>/dev/null; }

# _sonar_admin_password — resolve the local SonarQube admin credential.
#
# Default source: the fleet's own cluster (namespace "ci", Secret
# "sonarqube-admin-credentials", key "password") — the same credential every
# other fleet SonarQube tool treats as canonical (see
# ffreis-home-infra/scripts/sonarqube-mint-analysis-token.sh, which prompts
# for the identical value when run by hand). Explicit override for a machine
# with no cluster access: SONARQUBE_LOCAL_PASSWORD.
#
# Same stdout contract as the rest of this backend: echoes the password (rc
# 0) or a reason (rc 1) — NEVER anything else, and NEVER logs/echoes the
# value anywhere besides this one success path. The value also never touches
# a command line: kubectl's argv here names the secret, not its contents,
# and the caller (_sonar_token) must feed it to curl via stdin
# (_sonar_curl_basic), never via a literal -u/--user argument, so it can
# never show up in `ps`/`/proc/<pid>/cmdline`.
_sonar_admin_password() {
  if [[ -n "${SONARQUBE_LOCAL_PASSWORD:-}" ]]; then
    _sonar_emit "$SONARQUBE_LOCAL_PASSWORD"
    return 0
  fi

  if ! command -v kubectl >/dev/null 2>&1; then
    _sonar_emit "kubectl not installed — cannot read ${SONAR_K8S_NAMESPACE}/${SONAR_K8S_SECRET_NAME} off the cluster; install kubectl with access to that namespace, or set SONARQUBE_LOCAL_PASSWORD to run without it"
    return 1
  fi

  local b64 rc=0
  b64="$(kubectl -n "$SONAR_K8S_NAMESPACE" get secret "$SONAR_K8S_SECRET_NAME" \
        -o "jsonpath={.data.${SONAR_K8S_SECRET_KEY}}" 2>/dev/null)" || rc=$?
  if [[ "$rc" -ne 0 || -z "$b64" ]]; then
    # Re-run ONLY to capture the diagnostic (stderr), discarding stdout —
    # on this failure path there is no secret value to leak either way, so
    # a second kubectl call is the simplest way to keep the success path
    # above free of any stdout/stderr interleaving risk.
    local detail
    detail="$(kubectl -n "$SONAR_K8S_NAMESPACE" get secret "$SONAR_K8S_SECRET_NAME" \
          -o "jsonpath={.data.${SONAR_K8S_SECRET_KEY}}" 2>&1 >/dev/null | tr '\n' ' ')"
    _sonar_emit "could not read secret '${SONAR_K8S_SECRET_NAME}' (key '${SONAR_K8S_SECRET_KEY}') in namespace '${SONAR_K8S_NAMESPACE}' — cluster unreachable, or the secret/key does not exist${detail:+ (kubectl said: ${detail})}. Set SONARQUBE_LOCAL_PASSWORD to run without the cluster."
    return 1
  fi

  local pass
  pass="$(printf '%s' "$b64" | base64 -d 2>/dev/null)"
  if [[ -z "$pass" ]]; then
    _sonar_emit "secret '${SONAR_K8S_SECRET_NAME}' key '${SONAR_K8S_SECRET_KEY}' in namespace '${SONAR_K8S_NAMESPACE}' decoded to an empty value — refusing to use an empty credential. Set SONARQUBE_LOCAL_PASSWORD to run without the cluster."
    return 1
  fi
  _sonar_emit "$pass"
}

# _sonar_curl_basic <user> <pass> <curl-args...> — HTTP Basic auth without
# ever putting <pass> on curl's argv. `-u user:pass` would land the
# credential in `ps`/`/proc/<pid>/cmdline` for the life of the process; this
# instead feeds it to curl's own -K/--config reader on stdin, which curl
# never exposes via argv. Minimal config-file escaping (backslash, then
# double-quote) covers curl's own quoting rules for the `user = "..."`
# directive.
_sonar_curl_basic() {
  local user="$1" pass="$2"; shift 2
  local esc="${pass//\\/\\\\}"; esc="${esc//\"/\\\"}"
  printf 'user = "%s:%s"\n' "$user" "$esc" | curl -K - "$@"
}

_sonar_enough_resources() {
  local mem_gb disk_gb
  mem_gb=$(free -g 2>/dev/null | awk '/^Mem:/{print $7}')
  [[ -z "$mem_gb" ]] && mem_gb=99
  if (( mem_gb < SONAR_MIN_MEM_GB )); then
    _sonar_emit "insufficient RAM (${mem_gb}GB available < ${SONAR_MIN_MEM_GB}GB the SonarQube server needs) — free memory or use --sonar-cloud"
    return 1
  fi
  disk_gb=$(df -BG . 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4); print $4}')
  [[ -z "$disk_gb" ]] && disk_gb=99
  if (( disk_gb < SONAR_MIN_DISK_GB )); then
    _sonar_emit "insufficient disk (${disk_gb}GB free < ${SONAR_MIN_DISK_GB}GB) — free space or use --sonar-cloud"
    return 1
  fi
  return 0
}

# generate an analysis token via the admin account (echoes token, or reason+rc1)
_sonar_token() {
  local pass
  pass="$(_sonar_admin_password)" || { _sonar_emit "$pass"; return 1; }

  local tok
  tok=$(_sonar_curl_basic "$SONAR_ADMIN_USER" "$pass" -fsS \
        -X POST "${SONAR_URL}/api/user_tokens/generate?name=ci-local-$$" 2>/dev/null \
        | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
  unset pass
  if [[ -z "$tok" ]]; then
    _sonar_emit "could not mint a token (wrong admin password — check the ${SONAR_K8S_NAMESPACE}/${SONAR_K8S_SECRET_NAME} secret, or set SONARQUBE_LOCAL_PASSWORD)"
    return 1
  fi
  _sonar_emit "$tok"
}

sonar_local_up() {
  command -v "$CONTAINER_CMD" >/dev/null 2>&1 \
    || { _sonar_emit "$CONTAINER_CMD not installed"; return 1; }
  # reuse a warm server if one is already UP
  if _sonar_status | grep -q '"status":"UP"'; then
    _sonar_token; return $?
  fi
  _sonar_enough_resources || return 1
  "$CONTAINER_CMD" rm -f "$SONAR_CONTAINER" >/dev/null 2>&1 || true
  if ! "$CONTAINER_CMD" run -d --name "$SONAR_CONTAINER" \
        -p "${SONAR_PORT}:9000" \
        -e SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true \
        "$SONAR_IMAGE" >/dev/null 2>&1; then
    _sonar_emit "failed to start $SONAR_IMAGE (pull or run error)"
    return 1
  fi
  local i
  for ((i = 0; i < SONAR_BOOT_TRIES; i++)); do
    if _sonar_status | grep -q '"status":"UP"'; then
      _sonar_token; return $?
    fi
    sleep 3
  done
  _sonar_emit "SonarQube server did not reach UP in time (raise SONAR_BOOT_TRIES)"
  return 1
}

# _sonar_is_worktree <repo_root> — true if $repo is a git WORKTREE checkout
# (as opposed to a normal clone or the repo's main working tree).
#
# Two independent signals, either one sufficient — never a path pattern like
# ".worktrees/", because worktrees in this fleet also live under
# ".claude/worktrees/" and under "/media/ffreis/second/wt-*":
#   1. `.git` is a FILE (holding a `gitdir:` pointer) rather than a
#      directory — the common, reliable case for every worktree git creates.
#   2. `git rev-parse --git-common-dir` differs from `--git-dir` — covers
#      any layout where (1) doesn't hold but the checkout still shares its
#      object store with another working tree.
# Returns 1 (not a worktree) on anything that isn't a git repo at all, so a
# detection failure defaults to leaving SCM enabled rather than disabling it.
_sonar_is_worktree() {
  local repo="$1"
  [[ -f "$repo/.git" ]] && return 0

  local common_dir git_dir
  common_dir="$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null)" || return 1
  git_dir="$(git -C "$repo" rev-parse --git-dir 2>/dev/null)" || return 1
  [[ -n "$common_dir" && -n "$git_dir" ]] || return 1
  # rev-parse may answer relative (the common case) or absolute depending on
  # git version/cwd — resolve both against $repo before comparing.
  common_dir="$(cd "$repo" && cd "$common_dir" 2>/dev/null && pwd -P)" || return 1
  git_dir="$(cd "$repo" && cd "$git_dir" 2>/dev/null && pwd -P)" || return 1
  [[ "$common_dir" != "$git_dir" ]]
}

# sonar_local_run <repo_root> <token> — scan via the scanner container.
# --network=host so the scanner reaches the host-published server on :9000.
# Rootless podman UID-remapping means the scanner's /tmp/.scannerwork is
# owned by a subordinate UID and not readable from the host. Bind-mount a
# host tmpdir there so report-task.txt survives the run, then copy it to the
# location sonar_local_collect expects ($repo/.scannerwork/).
sonar_local_run() {
  local repo="$1" token="$2"
  local work; work=$(mktemp -d); chmod 777 "$work"

  # The scanner's SCM provider does not follow a worktree's `.git` FILE (a
  # `gitdir:` pointer to the real .git elsewhere) — it either errors out or
  # silently attributes blame against the wrong history. Most checkouts in
  # this fleet ARE worktrees (one repo has 100+), so this is the common
  # case, not the edge case: disable SCM only when it's actually needed, so
  # a normal (non-worktree) checkout keeps its blame data.
  local scanner_args=()
  _sonar_is_worktree "$repo" && scanner_args+=(-Dsonar.scm.disabled=true)

  local rc=0
  "$CONTAINER_CMD" run --rm --network=host \
    -e SONAR_HOST_URL="$SONAR_URL" \
    -e SONAR_TOKEN="$token" \
    -v "${repo}:/usr/src:rw,z" \
    -v "${work}:/tmp/.scannerwork:rw,z" \
    "$SCANNER_IMAGE" "${scanner_args[@]}" >/dev/null 2>&1 || rc=$?
  if [[ -f "$work/report-task.txt" ]]; then
    mkdir -p "$repo/.scannerwork"
    cp "$work/report-task.txt" "$repo/.scannerwork/report-task.txt"
  fi
  rm -rf "$work"
  return $rc
}

# sonar_local_collect <repo_root> <cil_dir> <token> — gate + issues → SARIF.
sonar_local_collect() {
  local repo="$1" cil="$2" token="$3"
  local rt="$repo/.scannerwork/report-task.txt"
  [[ -f "$rt" ]] || { _sonar_emit "no report-task.txt — the scan did not complete"; return 1; }
  local ce_task_id proj
  ce_task_id=$(sed -n 's/^ceTaskId=//p' "$rt")
  proj=$(sed -n 's/^projectKey=//p' "$rt")
  # poll the compute-engine task to completion
  local i status
  for ((i = 0; i < 60; i++)); do
    status=$(curl -fsS -u "${token}:" "${SONAR_URL}/api/ce/task?id=${ce_task_id}" 2>/dev/null \
             | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')
    [[ "$status" == "SUCCESS" ]] && break
    [[ "$status" == "FAILED" || "$status" == "CANCELED" ]] && { _sonar_emit "compute-engine task $status"; return 1; }
    sleep 2
  done
  curl -fsS -u "${token}:" "${SONAR_URL}/api/qualitygates/project_status?projectKey=${proj}" \
    -o "$cil/sonar-gate.json" 2>/dev/null || true
  curl -fsS -u "${token}:" "${SONAR_URL}/api/issues/search?componentKeys=${proj}&resolved=false&ps=500" \
    -o "$cil/sonar-issues.json" 2>/dev/null || true
  python3 "$(dirname "${BASH_SOURCE[0]}")/sonar-issues-to-sarif.py" \
    "$cil/sonar-issues.json" "$cil/findings/sonar.sarif" "$proj" 2>/dev/null || true
  # carry the .scannerwork trail into .ci-local for inspection
  if [[ -d "$repo/.scannerwork" ]]; then cp -r "$repo/.scannerwork" "$cil/scannerwork" 2>/dev/null || true; fi
  _sonar_emit "ok"
}

sonar_local_down() {
  "$CONTAINER_CMD" rm -f "$SONAR_CONTAINER" >/dev/null 2>&1 || true
}
