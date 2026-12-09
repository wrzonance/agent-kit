# shellcheck shell=bash
# Shared helpers for every ak command. Sourced by bin/ak; never executed.

# A refusal is two lines: the cause, then the exact command that fixes it.
die() {
    printf 'ak: %s\n' "$1" >&2
    [[ -z ${2:-} ]] || printf 'fix: %s\n' "$2" >&2
    exit 1
}

usage_die() {
    printf 'ak: %s\n' "$1" >&2
    exit 2
}

# file_mtime PATH / file_birth PATH: epoch seconds, through GNU stat (-c) or BSD/macOS stat (-f). A birth time the
# filesystem does not keep reads as the mtime.
file_mtime() { stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1"; }
file_birth() {
    local born
    born=$(stat -c %W -- "$1" 2>/dev/null) || born=$(stat -f %B -- "$1" 2>/dev/null) || born=0
    ((born > 0)) || born=$(file_mtime "$1")
    printf '%s\n' "$born"
}

# The worktree the command runs in.
worktree_root() {
    git rev-parse --show-toplevel 2>/dev/null || die "not inside a git repository" "cd into the repository"
}

# The main checkout, which owns .agent/config.env and .ak/runs, even from a linked worktree.
main_root() {
    local common
    common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
        die "not inside a git repository" "cd into the repository"
    dirname -- "$common"
}

# cfg_file KEY: the value of KEY in .agent/config.env of the main checkout, or nothing. The file is parsed, never sourced,
# and the environment is ignored. An absent file or key is empty; any other read failure (an unreadable file) returns
# grep's status, so a caller guarding on the value can refuse instead of reading "nothing configured".
cfg_file() {
    local key=$1 file line value rc=0
    file="$(main_root)/.agent/config.env"
    [[ -f $file ]] || return 0
    line=$(grep -E "^${key}=" "$file") || rc=$?
    ((rc <= 1)) || return "$rc"
    line=$(tail -n 1 <<<"$line")
    [[ -n $line ]] || return 0
    value=${line#*=}
    value=${value%$'\r'}
    if [[ $value == \"*\" || $value == \'*\' ]]; then
        value=${value:1:${#value}-2}
    fi
    [[ -z $value ]] || printf '%s\n' "$value"
}

# cfg KEY [DEFAULT]: environment first, then .agent/config.env, then DEFAULT.
cfg() {
    local key=$1 default=${2:-} value
    if [[ -n ${!key:-} ]]; then
        printf '%s\n' "${!key}"
        return 0
    fi
    value=$(cfg_file "$key") || value=""
    printf '%s\n' "${value:-$default}"
}

slug() {
    local value url
    value=$(cfg AGENT_REPO_SLUG)
    if [[ -z $value ]]; then
        url=$(git remote get-url origin 2>/dev/null) || die "no origin remote" "git remote add origin <url>"
        value=${url%.git}
        value=${value#*github.com[:/]}
    fi
    printf '%s\n' "$value"
}

base_branch() {
    local value
    value=$(cfg AGENT_BASE_BRANCH)
    if [[ -z $value ]]; then
        value=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
        value=${value#origin/}
    fi
    printf '%s\n' "${value:-main}"
}

# The innermost harness wins: a Codex shell sets CODEX_THREAD_ID, and may inherit CLAUDE* from a Claude session
# that launched it; the reverse inheritance is rare. Weaker hints only break the tie when neither marker is set.
harness() {
    if [[ -n ${CODEX_THREAD_ID:-} ]]; then
        printf 'codex\n'
    elif [[ -n ${CLAUDECODE:-}${CLAUDE_CODE_ENTRYPOINT:-} ]]; then
        printf 'claude\n'
    elif [[ -n ${CODEX_HOME:-}${CODEX_SANDBOX_NETWORK_DISABLED:-}${CODEX_PERMISSION_PROFILE:-} ]]; then
        printf 'codex\n'
    else
        printf 'unknown\n'
    fi
}

trailer() {
    case $(harness) in
        claude) printf 'Claude <noreply@anthropic.com>\n' ;;
        codex) printf 'Codex <noreply@openai.com>\n' ;;
        *) printf 'Agent <noreply@example.invalid>\n' ;;
    esac
}

# handed_file WORKTREE: the main checkout's record of what was committed in WORKTREE by someone other than its worker:
# one "PARKED HEAD" line per park the root collected and then planned again. It sits outside every worktree (a
# worktree's own .ak files are its worker's writing) and is named by the worktree's real path, which its worker
# cannot change the way it can rename a branch. FILE.parked beside it holds the commit the worker had stopped at.
handed_file() {
    local path
    path=$(cd -- "$1" && pwd -P) || return 1
    printf '%s/.ak/handed/%s\n' "$(main_root)" "$(printf '%s' "$path" | git hash-object --stdin)"
}

# park_mark WORKTREE: note the commit WORKTREE holds when the root collects its park (ak collect calls this). The
# worker has ended by then, so whatever it committed, before or after running ak park, is below the note; what is
# committed afterwards is the operator's answer. One note per park: collecting the same park again leaves it alone,
# and a newer park result replaces it.
park_mark() {
    local file
    file=$(cd -- "$1" && handed_file "$1") || return 1
    [[ ! -f $file.parked || -L $file.parked || $1/.ak/result -nt $file.parked ]] || return 0
    mkdir -p -- "$(dirname -- "$file")" && rm -f -- "$file.parked" && git -C "$1" rev-parse HEAD >"$file.parked"
}

# hand_over WORKTREE: when the root plans a parked worktree again (ak plan, ak pr-plan), record the commits made
# there since its park was collected as "PARKED HEAD". ak ship reads the record to leave a protected path the
# operator committed out of its refusal; what the worker committed is below PARKED and stays refused. A park the
# root never collected (no note, or a result newer than the note) records nothing, and neither does a park with
# nothing committed since. Both files are written fresh, never through a link left in their place.
hand_over() {
    local file parked head
    file=$(cd -- "$1" && handed_file "$1") || return 1
    [[ -f $file.parked && ! -L $file.parked && ! $1/.ak/result -nt $file.parked ]] || { rm -f -- "$file.parked"; return 0; }
    parked=$(head -n 1 -- "$file.parked")
    rm -f -- "$file.parked"
    head=$(git -C "$1" rev-parse HEAD) || return 1
    [[ $parked =~ ^[0-9a-f]{40,64}$ && $parked != "$head" ]] || return 0
    git -C "$1" merge-base --is-ancestor "$parked" "$head" 2>/dev/null || return 0
    rm -f -- "$file.tmp"
    { [[ ! -f $file || -L $file ]] || tail -n 19 -- "$file"; printf '%s %s\n' "$parked" "$head"; } >"$file.tmp" &&
        mv -f -- "$file.tmp" "$file"
}

# worktree_tree: the tree `git add -A` would commit from this worktree, read through a copy of the index so the real
# one is untouched. ak verify records it on a pass; ak ship verifies again only for a different tree.
worktree_tree() {
    local index tree rc=0
    index=$(mktemp) || return 1
    cp -- "$(git rev-parse --path-format=absolute --git-path index)" "$index" 2>/dev/null || rm -f -- "$index"
    tree=$(GIT_INDEX_FILE=$index git add -A 2>/dev/null && GIT_INDEX_FILE=$index git write-tree 2>/dev/null) || rc=1
    rm -f -- "$index"
    ((rc == 0)) && printf '%s\n' "$tree"
}

# The per-worktree state directory, kept out of git through the shared info/exclude.
ak_dir() {
    local root dir exclude
    root=$(worktree_root)
    dir="$root/.ak"
    mkdir -p -- "$dir"
    exclude="$(git rev-parse --path-format=absolute --git-common-dir)/info/exclude"
    mkdir -p -- "$(dirname -- "$exclude")"
    grep -qxF '.ak/' "$exclude" 2>/dev/null || printf '.ak/\n' >>"$exclude"
    printf '%s\n' "$dir"
}

# worker_name KIND N WORKTREE: the native name of the worker this spawn line starts: KIND_N for the worktree's first
# spawn, KIND_N_2, KIND_N_3... after. Codex keeps a finished worker's name, so a second spawn under it fails and the
# root's message lands on the old worker; ak wait matches the name by prefix. worker_name_now prints the current
# name without starting a new one: a resumed plan reprints the same spawn, and a harness that refuses the duplicate
# name keeps a second worker off the worktree.
worker_name() {
    local k
    k=$(($(worker_spawn_count "$3") + 1))
    # Written fresh, never through a link a worker left.
    rm -f -- "$3/.ak/spawns"
    printf '%s\n' "$k" >"$3/.ak/spawns"
    worker_name_now "$@"
}
worker_name_now() {
    local k
    k=$(worker_spawn_count "$3")
    if ((k <= 1)); then printf '%s_%s\n' "$1" "$2"; else printf '%s_%s_%s\n' "$1" "$2" "$k"; fi
}
worker_spawn_count() {
    local file=$1/.ak/spawns prior=''
    [[ -L $file || ! -f $file ]] || prior=$(<"$file")
    if [[ $prior =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$prior"
    elif [[ -e $1/.ak/logs || -e $1/.ak/setup.ok ]]; then
        # No counter, but a worker already ran here (its logs or setup mark): count it, so the first spawn after an
        # upgrade does not reuse its name.
        printf '1\n'
    else
        printf '0\n'
    fi
}

# run_logged NAME COMMAND [DIR]: run COMMAND in DIR (relative to the worktree), log it, print PASS or FAIL + tail.
# A command that runs for minutes shows a heartbeat (AK_HEARTBEAT seconds, default 20: below the ~30 s at which
# an agent's shell yields), so the agent sees it is alive instead of inspecting processes.
# run_progress PID LOG: ", now: <newest leaf process>, last: <last log line>", whichever exist.
run_progress() {
    local leaf=$1 kids now line
    while kids=$(pgrep -P "$leaf" 2>/dev/null) && [[ -n $kids ]]; do leaf=$(tail -n 1 <<<"$kids"); done
    # bash execs a final command in place, so the job's own pid may already be the running process.
    now=$(ps -o args= -p "$leaf" 2>/dev/null | cut -c1-80)
    [[ -z $now ]] || printf ', now: %s' "$now"
    line=$(tr -d '\r' <"$2" | awk 'NF { last = $0 } END { print last }' | cut -c1-100)
    [[ -z $line ]] || printf ', last: %s' "$line"
}

run_logged() {
    local name=$1 command=$2 dir=${3:-.} log rc=0 pid waited=0 beat=${AK_HEARTBEAT:-20}
    log="$(ak_dir)/logs/$name.log"
    mkdir -p -- "$(dirname -- "$log")"
    # A field worker polled a 12-minute check with 1-second waits, 165 times; each poll re-sent its whole context.
    printf 'run %s: %s%s\n' "$name" "${command:0:100}" "$([[ $dir == . ]] || printf ' (in %s)' "$dir")"
    (cd -- "$(worktree_root)/$dir" && bash -c "$command") >"$log" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep 1
        waited=$((waited + 1))
        ((waited % beat)) || printf '%s still running %ds%s (log %s)\n' "$name" "$waited" "$(run_progress "$pid" "$log")" "$log"
    done
    wait "$pid" || rc=$?
    if ((rc == 0)); then
        printf 'PASS %s\n' "$name"
    else
        printf 'FAIL %s rc=%d log=%s\n' "$name" "$rc" "$log"
        tail -n 12 -- "$log"
    fi
    return "$rc"
}

# setup_step: the playbook's setup step, or nothing when no AGENT_CMD_SETUP is configured (08c2516 bench: 12 of 12
# workers spent a turn on setup=none).
setup_step() { # shellcheck disable=SC2016 # markdown code span
    [[ -z $(cfg AGENT_CMD_SETUP) ]] || printf 'Run `ak setup`. '
}

# The issue number this worktree works on, from its branch name (feat/issue-N) or .ak/issue.
issue_number() {
    local root branch
    root=$(worktree_root)
    if [[ -f $root/.ak/issue ]]; then
        cat -- "$root/.ak/issue"
        return 0
    fi
    branch=$(git -C "$root" branch --show-current)
    [[ $branch =~ issue-([0-9]+) ]] || die "cannot tell the issue from branch $branch" "echo N > .ak/issue"
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# The branch this worktree's work is diffed against: .ak/base (a PR worktree's own base, maybe another PR's branch), else base_branch.
work_base() {
    local file
    file="$(worktree_root)/.ak/base"
    if [[ -s $file ]]; then
        head -n 1 -- "$file"
    else
        base_branch
    fi
}

# roster_pick FAMILY ROSTER: the first entry of ROSTER (comma or space separated) that belongs to FAMILY. codex models
# start with gpt- or o<digit>; claude is everything else; any other FAMILY takes the first entry. Empty when none does.
roster_pick() {
    local family=$1 entry roster
    IFS=', ' read -ra roster <<<"$2"
    for entry in "${roster[@]}"; do
        [[ -n $entry ]] || continue
        case $family in
            codex) [[ ! $entry =~ ^(gpt-|o[0-9]) ]] || { printf '%s\n' "$entry"; return 0; } ;;
            claude) [[ $entry =~ ^(gpt-|o[0-9]) ]] || { printf '%s\n' "$entry"; return 0; } ;;
            *) printf '%s\n' "$entry"; return 0 ;;
        esac
    done
}

# The worker model: the first roster entry of the running harness's family, else its default.
worker_model() {
    local family entry
    family=$(harness)
    entry=$(roster_pick "$family" "$(cfg AGENT_WORKER_MODELS)")
    [[ -z $entry ]] || { printf '%s\n' "$entry"; return 0; }
    if [[ $family == claude ]]; then printf 'sonnet\n'; else printf 'gpt-5.6-luna\n'; fi
}

# gh ARGS...: the gh CLI, retried through transient GitHub errors (a field run lost merges to resets). stdout, stderr and the
# exit code are the final attempt's, byte for byte. A read retries on a reset, EOF, i/o timeout, 502, 503 or 504. A write
# (-X POST/PUT/PATCH/DELETE, or -f/-F/--input without -X GET) retries only on a 429 or secondary rate limit, which prove it was
# not processed, so a PR, comment or merge never duplicates. Non-api calls retry on a transient error only when idempotent.
# Only stderr is matched (stdout is payload). A stdin body (a bare -, -F k=@-) is spent by the first attempt, so it never retries. AK_GH_RETRY_SLEEP overrides the 2/5/10 s backoff.
gh() {
    local arg prev='' method='' query='' body=0 stdin=0 attempt=0 rc out err pattern delays pause
    local transient='connection reset|EOF|i/o timeout|HTTP 50[234]|\b50[234] '
    local limited='secondary rate limit|HTTP 429|too many requests'
    for arg in "$@"; do
        [[ $arg == @(-|--input=-|*=@-) ]] && stdin=1
        case $arg in
            -X | --method) method=next ;;
            --method=*) method=${arg#--method=}; method=${method^^} ;;
            -X?*) method=${arg#-X}; method=${method^^} ;;
            -f | -F | --input | --field | --raw-field) body=1 ;;
            --field=* | --raw-field=* | --input=* | -f?* | -F?*) body=1 ;;
            query=*) [[ $prev != @(-f|-F|--field|--raw-field) ]] || query=${arg#query=} ;;&
            *) [[ $method != next ]] || method=${arg^^} ;;
        esac
        prev=$arg
    done
    if [[ $query == @- ]]; then query=''; elif [[ $query == @* ]]; then query=$(cat -- "${query:1}" 2>/dev/null) || query=''; fi
    pattern=$transient
    if [[ ${1:-} == api ]]; then
        # A GraphQL query is a read; a mutation, or a query ak cannot read, is a write.
        if [[ ${2:-} == graphql && $query =~ ^[[:space:]]*(query|\{) ]]; then :
        elif [[ $method == GET || ($method == '' && $body == 0) ]]; then :
        else pattern=$limited; fi
    elif [[ "${1:-} ${2:-}" != @(pr ready|pr view|pr list|pr checks|issue view|issue list) ]]; then
        pattern=$limited
    fi
    ((stdin == 0)) || pattern='^\b$'
    IFS=' ' read -ra delays <<<"${AK_GH_RETRY_SLEEP:-2 5 10}"
    out=$(mktemp) err=$(mktemp)
    while :; do
        rc=0
        command gh "$@" >"$out" 2>"$err" || rc=$?
        if ((rc == 0 || ++attempt >= 3)) || ! grep -Eqi -- "$pattern" "$err"; then break; fi
        pause=${delays[attempt - 1]:-${delays[-1]}}
        [[ $pause == 0 ]] || sleep "$pause"
    done
    cat -- "$out"
    cat -- "$err" >&2
    rm -f -- "$out" "$err"
    return "$rc"
}
