# shellcheck shell=bash
# ak ship: commit with the harness trailer, push, and open the draft PR when none exists.

BANNER='This was written agentically; verify its assertions:'

# The attribution line that closes every body this kit posts.
attribution() {
    local name
    name=$(trailer)
    printf '🤖 Co-authored by the %s agent.\n' "${name%% <*}"
}

# ship_pr_find: prints "NUMBER URL" for the open PR from the current branch, or nothing.
ship_pr_find() {
    local repo branch json
    repo=$(slug)
    branch=$(git branch --show-current)
    json=$(gh api "repos/$repo/pulls?head=${repo%%/*}:$branch&state=open") ||
        die "could not list pull requests for $branch" "gh auth status"
    jq -r 'if length > 0 then "\(.[0].number) \(.[0].html_url)" else empty end' <<<"$json"
}

# ship_refuse_empty BASE: refuse a branch whose merge-base diff is empty. The cause is not always work that already
# landed (a reverted change and empty commits look the same), and an open PR from the branch keeps its old remote head,
# so the refusal names that PR and says to close it. The PR lookup is read-only: nothing is pushed, created or edited.
ship_refuse_empty() {
    local base=$1 pr
    pr=$(ship_pr_find)
    if [[ -n $pr ]]; then
        die "nothing to ship: the branch changes nothing against origin/$base (its merge-base diff is empty), and open PR #${pr%% *} (${pr#* }) is still mergeable" \
            "gh pr close ${pr%% *} (its remote head still has the withdrawn change), then ak park --reason '…' if the work is already on $base"
    fi
    die "nothing to ship: the branch changes nothing against origin/$base (its merge-base diff is empty)" \
        "if the work is already on $base: ak park --reason '…'; otherwise commit the change first"
}

# ship_merged_pr BRANCH: the URL of an already merged PR from BRANCH, or nothing.
ship_merged_pr() {
    local repo
    repo=$(slug)
    gh api "repos/$repo/pulls?head=${repo%%/*}:$1&state=closed&per_page=10" |
        jq -r '[.[] | select(.merged_at != null)][0].html_url // empty'
}

ship_title() {
    local file line
    file="$(ak_dir)/issue.md"
    if [[ -f $file ]]; then
        line=$(grep -m1 -E '^title: ' "$file" || grep -m1 -E '^# ' "$file" || true)
        line=${line#title: }
        line=${line#\# }
        [[ -z $line ]] || { printf '%s\n' "$line"; return 0; }
    fi
    git log -1 --format=%s
}

# ship_body_check FILE: refuse a PR description a person cannot follow. Field PR bodies packed every change into one
# sentence of abstractions under "Why/What", and the operator rewrote each by hand. The sections give the reader the
# problem first; the length cap turns a sentence that lists five changes into bullets.
ship_body_check() {
    local file=$1 heading missing=() long found max=${AK_BODY_SENTENCE_WORDS:-45}
    for heading in 'The problem' 'What changed' 'Tests'; do
        awk '/^[[:space:]]*```/ { fence = !fence } !fence' "$file" |
            grep -qixE "##[[:space:]]+${heading}[[:space:]]*" || missing+=("## $heading")
    done
    ((${#missing[@]} == 0)) || die "the PR description lacks: $(printf '%s, ' "${missing[@]}" | sed 's/, $//')" \
        "add the sections to $file as step 3 of your playbook describes, then run ak ship again"
    # Two things field descriptions still carried: the Tests section ended in a pasted 330-character command and
    # `ak verify` status words (a later one moved them under "## Verification"), and a change was explained as
    # "required for Packet 7", a label from the issue's plan.
    found=$(awk '
        /^[[:space:]]*```/ { fence = !fence; next }
        fence { next }
        /^ ? ? ?##[[:space:]]/ {
            heading = $0
            gsub(/^ *##[[:space:]]+|[[:space:]]+#*[[:space:]]*$/, "", heading)
            section = tolower(heading)
        }
        section ~ /^(tests?|testing|verification|verify|checks?|validation)$/ {
            span = 0
            for (rest = $0; match(rest, /`[^`]*`/); rest = substr(rest, RSTART + RLENGTH)) if (RLENGTH > 100) span = 1
            if (span || /(oracle|verify)=[a-z]+/) { print "log\t" heading "\t" substr($0, 1, 60); exit }
        }
        section != "still to do" {
            gsub(/`[^`]*`/, "")
            # A whole label only: "SubTask 3" and "Task 3D" are other words.
            line = " " $0 " "
            if (match(line, /[^A-Za-z0-9](Packet|Task|Phase|Wave|Slice|Milestone|Workstream|Sprint) [0-9]+[^A-Za-z0-9]/)) {
                print "label\t" substr(line, RSTART + 1, RLENGTH - 2)
                exit
            }
        }' "$file")
    case $found in
        log*) found=${found#*$'\t'}
            die "the ## ${found%%$'\t'*} section carries run output, starting: ${found#*$'\t'}" \
            "say there what each test file proves and drop commands and status lines from $file, then run ak ship again" ;;
        label*) die "the PR description names \"${found#*$'\t'}\", a label from the issue or its plan that the reader has not seen" \
            "say what that part is in plain words in $file (a real product name goes in backticks), then run ak ship again" ;;
    esac
    # Longest sentence, outside fenced blocks; a list item or heading ends a sentence, and code spans count as one word.
    long=$(awk -v max="$max" '
        /^[[:space:]]*```/ { fence = !fence; next }
        fence { next }
        /^#/ { flush(); next }
        /^[[:space:]]*([-*+]|[0-9]+\.)[[:space:]]|^[[:space:]]*$/ { flush() }
        { gsub(/`[^`]*`/, "CODE"); buf = buf " " $0 }
        END { flush(); if (worst != "") print worst }
        function flush(   n, i, parts, words, w) {
            n = split(buf, parts, /[.!?:;]([[:space:]]|$)/)
            for (i = 1; i <= n; i++) {
                sub(/^[[:space:]]+/, "", parts[i])
                w = split(parts[i], words, /[[:space:]]+/)
                if (w > max && worst == "") worst = words[1] " " words[2] " " words[3] " " words[4] " " words[5]
            }
            buf = ""
        }' "$file")
    [[ -z $long ]] || die "the PR description has a sentence over $max words, starting: $long" \
        "split it into shorter sentences or one bullet per change in $file, then run ak ship again"
}

# closing_words and closing_ref N: the pieces of GitHub's closing-keyword syntax for issue N of this repository
# ("Closes #7", "fixed: #7", "resolves owner/repo#7", "close https://github.com/owner/repo/issues/7"). ship and
# receipt must read a body the way GitHub does, or a line they miss still closes the issue. N is digits only.
closing_words() {
    printf '%s' 'close[sd]?|fix(e[sd])?|resolve[sd]?'
}

closing_ref() {
    local repo
    [[ $1 =~ ^[0-9]+$ ]] || die "not an issue number: $1" "echo <number> > .ak/issue"
    # Only this repository's issue: owner/repo#N or a URL for another repository is someone else's issue N.
    repo=$(slug | sed 's/[^A-Za-z0-9_/-]/\\&/g')
    printf ':?[[:space:]]+(#%s|GH-%s|%s#%s|https?://(www\\.)?github\\.com/%s/issues/%s)' "$1" "$1" "$repo" "$1" "$repo" "$1"
}

# ship_body MESSAGE BODY_FILE: writes the PR body to .ak/pr-body.md and prints its path.
ship_body() {
    local message=$1 source=$2 out n ref
    n=$(issue_number)
    # Resolved before the body is written: a pattern that failed to build must stop ship, not read as "already closes".
    ref=$(closing_ref "$n") || exit 1
    out="$(ak_dir)/pr-body.md"
    {
        printf '%s\n\n' "$BANNER"
        if [[ -n $source ]]; then cat -- "$source"; else printf '%s\n' "$message"; fi
        # A worker that wrote its own closing line gets no second one (a field PR said "Closes #N" twice).
        [[ -n $source ]] && grep -qiE "(^|[^[:alnum:]])($(closing_words)|part of)$ref([^0-9]|\$)" -- "$source" ||
            printf '\nCloses #%s\n' "$n"
        printf '\n'
        attribution
    } >"$out"
    printf '%s\n' "$out"
}

# ship_changed_list BASE FILE: write every changed path (committed, staged, untracked) to FILE, NUL-separated and
# unique; fails when any of the three git commands does.
ship_changed_list() {
    (
        set -o pipefail
        { git -c core.quotePath=false diff --name-only -z --no-renames "refs/remotes/origin/$1...HEAD" &&
            git -c core.quotePath=false diff --name-only -z --no-renames HEAD &&
            git -c core.quotePath=false ls-files --others --exclude-standard -z; } 2>/dev/null |
            LC_ALL=C sort -z -u >"$2"
    )
}

# ship_handed: the "PARKED HEAD" pairs recorded for this worktree (hand_over) that lie below this HEAD, one per line.
# The record is a regular file in the main checkout, where the root's commands write it.
ship_handed() {
    local file parked handed
    file=$(handed_file "$(worktree_root)") || return 0
    [[ -f $file && ! -L $file ]] || return 0
    while read -r parked handed _ || [[ -n $parked ]]; do
        [[ $parked =~ ^[0-9a-f]{40,64}$ && $handed =~ ^[0-9a-f]{40,64}$ ]] || continue
        git merge-base --is-ancestor "$parked" "$handed" 2>/dev/null || continue
        git merge-base --is-ancestor "$handed" HEAD 2>/dev/null || continue
        printf '%s %s\n' "$parked" "$handed"
    done <"$file"
}

# ship_kept PATH PAIRS: did someone other than the worker commit PATH as it now stands? The newest pair that changed
# PATH between a collected park and the plan that followed decides: true when the worktree's copy is still the one
# that plan found. An older approved copy does not count, so rolling the file back is a change like any other. Commit
# ids and a literal pathspec, so no ref of a similar name and no pattern in a file name is read instead.
ship_kept() {
    local parked handed rc kept=1
    # Pairs come oldest first, so the last one that changed PATH is the one left standing.
    while read -r parked handed; do
        [[ -n $handed ]] || continue
        rc=0
        git diff --quiet "$parked" "$handed" -- ":(literal)$1" 2>/dev/null || rc=$?
        ((rc == 1)) || continue
        kept=1
        ! git diff --quiet "$handed" -- ":(literal)$1" 2>/dev/null || kept=0
    done <<<"$2"
    return "$kept"
}

# ship_protected: fills PROTECTED with the paths changed against origin/<base> (committed, staged, or untracked) that
# AGENT_PROTECTED_PATHS names, read as ak plan reads it: an entry with a glob character is a pattern; any other entry
# matches itself and every path under it; a leading ./ is dropped; `/`, `.`, `./` and an empty item protect nothing.
# Field workers committed .github/ and docs/adrs/ changes with --no-verify, and ship pushed them.
# The guard is on what the worker changed: a protected path committed between a collected park and the plan that
# followed it is the operator's answer to that park and is left out (ship_kept). A field issue needed a migration;
# after the operator committed it and planned the issue again, every later ship still refused the branch. Being on
# origin does not count (a worker can push by hand), and neither does what the worker committed before its park was
# collected.
ship_protected() {
    local base entries entry prefix path list fetch policy handed
    PROTECTED=()
    # cfg_file reads .agent/config.env from the main checkout (main_root) and ignores the environment: neither a worker
    # editing its worktree nor AGENT_PROTECTED_PATHS=... on the command line can replace the list it is guarded by.
    policy=$(cfg_file AGENT_PROTECTED_PATHS) || return $?
    IFS=$', \t' read -ra entries <<<"$policy"
    ((${#entries[@]})) || return 0
    base=$(work_base)
    printf -v fetch 'git fetch origin %q && ak ship --message '"'<message>'" "$base"
    list=$(mktemp) || die "cannot create a temporary file" "check TMPDIR"
    # Literal NUL-separated paths with no rename pairing: git's quoted form or a rename would hide a protected path.
    # Any failing listing (a base origin lacks, no merge base) refuses, so a failure never reads as "nothing changed".
    if ! ship_changed_list "$base" "$list"; then
        rm -f -- "$list"
        die "cannot list this branch's changes against origin/$base" "$fetch"
    fi
    while IFS= read -r -d '' path; do
        [[ -n $path ]] || continue
        for entry in "${entries[@]}"; do
            entry=${entry#./}
            [[ -n $entry && $entry != / && $entry != . ]] || continue
            prefix=${entry%/}/
            [[ $entry == *[*?[]* ]] && prefix=
            # shellcheck disable=SC2053
            [[ $path == $entry || (-n $prefix && $path == "$prefix"*) ]] || continue
            [[ -n ${handed+set} ]] || handed=$(ship_handed)
            ship_kept "$path" "$handed" || PROTECTED+=("$path")
            break
        done
    done <"$list"
    rm -f -- "$list"
}

# ship_refuse_protected: the refusal for PROTECTED, naming every path (five at most) so one park and one operator
# commit cover them all. A path is attacker-influenced text an agent may copy from the fix line: control characters
# are dropped, and the fix line carries each path shell-quoted.
ship_refuse_protected() {
    local path clean quoted names='' args='' more=$((${#PROTECTED[@]} - 5)) one='path' needs='needs'
    ((${#PROTECTED[@]} == 1)) || { one='paths' needs='need'; }
    for path in "${PROTECTED[@]:0:5}"; do
        clean=$(printf '%s' "$path" | tr -d '[:cntrl:]')
        printf -v quoted '%q' "$clean"
        names+="${names:+, }$clean" args+="${args:+ }$quoted"
    done
    ((more <= 0)) || { names+=" (+$more more)"; args+=" and $more more"; }
    die "protected $one in this change: $names" "ak park --reason \"protected $one $args $needs the operator's commit\""
}

ship_commit() {
    local message=$1
    git add -A
    git diff --cached --quiet && return 0
    git commit -q -m "$message" -m "Co-Authored-By: $(trailer)"
}

ship_push() {
    local branch=$1 log
    log="$(ak_dir)/logs/push.log"
    mkdir -p -- "$(dirname -- "$log")"
    git push -u origin HEAD >"$log" 2>&1 ||
        die "push of $branch was rejected: $(tail -n 1 -- "$log")" \
            "git pull --rebase origin $branch && ak ship --message '<message>'"
}

ship_create_pr() {
    local branch=$1 base=$2 body=$3 json
    json=$(gh api -X POST "repos/$(slug)/pulls" -f "title=$(ship_title)" -f "head=$branch" \
        -f "base=$base" -F draft=true -F "body=@$body") ||
        die "could not create the draft PR for $branch" "gh auth status"
    jq -r '"\(.number) \(.html_url)"' <<<"$json"
}

# ship_resolved: after a merge-down, HEAD must contain the base it conflicted with. A field resolver committed the base's
# changes by hand instead of merging, so the next update conflicted again and a second resolver was spawned.
ship_resolved() {
    local ref
    [[ -f .ak/resolve ]] || return 0
    ref=$(<.ak/resolve)
    git fetch -q origin "${ref#origin/}" ||
        die "cannot fetch ${ref#origin/} to check the merge-down" "git fetch origin ${ref#origin/}"
    git merge-base --is-ancestor "$ref" HEAD ||
        die "HEAD does not contain $ref yet: a merge-down must merge it, not copy its changes" "git merge $ref"
    rm -f -- .ak/resolve
}

# ship_verified MESSAGE: run ak verify unless it already passed on this exact tree; a failing verify ships nothing.
# Workers spent one turn on `ak verify` and the next on `ak ship` (bench 2026-10-27).
ship_verified() {
    local file tree rc=0 last
    file="$(ak_dir)/verified"
    tree=$(worktree_tree) || tree=''
    [[ -z $tree || ! -f $file || -L $file || $(<"$file") != "$tree" ]] || return 0
    # A worker whose ship ran a 90 s verify took it for a hung command and polled ps and sleep for ten turns
    # (bench 2026-10-29): say first that a verify is starting, how long the last one took, and to wait.
    last=$(cat -- "$(ak_dir)/verify-seconds" 2>/dev/null) || last=''
    [[ $last =~ ^[0-9]+$ && ! -L $(ak_dir)/verify-seconds ]] && last="; the last verify here took ~${last}s" || last=''
    printf 'ak ship: running ak verify first%s. This one command verifies, commits, pushes and ends with a pr= line: wait on it, without polling or inspecting processes.\n' "$last"
    "$AK_HOME/bin/ak" verify || rc=$?
    ((rc != 3)) || die "verify=env: the environment, not your change, failed; nothing was committed or pushed" "free space on the full filesystem verify named (clear what you own), then ak ship --message '$1'"
    ((rc == 0)) || die "verify failed; nothing was committed or pushed" "fix what ak verify printed, then ak ship --message '$1'"
}

cmd_main() {
    local message="" body_file="" branch base pr body board=""
    while (($#)); do
        case $1 in
            --message) message=${2:-}; shift 2 || usage_die "--message needs a value" ;;
            --body-file) body_file=${2:-}; shift 2 || usage_die "--body-file needs a value" ;;
            *) usage_die "unknown argument: $1" ;;
        esac
    done
    [[ -n $message ]] || usage_die "usage: ak ship --message M [--body-file F]"
    [[ -z $body_file || -f $body_file ]] || die "body file not found: $body_file" "ak ship --message '$message'"
    [[ -z $body_file ]] || body_file="$(cd -- "$(dirname -- "$body_file")" && pwd)/$(basename -- "$body_file")"
    [[ -z $body_file ]] || ship_body_check "$body_file"
    cd -- "$(worktree_root)" || exit 1
    branch=$(git branch --show-current)
    base=$(work_base)
    [[ -n $branch && $branch != "$base" ]] ||
        die "refusing to ship from the base branch ${branch:-(detached)}" "git checkout -b feat/issue-N"
    ship_protected ||
        die "cannot read the protected-path policy in $(main_root)/.agent/config.env" "fix the file's permissions, then ak ship --message '<message>'"
    ((${#PROTECTED[@]} == 0)) || ship_refuse_protected
    ship_verified "$message"
    ship_commit "$message"
    ship_resolved
    [[ -n $(git rev-list "origin/$base..HEAD" 2>/dev/null) ]] ||
        die "nothing to ship: HEAD has no commits ahead of origin/$base" "commit your change, then ak ship --message '$message'"
    # Commits ahead are not changes: a reused worktree merged the base and resolved to its side, so the merge commit
    # was "ahead" and ship opened PRs with 0 changed files (wrz-muze-server #1223, #1224). The merge-base diff is the
    # one GitHub shows for the PR: a two-dot diff turns non-empty as soon as the base moves on. This runs before the
    # push; the refusal only looks a PR up (read-only), so an open PR for the branch is never updated.
    # --ignore-submodules=none: diff.ignoreSubmodules=all or ignore=all in .gitmodules would hide a committed
    # submodule pointer update, and a valid change would be refused as empty.
    ! git diff --quiet --ignore-submodules=none "origin/$base...HEAD" || ship_refuse_empty "$base"
    ship_push "$branch"
    pr=$(ship_pr_find)
    if [[ -z $pr ]] && merged=$(ship_merged_pr "$branch") && [[ -n $merged ]]; then
        # This branch's PR already landed; a new PR for it would duplicate the merged work (bench 2026-10-01: #138).
        printf 'pr=%s merged already; nothing new to ship\n' "$merged"
        return 0
    fi
    if [[ -z $pr ]]; then
        body=$(ship_body "$message" "$body_file") || exit 1
        pr=$(ship_create_pr "$branch" "$base" "$body")
        board=$("$AK_HOME/bin/ak" board --issue "$(issue_number)" --status "In review" 2>/dev/null | head -n 1) || true
    fi
    printf 'pr=%s head=%s\n' "${pr#* }" "$(git rev-parse HEAD)"
    [[ -z ${board:-} ]] || printf '%s\n' "$board"
}
