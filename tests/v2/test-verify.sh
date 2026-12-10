#!/usr/bin/env bash
# ak verify: the declared suites the diff touches, each in its own directory; the whole-repo check only as a fallback.
TEST_NAME=v2-verify
# shellcheck source=lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

repo=$(fixture_repo)
git -C "$repo" worktree add -q -b feat/issue-7 "$WORK/wt" origin/main
cd "$WORK/wt" || exit 1

out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'no verify command exits 0'
assert_eq 'verify=none oracle=ci' "$out" 'no verify command defers to CI'

export AGENT_CMD_TEST='echo tests ran'
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'AGENT_CMD_TEST is the fallback'
assert_contains "$out" 'verify=pass' 'a passing test command is verify=pass'
assert_contains "$out" 'PASS test' 'the test command is named'
assert_not_contains "$out" 'oracle=ci' 'a whole-repo pass with nothing skipped needs no CI oracle line'

export AGENT_CMD_VERIFY='echo "SKIP installer-suites (conditional): no pwsh"; echo "SUMMARY: PASS"'
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'a skipping verify still passes'
assert_contains "$out" 'PASS verify' 'verify wins over test'
assert_not_contains "$out" 'PASS test' 'test does not run when verify is set'
assert_contains "$out" 'skipped=installer-suites' 'SKIP lines are collected'
assert_contains "$out" 'oracle=ci' 'a skip makes CI the oracle'

# --full runs AGENT_CMD_TEST when both are set (a field repository set VERIFY to its fast check and TEST to the full
# gate, and `ak verify --full` never ran the full gate); without --full the fast AGENT_CMD_VERIFY stays first.
export AGENT_CMD_VERIFY="echo fast >>$WORK/whole" AGENT_CMD_TEST="echo full >>$WORK/whole"
out=$("$AK" verify --full 2>&1); rc=$?
assert_eq 0 "$rc" '--full with both commands passes'
assert_contains "$out" 'PASS test' '--full runs the test command'
assert_not_contains "$out" 'PASS verify' '--full does not run the verify command when test is set'
out=$("$AK" verify 2>&1)
assert_contains "$out" 'PASS verify' 'without --full the verify command runs'
assert_not_contains "$out" 'PASS test' 'without --full the test command does not run beside verify'
assert_eq $'full\nfast' "$(cat "$WORK/whole")" 'each run ran only the command it named'
unset AGENT_CMD_TEST

export AGENT_CMD_VERIFY='echo broken; exit 2'
out=$("$AK" verify 2>&1); rc=$?
assert_eq 1 "$rc" 'a failing verify exits 1'
assert_contains "$out" 'verify=fail' 'a failing verify prints verify=fail'
assert_contains "$out" 'broken' 'the failing tail is printed'

# A passed whole check is not re-run for the same areas (a field run re-ran a 12-minute whole check after
# review fixes and hit an unrelated flake); --full, a new area or a new command runs it again.
export AGENT_CMD_VERIFY="echo run >>$WORK/count"
mkdir -p notes tools && printf 'x\n' >notes/a.md
"$AK" verify >/dev/null 2>&1
printf 'y\n' >notes/a.md
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'a cached whole check passes'
assert_eq 1 "$(wc -l <"$WORK/count")" 'the whole check is not re-run for the same areas'
assert_contains "$out" 'cached verify: passed earlier for these areas (notes)' 'the cached pass is named'
assert_contains "$out" 'oracle=ci' 'a cached pass leaves the proof to CI'
"$AK" verify --full >/dev/null 2>&1
assert_eq 2 "$(wc -l <"$WORK/count")" '--full re-runs the whole check'
printf 'x\n' >tools/b.sh
"$AK" verify >/dev/null 2>&1
assert_eq 3 "$(wc -l <"$WORK/count")" 'a new area re-runs the whole check'
export AGENT_CMD_VERIFY="echo other >>$WORK/count"
"$AK" verify >/dev/null 2>&1
assert_eq 4 "$(wc -l <"$WORK/count")" 'a different whole command re-runs'
export AGENT_CMD_VERIFY="exit 1"
"$AK" verify --full >/dev/null 2>&1
assert_eq no "$([[ -e .ak/verify-whole ]] && echo yes || echo no)" 'a failing whole check clears the cache'
rm -rf notes tools

# Area suites replace the whole-repo check (a field run: five workers re-ran a 6-minute whole-repo check per diff).
export AGENT_CMD_VERIFY='echo WHOLE'
mkdir -p web lib/tests
printf 'AGENT_CMD_WEB="pwd"\nAGENT_RUNDIR_WEB=web\nAGENT_CMD_SRC="echo src ran"\nAGENT_RUNDIR_SRC=src/\n' >>"$repo/.agent/config.env"
printf 'AGENT_CMD_SRC_FIX="exit 9"\nAGENT_RUNDIR_SRC_FIX=src\nAGENT_CMD_LIBTEST="echo lib ran lib/tests"\n' >>"$repo/.agent/config.env"
printf 'two\n' >src/b.txt
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'matched suites pass'
assert_contains "$out" 'PASS src' 'an uncommitted change under a rundir runs its suite'
assert_not_contains "$out" 'WHOLE' 'a matched suite replaces the whole-repo check'
assert_not_contains "$out" 'PASS verify' 'the whole-repo check does not run'
assert_contains "$out" 'oracle=ci' 'area suites leave the full gate to CI'
assert_not_contains "$out" 'web' 'an untouched rundir does not run'
assert_not_contains "$out" 'src_fix' 'a _FIX command never runs'
git add src/b.txt && git commit -q -m 'add b'
out=$("$AK" verify 2>&1)
assert_contains "$out" 'PASS src' 'a committed change under a rundir runs its suite'

printf 'x\n' >web/x.txt
out=$("$AK" verify 2>&1)
assert_contains "$out" 'run web: pwd (in web)' 'a rundir suite says where it runs'
assert_contains "$(cat .ak/logs/web.log)" "$WORK/wt/web" 'a rundir suite runs inside its rundir'
rm web/x.txt

printf 'x\n' >lib/tests/t.txt
out=$("$AK" verify 2>&1)
assert_contains "$out" 'PASS libtest' "a suite whose command names the path's top directory runs"
rm lib/tests/t.txt

# Without rundirs, suite ownership starts at a repository-root path component. A nested command
# argument must not claim a root-level change just because its final component has the same name.
printf 'AGENT_CMD_SERVERTEST="echo server >> %s/server-suite.log; : pytest server/tests"\n' "$WORK" \
    >>"$repo/.agent/config.env"
printf 'AGENT_CMD_ROOTTEST="echo root >> %s/root-suite.log; : pytest tests"\n' "$WORK" \
    >>"$repo/.agent/config.env"
repo_root=$(pwd)
cat >>"$repo/.agent/config.env" <<EOF
AGENT_CMD_DOTTEST='echo dot >> $WORK/dot-suite.log; : pytest ./tests'
AGENT_CMD_QUOTEDTEST='echo quoted >> $WORK/quoted-suite.log; : pytest "tests/Core"'
AGENT_CMD_ABSTEST='echo absolute >> $WORK/absolute-suite.log; : pytest "$repo_root/tests/Core"'
AGENT_CMD_ABSSERVER='echo absserver >> $WORK/absserver-suite.log; : pytest "$repo_root/server/tests"'
EOF
mkdir -p tests server/tests
printf 'change\n' >tests/root-change.txt
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'a root tests change verifies successfully'
assert_eq root "$(cat "$WORK/root-suite.log")" 'the suite naming root tests runs for a root tests change'
assert_eq no "$([[ -e $WORK/server-suite.log ]] && echo yes || echo no)" \
    'a suite naming nested server/tests does not claim a root tests change'
assert_eq dot "$(cat "$WORK/dot-suite.log")" 'a ./-prefixed root path owns a root tests change'
assert_eq quoted "$(cat "$WORK/quoted-suite.log")" 'a quoted root path owns a root tests change'
assert_eq absolute "$(cat "$WORK/absolute-suite.log")" 'an absolute path inside this worktree owns a root tests change'
assert_eq no "$([[ -e $WORK/absserver-suite.log ]] && echo yes || echo no)" \
    'an absolute nested path does not claim a root tests change'

rm -f tests/root-change.txt "$WORK/root-suite.log" "$WORK/server-suite.log" \
    "$WORK/dot-suite.log" "$WORK/quoted-suite.log" "$WORK/absolute-suite.log" "$WORK/absserver-suite.log"
printf 'change\n' >server/tests/server-change.txt
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'a server tests change verifies successfully'
assert_eq server "$(cat "$WORK/server-suite.log")" 'the suite naming server/tests runs for a server change'
assert_eq no "$([[ -e $WORK/root-suite.log ]] && echo yes || echo no)" \
    'a root tests suite does not claim a nested server/tests change'

rm -rf tests server

# Quoted path fragments concatenate into one shell word; they must not manufacture a root `tests` argument.
cp "$repo/.agent/config.env" "$WORK/config.before-quoted-paths"
awk '!/^AGENT_CMD_/ && !/^AGENT_RUNDIR_/' "$WORK/config.before-quoted-paths" >"$repo/.agent/config.minimal"
mv "$repo/.agent/config.minimal" "$repo/.agent/config.env"
cat >>"$repo/.agent/config.env" <<EOF
AGENT_CMD_SERVERQUOTE='echo serverquote >> $WORK/serverquote.log; : pytest server/"tests"'
AGENT_CMD_SPACEDQUOTE='echo spacedquote >> $WORK/spacedquote.log; : pytest "server tests/suite"'
AGENT_CMD_PARENT='echo parent >> $WORK/parent.log; : pytest tests/../server'
AGENT_CMD_EQUALS='echo equals >> $WORK/equals.log; : pytest server/fixture=tests/suite'
AGENT_CMD_SIBLING='echo sibling >> $WORK/sibling.log; : pytest "${repo_root}config/tests"'
AGENT_CMD_VERIFY='echo whole >> $WORK/whole-quoted.log'
EOF
mkdir -p tests .config
printf 'change\n' >tests/quoted-fallback.txt
printf 'change\n' >.config/sibling-fallback.txt
unset AGENT_CMD_VERIFY AGENT_CMD_TEST
out=$("$AK" verify 2>&1); rc=$?
mv "$WORK/config.before-quoted-paths" "$repo/.agent/config.env"
rm -rf tests .config
assert_eq 0 "$rc" 'quoted path concatenation retains whole-check fallback'
assert_contains "$out" 'PASS verify' 'the whole check runs when quoted nested paths do not own root tests'
assert_eq no "$([[ -e $WORK/serverquote.log || -e $WORK/spacedquote.log ]] && echo yes || echo no)" \
    'neither quoted nested path is mistaken for a root tests suite'
assert_eq no "$([[ -e $WORK/parent.log || -e $WORK/equals.log || -e $WORK/sibling.log ]] && echo yes || echo no)" \
    'normalized parent, equals, and sibling paths do not claim unrelated root areas'
assert_eq whole "$(cat "$WORK/whole-quoted.log")" 'the fallback command ran'

# Quotes around an option value still form a path argument, whether the equals sign is quoted too.
cp "$repo/.agent/config.env" "$WORK/config.before-quoted-options"
awk '!/^AGENT_CMD_/ && !/^AGENT_RUNDIR_/' "$WORK/config.before-quoted-options" >"$repo/.agent/config.minimal"
mv "$repo/.agent/config.minimal" "$repo/.agent/config.env"
mkdir -p tests src
printf 'change\n' >tests/option-path.txt
printf 'change\n' >src/option-path.txt
for variant in full_option_value split_option_value; do
    case $variant in
        full_option_value) option_command='npm "--prefix=tests" test' ;;
        split_option_value) option_command='npm --prefix="tests" test' ;;
    esac
    cat >"$repo/.agent/config.env" <<EOF
AGENT_CMD_OPTIONTEST='echo optiontest >> $WORK/$variant.log; : $option_command'
AGENT_CMD_SRC='echo src >> $WORK/$variant-src.log; : pytest src'
AGENT_CMD_NESTED='echo nested >> $WORK/$variant-nested.log; : npm "--config=server tests/suite" test'
AGENT_CMD_VERIFY='echo whole >> $WORK/$variant-whole.log'
EOF
    unset AGENT_CMD_OPTIONTEST AGENT_CMD_SRC AGENT_CMD_NESTED AGENT_CMD_VERIFY AGENT_CMD_TEST
    out=$("$AK" verify 2>&1); rc=$?
    assert_eq 0 "$rc" "$variant verifies both changed areas"
    assert_contains "$out" 'PASS optiontest' "$variant owns root tests"
    assert_contains "$out" 'PASS src' "$variant also runs the src suite"
    assert_eq no "$( [[ -e $WORK/$variant-nested.log ]] && echo yes || echo no )" "$variant does not turn a nested quoted value into root ownership"
    assert_eq no "$( [[ -e $WORK/$variant-whole.log ]] && echo yes || echo no )" "$variant does not fall back when both areas are covered"
done
mv "$WORK/config.before-quoted-options" "$repo/.agent/config.env"
rm -f tests/option-path.txt src/option-path.txt
rmdir tests 2>/dev/null || true
rm -f "$WORK/full_option_value.log" "$WORK/full_option_value-src.log" "$WORK/full_option_value-nested.log" "$WORK/full_option_value-whole.log"
rm -f "$WORK/split_option_value.log" "$WORK/split_option_value-src.log" "$WORK/split_option_value-nested.log" "$WORK/split_option_value-whole.log"

# A literal tab separates shell words too. With a second changed area owned, omitting this suite
# would otherwise skip the whole-repository check and record a partial pass.
printf 'AGENT_CMD_TABTEST="echo tab >> %s/tab-suite.log; : pytest\ttests"\n' "$WORK" \
    >>"$repo/.agent/config.env"
export AGENT_CMD_VERIFY="echo whole >> $WORK/whole-suite.log"
export AGENT_CMD_SRC="echo src >> $WORK/src-suite.log"
mkdir -p tests src
printf 'change\n' >tests/Foo.py
printf 'change\n' >src/tab-other.txt
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'tab-separated suite and another area verify successfully'
assert_contains "$out" 'PASS tabtest' 'a literal-tab command owns the tests path'
assert_contains "$out" 'PASS src' 'the second changed area is also verified'
assert_eq tab "$(cat "$WORK/tab-suite.log")" 'the literal-tab suite invocation is logged'
assert_eq src "$(cat "$WORK/src-suite.log")" \
    'the second matching suite invocation is logged'
assert_eq no "$([[ -e $WORK/whole-suite.log ]] && echo yes || echo no)" \
    'matched suites suppress the whole check only after both suites run'
unset AGENT_CMD_SRC AGENT_CMD_VERIFY
rm -rf tests
rm -f src/tab-other.txt

printf 'x\n' >top-level.txt
out=$("$AK" verify 2>&1)
assert_contains "$out" 'uncovered=top-level.txt' 'paths no suite owns are named'
rm top-level.txt

# A ./-prefixed rundir and a quoted directory argument still own their paths beside another matched suite.
printf 'AGENT_CMD_DOCS="echo docs ran"\nAGENT_RUNDIR_DOCS=./docs\nAGENT_CMD_PKG='"'"'true --prefix "pkg"'"'"'\n' \
    >>"$repo/.agent/config.env"
mkdir -p docs pkg && printf 'x\n' >docs/x.txt && printf 'x\n' >pkg/x.txt
out=$("$AK" verify 2>&1)
assert_contains "$out" 'PASS docs' 'a ./-prefixed rundir owns its paths'
assert_contains "$out" 'PASS pkg' 'a quoted directory argument owns its paths'
rm -rf docs pkg

export AGENT_CMD_VERIFY='echo whole'
out=$("$AK" verify --full 2>&1)
assert_contains "$out" 'PASS verify' '--full runs the whole-repo check'
assert_contains "$out" 'PASS src' '--full still runs the matched suites'
unset AGENT_CMD_VERIFY
out=$("$AK" verify --nope 2>&1); rc=$?
assert_eq 2 "$rc" 'an unknown flag is a usage error'

export AGENT_CMD_WEB='echo "SKIP e2e"; exit 0'
printf 'x\n' >web/x.txt
out=$("$AK" verify 2>&1)
assert_contains "$out" 'PASS web' 'an env override of a config command runs'
assert_contains "$out" 'skipped=e2e' 'SKIP lines from area suites are collected'

# AGENT_CMD_TEST_FOCUS is a parameterized template, not a runnable area suite.
# A tests/ change used to execute its literal `%s` and fail verification.
printf 'AGENT_CMD_TEST_FOCUS=tests/run-tests.sh --only %%s\n' >>"$repo/.agent/config.env"
mkdir -p tests && printf 'change\n' >tests/focused.sh
out=$("$AK" verify 2>&1); rc=$?
assert_eq 0 "$rc" 'the parameterized focus command is not run as a suite'
assert_not_contains "$out" 'test_focus' 'focus templates are excluded from area suite discovery'
assert_contains "$out" 'PASS src' 'ordinary area suites still run beside a focus template'

git push -q origin HEAD:refs/heads/feat/other 2>/dev/null && git fetch -q origin
printf 'feat/other\n' >.ak/base
out=$("$AK" verify 2>&1)
assert_not_contains "$out" 'PASS src' '.ak/base narrows the diff to the PR base'

# A field run filled an 11 GB tmpfs /tmp with test temp dirs and every later verify failed for reasons that had
# nothing to do with the change: each command's temp files live on disk under .ak/tmp, removed afterwards.
# A field run under a deep worktree path then failed every verify: a test host's Unix socket under that TMPDIR was
# 170 bytes, past the 107-byte sun_path limit. The command sees a short TMPDIR that resolves into .ak/tmp.
export AGENT_CMD_VERIFY="printf '%s\n%s' \"\$TMPDIR\" \"\$(cd \"\$TMPDIR\" && pwd -P)\" >$WORK/seen-tmp; \
touch \"\$TMPDIR/junk\"; ls \"\$(cd \"\$TMPDIR\" && pwd -P)/junk\" >/dev/null"
rm -f .ak/verify-whole
out=$("$AK" verify --full 2>&1); rc=$?
assert_eq 0 "$rc" 'a verify with its own TMPDIR passes'
seen=$(sed -n 1p "$WORK/seen-tmp")
assert_eq yes "$( ((${#seen} <= 20)) && echo yes || echo no)" "the TMPDIR path is short enough for Unix sockets (${#seen} bytes)"
assert_eq "$(pwd -P)/.ak/tmp/v." "$(sed -n 2p "$WORK/seen-tmp" | sed -E 's/[A-Za-z0-9]{6}$//')" \
    'the TMPDIR stores its files under .ak/tmp'
assert_eq no "$([[ -e $seen || -L $seen ]] && echo yes || echo no)" 'the short TMPDIR is removed after a pass'
assert_eq '' "$(find .ak/tmp -mindepth 1 -maxdepth 1 2>/dev/null)" 'the stored files are removed after a pass'
export AGENT_CMD_VERIFY="d=\$(mktemp -d) && ! git -C \"\$d\" rev-parse --git-dir >/dev/null 2>&1"
rm -f .ak/verify-whole
"$AK" verify --full >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" 'a fresh temp dir under the verify TMPDIR is not inside a git repository'
export AGENT_CMD_VERIFY="printf '%s' \"\$TMPDIR\" >$WORK/seen-tmp; exit 1"
"$AK" verify --full >/dev/null 2>&1
seen=$(cat "$WORK/seen-tmp")
assert_eq no "$([[ -e $seen || -L $seen ]] && echo yes || echo no)" 'the TMPDIR is removed after a failure'
assert_eq '' "$(find .ak/tmp -mindepth 1 -maxdepth 1 2>/dev/null)" 'the stored files are removed after a failure'

# A full filesystem is the environment, not the change: verify=env, a distinct exit code, and a verify.log that lets
# the worker park with the cause.
mkdir -p "$WORK/fakebin"
printf '%s\n' '#!/bin/sh' 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"' 'echo "/dev/full 100000 99900 100 100% /full"' >"$WORK/fakebin/df"
chmod +x "$WORK/fakebin/df"
rm -f .ak/logs/verify.log .ak/verified
out=$(PATH="$WORK/fakebin:$PATH" "$AK" verify --full 2>&1); rc=$?
assert_eq 3 "$rc" 'a full filesystem exits 3, distinct from fail'
assert_contains "$out" 'verify=env' 'the preflight prints verify=env'
assert_contains "$out" '/full has 0 MB free, 512 MB needed' 'the reason names the full filesystem'
assert_contains "$(cat .ak/logs/verify.log)" '/full' 'verify.log carries the reason'
out=$(PATH="$WORK/fakebin:$PATH" AGENT_VERIFY_MIN_FREE_MB=0 "$AK" verify --full 2>&1); rc=$?
assert_eq 1 "$rc" 'AGENT_VERIFY_MIN_FREE_MB lowers the threshold (the command itself still fails here)'
rm -f .ak/logs/verify.log
PATH="$WORK/fakebin:$PATH" "$AK" verify --full >/dev/null 2>&1
out=$("$AK" park --reason 'filesystem full' 2>&1); rc=$?
assert_eq 0 "$rc" 'park accepts verify=env'
rm -f .ak/result .ak/parked
unset AGENT_CMD_VERIFY

finish
