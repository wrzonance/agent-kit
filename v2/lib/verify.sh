# shellcheck shell=bash
# ak verify [--full]: run the declared suites the diff touches, each in its own directory; CI stays the full gate.
#
# A suite AGENT_CMD_<NAME> runs when a changed path sits under its AGENT_RUNDIR_<NAME> (and runs there), or, with no
# rundir, when its command names a changed path's top-level directory (`pytest server/tests` for server/ changes).
# The repository's whole check (AGENT_CMD_VERIFY, else AGENT_CMD_TEST) runs only when no suite matched or with
# --full: a field run spent most of 58M tokens on five workers re-running a whole-repo check for one-area diffs.

# Paths changed against the work base, committed or not.
verify_changed_paths() {
    local base
    base=$(work_base)
    {
        git diff --name-only "origin/$base...HEAD" 2>/dev/null || true
        git diff --name-only HEAD
        git ls-files --others --exclude-standard
    } | LC_ALL=C sort -u
}

# Every NAME with an AGENT_CMD_NAME in the environment or config, minus the whole-repo and fix commands.
verify_suite_names() {
    local file name
    file="$(main_root)/.agent/config.env"
    {
        compgen -v AGENT_CMD_ || true
        [[ ! -f $file ]] || grep -oE '^AGENT_CMD_[A-Za-z0-9_]+' "$file" || true
    } | sed 's/^AGENT_CMD_//' | LC_ALL=C sort -u | while IFS= read -r name; do
        case $name in SETUP | VERIFY | TEST | TEST_FOCUS | *_FIX) continue ;; esac
        printf '%s\n' "$name"
    done
}

# verify_word_owns_top WORD TOP ROOT: does one normalized shell word begin with the root path component TOP?
verify_word_owns_top() {
    local word=$1 top=$2 repo_root=$3 value
    value=$word
    [[ $word == --*=* ]] && value=${word#*=}
    [[ -n $value ]] || return 1
    if [[ $value != /* ]]; then value="$repo_root/$value"; fi
    value=$(realpath -m --relative-to="$repo_root" -- "$value") || return 1
    [[ $value != .. && $value != ../* ]] || return 1
    [[ $value == "$top" || $value == "$top/"* ]]
}

# verify_command_owns_top COMMAND TOP ROOT: recognize shell word boundaries without evaluating command text.
verify_command_owns_top() {
    local command=$1 top=$2 repo_root=$3 char quote='' word='' matched=0 escaped=0 i
    for ((i = 0; i < ${#command}; i++)); do
        char=${command:i:1}
        if ((escaped)); then word+=$char; escaped=0; continue; fi
        if [[ $quote == "'" ]]; then
            if [[ $char == "'" ]]; then quote=''; else word+=$char; fi
            continue
        fi
        if [[ $quote == '"' ]]; then
            case $char in
                '"') quote='' ;;
                \\) escaped=1 ;;
                *) word+=$char ;;
            esac
            continue
        fi
        case $char in
            "'" | '"') quote=$char ;;
            \\) escaped=1 ;;
            ';' | '|' | '&' | '(' | ')' | '<' | '>' | $'\t' | $'\n' | ' ')
                verify_word_owns_top "$word" "$top" "$repo_root" && matched=1
                word=''
                ;;
            *) word+=$char ;;
        esac
    done
    ((escaped == 0)) && [[ -z $quote ]] || return 1
    verify_word_owns_top "$word" "$top" "$repo_root" && matched=1
    ((matched))
}

# verify_covers DIR COMMAND PATH: does this suite own PATH?
verify_covers() {
    local dir=$1 command=$2 path=$3 top repo_root
    while [[ $dir == ./* ]]; do dir=${dir#./}; done
    dir=${dir%/}
    if [[ -n $dir && $dir != . ]]; then
        [[ $path == "$dir"/* ]]
        return
    fi
    [[ $path == */* ]] || return 1
    top=${path%%/*}
    repo_root=$(worktree_root) || return 1
    verify_command_owns_top "$command" "$top" "$repo_root"
}

# verify_areas PATHS: the top-level directories (or root files) the changed paths sit in, one per line.
verify_areas() {
    [[ -n $1 ]] || return 0
    printf '%s\n' "$1" | awk -F/ '{ print $1 }' | LC_ALL=C sort -u
}

# verify_whole_cached COMMAND AREAS: did COMMAND already pass in this worktree for a superset of AREAS?
# .ak/verify-whole holds the command on its first line and the areas it passed for after it.
verify_whole_cached() {
    local file
    file="$(ak_dir)/verify-whole"
    [[ -f $file && -n $2 && $(head -n 1 -- "$file") == "$1" ]] || return 1
    [[ -z $(LC_ALL=C comm -23 <(printf '%s\n' "$2") <(tail -n +2 -- "$file" | LC_ALL=C sort -u)) ]]
}

verify_skips() {
    local logs=$1
    shift
    (($# == 0)) && return 0
    (cd -- "$logs" && cat -- "$@") | sed -nE 's/^SKIP ([^ ]+).*/\1/p' | LC_ALL=C sort -u | paste -sd, -
}

# verify_whole FULL: the repository's whole check, or nothing. Prints "NAME<TAB>COMMAND". With FULL, AGENT_CMD_TEST
# comes first: a field repository set VERIFY to its fast check and TEST to the full gate, and --full never ran it.
verify_whole() {
    local full=${1:-0} verify_cmd test_cmd
    verify_cmd=$(cfg AGENT_CMD_VERIFY)
    test_cmd=$(cfg AGENT_CMD_TEST)
    if ((full)) && [[ -n $test_cmd ]]; then
        printf 'test\t%s\n' "$test_cmd"
    elif [[ -n $verify_cmd ]]; then
        printf 'verify\t%s\n' "$verify_cmd"
    elif [[ -n $test_cmd ]]; then
        printf 'test\t%s\n' "$test_cmd"
    fi
}

# verify_record RC: a pass records the tree it passed on in .ak/verified, so ak ship need not run verify again; any
# other result removes the record.
verify_record() {
    local file tree
    file="$(ak_dir)/verified"
    rm -f -- "$file"
    (($1 == 0)) || return 0
    tree=$(worktree_tree) || return 0
    printf '%s\n' "$tree" >"$file"
}

# verify_env_check: the filesystem under .ak (where each run's TMPDIR lives) needs room, or the run says so as
# verify=env: a full tmpfs failed every verify in a field run for reasons that had nothing to do with the change.
verify_env_check() {
    local min free mount log
    min=$(cfg AGENT_VERIFY_MIN_FREE_MB 512)
    log="$(ak_dir)/logs/verify.log"
    read -r free mount < <(df -Pk -- "$(ak_dir)" | awk 'NR == 2 { print $4, $6 }') || return 0
    [[ $free =~ ^[0-9]+$ ]] && ((free / 1024 < min)) || return 0
    mkdir -p -- "${log%/*}"
    printf 'verify=env\nenvironment: %s has %d MB free, %d MB needed: free space on %s, then run ak verify again\n' \
        "$mount" $((free / 1024)) "$min" "$mount" | tee -- "$log"
    return 1
}

cmd_main() {
    local full=0 name command dir changed path out="" rc=0 skipped whole uncovered=() owned areas cached=0
    local start=$SECONDS
    local -a ran=() suites=()
    case ${1:-} in --full) full=1 ;; '') ;; *) usage_die "usage: ak verify [--full]" ;; esac
    cd -- "$(worktree_root)" || exit 1
    changed=$(verify_changed_paths)
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        command=$(cfg "AGENT_CMD_$name")
        dir=$(cfg "AGENT_RUNDIR_$name")
        [[ -n $command ]] || continue
        while IFS= read -r path; do
            [[ -n $path ]] && verify_covers "$dir" "$command" "$path" && { suites+=("$name"); break; }
        done < <(printf '%s\n' "$changed")
    done < <(verify_suite_names)
    while IFS= read -r path; do
        [[ -n $path ]] || continue
        owned=0
        for name in "${suites[@]}"; do
            verify_covers "$(cfg "AGENT_RUNDIR_$name")" "$(cfg "AGENT_CMD_$name")" "$path" && { owned=1; break; }
        done
        ((owned)) || uncovered+=("$path")
    done < <(printf '%s\n' "$changed")
    whole=$(verify_whole "$full")
    areas=$(verify_areas "$changed")
    if [[ -n $whole || ${#suites[@]} -gt 0 ]]; then
        verify_env_check || { verify_record 1; return 3; }
        mkdir -p -- "$(ak_dir)/tmp" || die "cannot create $(ak_dir)/tmp" "check permissions on $(ak_dir)"
        verify_store=$(mktemp -d -- "$(ak_dir)/tmp/v.XXXXXX") || die "cannot create a scratch directory under $(ak_dir)/tmp" "free disk space or fix permissions on $(ak_dir)/tmp"
        # Tests bind Unix sockets under TMPDIR and sun_path holds 107 bytes: a deep worktree made a field run's test
        # host socket 170 bytes. A short /tmp link names the store; the files stay on disk under .ak/tmp.
        verify_link=""
        trap 'rm -rf -- "$verify_store" ${verify_link:+"$verify_link"}' EXIT
        if ! verify_link=$(mktemp -d -- /tmp/ak.XXXXXX) || ! ln -s -- "$verify_store" "$verify_link/t"; then
            die "cannot create a short temp link under /tmp" "fix permissions on /tmp"
        fi
        TMPDIR="$verify_link/t"
        # The ceiling keeps git from finding this checkout when a test makes a plain temp dir under TMPDIR.
        GIT_CEILING_DIRECTORIES="$(cd -- "$(ak_dir)/tmp" && pwd -P)${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
        export TMPDIR GIT_CEILING_DIRECTORIES
    fi
    if [[ -n $whole ]] && ((full || ${#suites[@]} == 0)); then
        if ((!full)) && verify_whole_cached "${whole#*$'\t'}" "$areas"; then
            # A re-verify after review fixes re-ran a 12-minute whole check for the same areas in a field run;
            # CI repeats it on every push anyway.
            out+="cached ${whole%%$'\t'*}: passed earlier for these areas ($(paste -sd, - <<<"$areas"))"$'\n'
            cached=1
        elif out+=$(run_logged "${whole%%$'\t'*}" "${whole#*$'\t'}")$'\n'; then
            printf '%s\n%s\n' "${whole#*$'\t'}" "$areas" >"$(ak_dir)/verify-whole"
            ran+=("${whole%%$'\t'*}.log")
        else
            rc=1
            rm -f -- "$(ak_dir)/verify-whole"
            ran+=("${whole%%$'\t'*}.log")
        fi
    fi
    for name in "${suites[@]}"; do
        dir=$(cfg "AGENT_RUNDIR_$name")
        out+=$(run_logged "${name,,}" "$(cfg "AGENT_CMD_$name")" "${dir:-.}")$'\n' || rc=1
        ran+=("${name,,}.log")
    done
    if ((${#ran[@]} == 0 && !cached)); then
        verify_record 0
        printf 'verify=none oracle=ci\n'
        return 0
    fi
    skipped=$(verify_skips "$(ak_dir)/logs" "${ran[@]}")
    ((rc)) && printf 'verify=fail\n' || printf 'verify=pass\n'
    printf '%s' "$out"
    [[ -z $skipped ]] || printf 'skipped=%s\n' "$skipped"
    if ((${#suites[@]} > 0 && ! full && ${#uncovered[@]} > 0)); then
        printf 'uncovered=%s%s\n' "$(printf '%s\n' "${uncovered[@]:0:3}" | paste -sd, -)" \
            "$( ((${#uncovered[@]} > 3)) && printf ' (+%d)' $((${#uncovered[@]} - 3)))"
    fi
    if [[ -n $skipped ]] || ((cached || (${#suites[@]} > 0 && !full))); then printf 'oracle=ci\n'; fi
    # How long the suites took: ak ship names it when it runs verify, so a worker knows how long to wait.
    if ((${#ran[@]} > 0)); then
        rm -f -- "$(ak_dir)/verify-seconds"
        printf '%s\n' "$((SECONDS - start))" >"$(ak_dir)/verify-seconds"
    fi
    verify_record "$rc"
    return "$rc"
}
