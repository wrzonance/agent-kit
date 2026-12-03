# shellcheck shell=bash
# ak merge --pr N [--pr N]...: for each PR, parent before child: bring the PR up to date with its base, merge it once its head checks are green (pinned to that
# head; a merge commit while a child PR is stacked on it, a squash otherwise), then delete its branch unless another
# open PR is based on it. Exit 3 with a spawn line when the update conflicts: the PR's worker resolves it, then ak merge
# runs again.

# shellcheck source=ci.sh
source "$AK_HOME/lib/ci.sh"
# shellcheck source=threads.sh
source "$AK_HOME/lib/threads.sh"
# shellcheck source=receipt.sh
source "$AK_HOME/lib/receipt.sh"
# shellcheck source=pr-plan.sh
source "$AK_HOME/lib/pr-plan.sh"

# merge_checks SLUG SHA: refuse unless every check run on SHA completed as success, neutral or skipped, and every
# AGENT_REQUIRED_CHECKS name has a run that succeeded (a conflicted stacked PR had only CodeQL and a push lint on its head).
merge_checks() {
    local slug=$1 sha=$2 runs bad missing
    runs=$(gh api --paginate "repos/$slug/commits/$sha/check-runs?per_page=100") ||
        die "cannot read the check runs on $sha" "ak ci --once"
    runs=$(jq -cs "{check_runs: ($CI_LATEST)}" <<<"$runs")
    bad=$(jq -rs '[.[].check_runs[]
        | (if .conclusion != null or .status == "completed" then (.conclusion // "none") else .status end) as $s
        | select($s != "success" and $s != "neutral" and $s != "skipped")
        | "\(.name)=\($s)"] | .[:5] | join(" ")' <<<"$runs")
    [[ $(jq -s '[.[].check_runs[]] | length' <<<"$runs") -gt 0 ]] || die "no check runs on $sha yet" "ak ci --once"
    [[ -z $bad ]] || die "checks are not green on $sha: $bad" "ak ci --once"
    missing=$(ci_missing "$(jq -cs '[.[].check_runs[] | {raw: .name, conclusion: .conclusion,
        done: (.conclusion != null or .status == "completed")}]' <<<"$runs")")
    [[ -z $missing ]] || die "checks are not green on $sha: missing=$missing" "ak ci --once"
}

# merge_threads SLUG N: refuse while the PR has unresolved review threads; bots post them as their checks finish
# (a field root went to merge a PR carrying two unresolved code-quality threads).
merge_threads() {
    local list
    list=$(threads_open "$1" "$2") || die "cannot read the review threads on PR #$2" "gh auth status"
    [[ -z $list ]] || die "PR #$2 has $(grep -c . <<<"$list") unresolved review threads ($(threads_summary "$list"))" \
        "ak pr-plan --pr $2"
}

# merge_reviewed SLUG N SHA BASE: refuse unless the PR's newest receipt records a completed review of SHA, or of a
# commit SHA left only through merges git makes from their parents alone (a base update, a parent merged in). A review
# the reviewer could not run posted a receipt too, its collect line said ci=green, and the PR merged with no review; a
# PR never planned merged the same way. A head past its receipt is fetched and its commits beyond BASE checked
# themselves: who a commit says made it can be forged, and a merge made by hand can carry any change.
merge_reviewed() {
    local slug=$1 n=$2 sha=$3 base=$4 last head review list commit loose='' fix="ak pr-plan --pr $2"
    last=$(receipt_latest "$slug" "$n") || die "cannot read the receipt on PR #$n" "gh auth status"
    [[ -n $last ]] || die "PR #$n has no ak receipt, so no adversarial review of it is recorded" "$fix"
    head=${last%%$'\t'*}
    review=${last#*$'\t'}
    # The recorded value is compared as written and reduced to plain characters only to be printed: reduced first,
    # `d!one` read as done.
    if [[ $review != "done" ]]; then
        review=${review//[^A-Za-z0-9: _.-]/}
        die "the receipt on PR #$n records review=${review:0:60}, not a completed review" "$fix"
    fi
    [[ $head != "$sha" ]] || return 0
    [[ $head =~ ^[0-9a-f]{40,64}$ ]] || die "the receipt on PR #$n names no commit" "$fix"
    git fetch -q origin "$sha" "+refs/heads/$base:refs/remotes/origin/$base" 2>/dev/null ||
        die "cannot fetch ${sha:0:12} to see what the receipt on PR #$n covers" "git fetch origin $sha"
    git merge-base --is-ancestor "$head" "$sha" 2>/dev/null ||
        die "the receipt on PR #$n reviews ${head:0:12}, which its head ${sha:0:12} does not hold" "$fix"
    list=$(git rev-list "$head..$sha" "^origin/$base") || die "cannot list the commits of PR #$n since ${head:0:12}" "$fix"
    while IFS= read -r commit; do
        [[ -z $commit ]] || review_merge_clean "$commit" || loose+="${loose:+ }${commit:0:12}"
    done <<<"$list"
    [[ -z $loose ]] || die "the receipt on PR #$n reviews ${head:0:12}; not covered: ${loose:0:120}" "$fix"
}

# merge_ready_checks SLUG N SHA: once the PR is ready, wait for every AGENT_READY_CHECKS name (comma list, off when
# empty) to succeed on SHA, then read the threads again. A review bot that starts on ready-for-review was cut off by
# the merge that followed at once (29 of 75 sampled PRs: its check ended cancelled a minute after the PR closed), so
# its findings never existed to answer. The names are required the way AGENT_REQUIRED_CHECKS names are, but only now:
# on a draft such a check is skipped.
merge_ready_checks() {
    local ready
    ready=$(cfg AGENT_READY_CHECKS)
    [[ -n $ready ]] || return 0
    (
        AGENT_REQUIRED_CHECKS="$(cfg AGENT_REQUIRED_CHECKS),$ready"
        export AGENT_REQUIRED_CHECKS
        ci_wait "$3" "${AK_MERGE_CI_TIMEOUT:-1800}" 0 >/dev/null
        merge_checks "$1" "$3"
    ) || exit 1
    merge_threads "$1" "$2"
}

# merge_q VALUE: VALUE shell-quoted, so a branch name in a printed fix hint cannot become executable text.
merge_q() { printf '%q' "$1"; }

# merge_parent SLUG N BASE: refuse while BASE is an open PR's head; retarget to the parent's base once it merged.
merge_parent() {
    local slug=$1 n=$2 base=$3 owner=${1%%/*} open parent
    [[ $base != "$(base_branch)" ]] || return 0
    open=$(gh api -X GET "repos/$slug/pulls" -f state=open -f "head=$owner:$base" -F per_page=100 | jq -r '.[0].number // empty') ||
        die "cannot list PRs with head $base" "gh api -X GET repos/$slug/pulls -f state=open -f $(merge_q "head=$owner:$base")"
    [[ -z $open ]] || die "PR #$n is based on #$open's branch $base" "ak merge --pr $open"
    parent=$(gh api -X GET "repos/$slug/pulls" -f state=closed -f "head=$owner:$base" -F per_page=100 |
        jq -r '[.[] | select(.merged_at != null)][0].base.ref // empty') ||
        die "cannot list PRs with head $base" "gh api -X GET repos/$slug/pulls -f state=closed -f $(merge_q "head=$owner:$base")"
    [[ -n $parent ]] || { merge_orphan_base "$slug" "$n" "$base"; return 0; }
    # Take the parent's final branch (its review fixes included) before leaving it: the child was built on the
    # parent's first commit, and resolving it against the squash on main kept the parent's old bug
    # (PR bench 2026-10-01: #174 reintroduced the undo bug #173 had fixed).
    local head out
    head=$(gh api "repos/$slug/pulls/$n" | jq -r .head.ref) || die "cannot read PR #$n" "gh api repos/$slug/pulls/$n"
    if ! out=$(gh api "repos/$slug/merges" -f "base=$head" -f "head=$base" \
        -f "commit_message=merge: $base into $head" 2>&1); then
        [[ $out == *[Cc]onflict* ]] || die "cannot merge $base into $head: ${out:0:160}" "gh api repos/$slug/merges -f $(merge_q "base=$head") -f $(merge_q "head=$base")"
    fi
    gh api -X PATCH "repos/$slug/pulls/$n" -f "base=$parent" >/dev/null ||
        die "cannot retarget PR #$n to $parent" "gh api -X PATCH repos/$slug/pulls/$n -f $(merge_q "base=$parent")"
    # The merged parent's branch has served its last child once no open PR is based on it.
    if [[ -z $(gh api -X GET "repos/$slug/pulls" -f state=open -f "base=$base" -F per_page=1 | jq -r '.[0].number // empty') ]]; then
        gh api -X DELETE "repos/$slug/git/refs/heads/$base" >/dev/null 2>&1 || true
    fi
}

# merge_orphan_base SLUG N BASE: a base branch with no PR (its issue parked or never shipped). Merging there would land
# the PR in that branch, not the default one (a field merge squashed a docs PR into a parked issue's empty branch).
# An empty base is retargeted to the default branch; a base carrying unmerged work refuses.
merge_orphan_base() {
    local slug=$1 n=$2 base=$3 default ahead
    default=$(base_branch)
    ahead=$(gh api "repos/$slug/compare/$default...$base" --jq .ahead_by) ||
        die "cannot compare $base with $default" "gh api repos/$slug/compare/$(merge_q "$default...$base")"
    [[ $ahead == 0 ]] ||
        die "PR #$n is based on $base, which has no PR and $ahead commits not on $default" "ship the issue behind $base first"
    gh api -X PATCH "repos/$slug/pulls/$n" -f "base=$default" >/dev/null ||
        die "cannot retarget PR #$n to $default" "gh api -X PATCH repos/$slug/pulls/$n -f $(merge_q "base=$default")"
}

# merge_worktree REF: the main checkout's worktree for REF, made current with origin by worktree_for_branch, or nothing.
merge_worktree() {
    local root
    root=$(main_root)
    git -C "$root" worktree list --porcelain | grep -xF "branch refs/heads/$1" >/dev/null || return 0
    git -C "$root" fetch -q origin "+refs/heads/$1:refs/remotes/origin/$1" 2>/dev/null ||
        die "cannot fetch $1" "git fetch origin $1"
    worktree_for_branch "$root" "$(pr_plan_worktree_dir "$root")" "$1"
}

# merge_state SLUG N JSON: the PR's mergeable_state once GitHub has computed it (`mergeable` is null meanwhile), polled
# for up to AK_MERGE_UPDATE_WAIT seconds; "unknown" if it never settles, which merges the checked head and leaves any
# refusal to GitHub. A false `mergeable` is a conflict whatever the state says.
merge_state() {
    local slug=$1 n=$2 json=$3 i
    for ((i = 0; ; i += 5)); do
        [[ $(jq -r '.mergeable | tostring' <<<"$json") != null ]] && break
        ((i < ${AK_MERGE_UPDATE_WAIT:-120})) || { printf 'unknown\n'; return 0; }
        sleep 5
        json=$(gh api "repos/$slug/pulls/$n") || { printf 'unknown\n'; return 0; }
    done
    if [[ $(jq -r .mergeable <<<"$json") == false ]]; then printf 'dirty\n'; else jq -r '.mergeable_state // "unknown"' <<<"$json"; fi
}

# merge_update SLUG N JSON: prints the head sha to merge, updating the head from its base only when that is needed.
# A conflict (mergeable false, state dirty) goes back to the PR's worker (bench 2026-10-01: #112 hit "merge conflicts"
# after #111). A head GitHub reports `behind` (strict "require branches to be up to date" protection) is updated and
# the new head awaited. Any other state merges the head as checked: a needless update-branch gives a green, reviewed PR
# a new head, which reruns CI (20-40 minutes in a field run) and voids the receipt, on nearly every merge of a stack.
merge_update() {
    local slug=$1 n=$2 json=$3 sha base out wt i state
    sha=$(jq -r .head.sha <<<"$json")
    base=$(jq -r .base.ref <<<"$json")
    state=$(merge_state "$slug" "$n" "$json")
    [[ $state == dirty || $state == behind ]] || { printf '%s\n' "$sha"; return 0; }
    if [[ $state == dirty ]]; then
        out=conflict
    elif out=$(gh api -X PUT "repos/$slug/pulls/$n/update-branch" -f "expected_head_sha=$sha" 2>&1); then
        for ((i = 0; i < ${AK_MERGE_UPDATE_WAIT:-120}; i += 5)); do
            json=$(gh api "repos/$slug/pulls/$n") || break
            [[ $(jq -r .head.sha <<<"$json") == "$sha" ]] || { jq -r .head.sha <<<"$json"; return 0; }
            sleep 5
        done
        die "PR #$n is updating from $base; its new head has no checks yet" "ak merge --pr $n"
    fi
    case $out in
        *[Nn]o\ new\ commits* | *up\ to\ date* | *already*) printf '%s\n' "$sha"; return 0 ;;
        *[Cc]onflict*) ;;
        *) die "cannot update PR #$n from $base: ${out:0:160}" "gh api -X PUT repos/$slug/pulls/$n/update-branch" ;;
    esac
    wt=$(merge_worktree "$(jq -r .head.ref <<<"$json")") || exit $?
    # A prompt the branch tracks is its author's text, not ak's: the fast-forward above must not turn it into a worker prompt.
    [[ -n $wt && -f $wt/.ak/prompt.md && -z $(git -C "$wt" ls-files -- .ak/prompt.md) ]] ||
        die "PR #$n conflicts with $base and has no ak worktree here" "ak pr-plan --pr $n"
    printf 'origin/%s\n' "$base" >"$wt/.ak/resolve"
    printf '%s\n' "$base" >"$wt/.ak/base"
    rm -f -- "$wt/.ak/result"
    printf 'resolve pr=%s conflicts-with=%s\n' "$n" "$base"
    printf 'spawn pr=%s cwd=%s prompt=%s/.ak/prompt.md model=%s effort=%s name=%s\n' "$n" "$wt" "$wt" \
        "$(worker_model)" "$(cfg AGENT_WORKER_EFFORT medium)" "$(worker_name pr "$n" "$wt")"
    return 3
}

# merge_branch SLUG JSON: hand every open PR stacked on the merged head branch to the merged PR's base, then delete the
# head branch and confirm it is gone. Each stacked PR first gets the branch's final state (its review fixes) merged in.
# A field stack left merged branches behind as "kept (base of #N)", and a later merge landed a PR in one of them.
# Retargeting before the delete keeps the stack open; one API delete closed a stacked PR instead of retargeting it.
merge_branch() {
    local slug=$1 json=$2 ref base deps dep head moved=''
    ref=$(jq -r .head.ref <<<"$json")
    base=$(jq -r .base.ref <<<"$json")
    local repo
    repo=$(jq -r '.head.repo.full_name // ""' <<<"$json")
    if [[ ${repo,,} != "${slug,,}" ]]; then
        printf 'kept (fork)\n'
        return 0
    fi
    deps=$(gh api -X GET "repos/$slug/pulls" -f state=open -f "base=$ref" -F per_page=100 | jq -r '.[] | "\(.number)\t\(.head.ref)"') ||
        { printf 'kept (cannot list dependents)\n'; return 0; }
    while IFS=$'\t' read -r dep head; do
        [[ -n $dep ]] || continue
        # A conflict here is resolved when that PR's own ak merge updates it from its new base.
        gh api "repos/$slug/merges" -f "base=$head" -f "head=$ref" -f "commit_message=merge: $ref into $head" >/dev/null 2>&1 || true
        gh api -X PATCH "repos/$slug/pulls/$dep" -f "base=$base" >/dev/null 2>&1 ||
            { printf 'kept (cannot retarget #%s; fix: gh api -X PATCH repos/%s/pulls/%s -f %s)\n' "$dep" "$slug" "$dep" "$(merge_q "base=$base")"; return 0; }
        moved+="${moved:+,}#$dep"
    done <<<"$deps"
    gh api -X DELETE "repos/$slug/git/refs/heads/$ref" >/dev/null 2>&1 || true
    if gh api "repos/$slug/git/ref/heads/$ref" >/dev/null 2>&1; then
        printf 'kept (delete failed; fix: gh api -X DELETE repos/%s/git/refs/heads/%s)\n' "$slug" "$(merge_q "$ref")"
    else
        printf 'deleted%s\n' "${moved:+ (retargeted $moved to $base)}"
    fi
}

# merge_method SLUG JSON: `merge` while an open PR is based on the PR's head branch, so the base carries the commits
# the child already has (field run 2026-10-05: every child went dirty the moment its parent squash-merged, costing a
# resolve worker and a second CI round per link); `squash` otherwise. AGENT_MERGE_METHOD=squash|merge forces one
# method everywhere. A fork's head is not a branch here; the ref goes in as an encoded field, so any valid branch name lists.
merge_forced() {
    local forced
    forced=$(cfg AGENT_MERGE_METHOD '')
    case $forced in
        squash | merge | '') printf '%s\n' "$forced" ;;
        *) die "AGENT_MERGE_METHOD=$forced is not squash or merge" "unset AGENT_MERGE_METHOD or set it to squash or merge" ;;
    esac
}

merge_method() {
    local slug=$1 json=$2 n=$3 forced ref dep repo
    forced=$(merge_forced) || return $?
    [[ -z $forced ]] || { printf '%s\n' "$forced"; return 0; }
    repo=$(jq -r '.head.repo.full_name // ""' <<<"$json")
    [[ ${repo,,} == "${slug,,}" ]] || { printf 'squash\n'; return 0; }
    ref=$(jq -r .head.ref <<<"$json")
    if ! dep=$(gh api -X GET "repos/$slug/pulls" -f state=open -f "base=$ref" -F per_page=1 2>/dev/null | jq -r '.[0].number // empty'); then
        die "cannot list PRs based on $ref; not merging" "ak merge --pr $n"
    fi
    if [[ -n $dep ]]; then printf 'merge\n'; else printf 'squash\n'; fi
}

# merge_lock N: one ak merge per PR at a time; a second caller waits, then sees the first one's result
# (bench 2026-10-01: two parallel merges of #136 respawned a worker for a PR that had just merged).
merge_lock() {
    local dir waited=0
    dir="$(main_root)/.ak/locks/merge-$1"
    mkdir -p -- "$(dirname -- "$dir")"
    until mkdir -- "$dir" 2>/dev/null; do
        ((waited < ${AK_MERGE_LOCK_WAIT:-900})) ||
            die "another ak merge is working on PR #$1" "rmdir $dir   # only if no ak merge is running"
        sleep 2
        waited=$((waited + 2))
    done
    # shellcheck disable=SC2064 # expand now: the lock path is fixed for this process
    trap "rmdir -- '$dir' 2>/dev/null" EXIT
}

# merge_order SLUG N...: the PR numbers with every PR after the one whose branch it is based on. The root used to learn
# a stack's order from refusals, one `fix: ak merge --pr M` and one turn per link.
merge_order() {
    local slug=$1 n rows=''
    shift
    for n in "$@"; do
        rows+=$(gh api "repos/$slug/pulls/$n" | jq -c '{n: .number, head: .head.ref, base: .base.ref}')$'\n' ||
            die "cannot read PR #$n" "gh api repos/$slug/pulls/$n"
    done
    jq -rs 'def order: if length == 0 then empty else
            [.[].head] as $heads | map(select(.base as $b | $heads | index($b) | not)) as $free
            | if ($free | length) == 0 then .[].n
              else $free[].n, (map(select(.base as $b | $heads | index($b))) | order) end end;
        order' <<<"$rows"
}

cmd_main() {
    local -a prs=()
    while (($#)); do
        [[ $1 == --pr && ${2:-} =~ ^[0-9]+$ ]] || usage_die "usage: ak merge --pr N [--pr N]..."
        [[ " ${prs[*]} " == *" $2 "* ]] || prs+=("$2")
        shift 2
    done
    ((${#prs[@]} > 0)) || usage_die "usage: ak merge --pr N [--pr N]..."
    merge_forced >/dev/null || exit $?
    if ((${#prs[@]} == 1)); then
        merge_one "${prs[0]}"
        return
    fi
    # Each PR merges or refuses on its own lines; a refused parent's children then refuse naming it. Exit 3 when any
    # PR printed a spawn line, else 1 when any was refused.
    local n rc=0 one order
    order=$(merge_order "$(slug)" "${prs[@]}") || exit 1
    for n in $order; do
        one=0
        (merge_one "$n") || one=$?
        ((one != 3)) || rc=3
        ((one == 0 || rc == 3)) || rc=1
    done
    return "$rc"
}

# merge_recheck SLUG N SHA BASE: the checks a head must pass before it merges.
merge_recheck() {
    merge_reviewed "$1" "$2" "$3" "$4"
    ci_wait "$3" "${AK_MERGE_CI_TIMEOUT:-1800}" 0 >/dev/null
    merge_checks "$1" "$3"
    merge_threads "$1" "$2"
}

merge_one() {
    local n=$1 slug json sha method merged checked
    merge_lock "$n"
    slug=$(slug)
    json=$(gh api "repos/$slug/pulls/$n") || die "cannot read PR #$n" "gh api repos/$slug/pulls/$n"
    if [[ $(jq -r .merged <<<"$json") == true ]]; then
        printf 'merged pr=%s sha=%s already\n' "$n" "$(jq -r .merge_commit_sha <<<"$json")"
        return 0
    fi
    [[ $(jq -r .state <<<"$json") == open ]] || die "PR #$n is closed" "gh pr reopen $n --repo $slug"
    checked=$(jq -r .head.sha <<<"$json")
    merge_reviewed "$slug" "$n" "$checked" "$(jq -r .base.ref <<<"$json")"
    # Checks still running on a green-collected PR are waited for, not refused (PR bench 2026-10-01: #150).
    ci_wait "$(jq -r .head.sha <<<"$json")" "${AK_MERGE_CI_TIMEOUT:-1800}" 0 >/dev/null
    merge_checks "$slug" "$(jq -r .head.sha <<<"$json")"
    merge_threads "$slug" "$n"
    merge_parent "$slug" "$n" "$(jq -r .base.ref <<<"$json")"
    # GitHub reports a draft as `draft`, never `behind`: a draft is marked ready first and its head updated on a second pass.
    local rc pass
    for pass in 1 2; do
        json=$(gh api "repos/$slug/pulls/$n") || die "cannot read PR #$n" "gh api repos/$slug/pulls/$n"
        rc=0
        sha=$(merge_update "$slug" "$n" "$json") || rc=$?
        if ((rc == 3)); then printf '%s\n' "$sha"; exit 3; fi
        ((rc == 0)) || exit "$rc"
        if [[ $sha != "$checked" ]]; then
            # The head moved since it was checked (the base or a parent merged in, or a push landed during the CI wait):
            # the head that merges is reviewed and green itself, never the one read at the start.
            merge_recheck "$slug" "$n" "$sha" "$(jq -r .base.ref <<<"$json")"
            checked=$sha
        fi
        [[ $pass == 1 && $(jq -r .draft <<<"$json") == true ]] || break
        gh pr ready "$n" --repo "$slug" >/dev/null || die "cannot mark PR #$n ready" "gh pr ready $n --repo $slug"
    done
    merge_ready_checks "$slug" "$n" "$sha"
    method=$(merge_method "$slug" "$json" "$n") || exit $?
    merged=$(gh api -X PUT "repos/$slug/pulls/$n/merge" -f "merge_method=$method" -f "sha=$sha" | jq -r '.sha // empty') ||
        die "GitHub refused to merge PR #$n at $sha" "gh api repos/$slug/pulls/$n --jq .mergeable_state"
    [[ -n $merged ]] || die "the merge of PR #$n returned no sha" "gh api repos/$slug/pulls/$n --jq .merge_commit_sha"
    printf 'merged pr=%s sha=%s method=%s branch=%s\n' "$n" "$merged" "$method" "$(merge_branch "$slug" "$json")"
}
