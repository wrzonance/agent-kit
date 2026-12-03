#!/usr/bin/env bash
# ak collect: result lines, missing results, cross-writes, and chain successors.
TEST_NAME=v2-collect
# shellcheck source=lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=plan-fixture.sh
source "$V2_TESTS/plan-fixture.sh"
ak_with_template

repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
wt="$repo/.worktrees/feat/issue-671"
runfile="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
# wave_go: release the next wave of the current run. 693 shares wave 1 with 671 and never reports in these cases, so it
# counts as collected here; collect --wave refuses while a wave-1 worker is out.
wave_go() {
    local run
    run="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
    jq '(.items[] | select(.n == 693 and .state == "spawned")).state = "collected"' "$run" >"$run.tmp" && mv "$run.tmp" "$run"
    "$AK" collect --wave 2>&1
}

out=$("$AK" collect --issue 671 2>&1); rc=$?
assert_eq 0 "$rc" 'a missing result is not a failure'
assert_eq 'issue=671 state=pending note=no .ak/result yet; collect again once the worker reports' "$out" 'a missing result is pending, not ended'
assert_eq spawned "$(jq -r '.items[] | select(.n == 671) | .state' "$runfile")" 'a pending collect leaves the run state alone'
assert_eq no "$([[ -e $repo/.worktrees/feat/issue-680 ]] && echo yes || echo no)" 'no successor spawns without a result'

printf 'x\n' >"$wt/src/a.txt"
git -C "$wt" commit -qam work && git -C "$wt" push -q
# A parked issue releases nothing: its successor stays queued and collect says why (a field chain spawned two
# successors that only found the parked predecessor's work missing).
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: protected path\n' >"$wt/.ak/result"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'after issue=680 reason=waits-on-parked-#671' 'a parked issue holds its successor'
assert_not_contains "$out" 'spawn issue=680' 'a parked issue spawns no successor'
assert_eq 'parked queued' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$runfile")" 'the run records the park and the held successor'
# The park line is the operator's: a field root read "clear what its note names ... then: ak plan --issue N" as its
# own next step, planned the issue again at once, and a second worker parked on the same line.
assert_contains "$out" "next=operator: issue 671 is parked in $wt (uncommitted paths: 0). Do what its note asks, commit there what only you may commit, then run: ak plan --issue 671" 'a park says where the work waits and the command that continues it'
# A park does not outlive its PR. When the branch got a PR after the park (opened outside ak), that PR is the result
# (field run: collect kept printing the park and held the successor while plan said open-pr in the same minute).
routes=$(cat "$FAKE_GH_ROUTES")
parked_head=$(git -C "$wt" rev-parse HEAD)
printf '[{"number":77,"html_url":"https://github.com/acme/widget/pull/77","head":{"sha":"%s"}}]' "$parked_head" >"$WORK/open-77.json"
printf '{"number":77,"state":"open","head":{"sha":"%s"}}' "$parked_head" >"$WORK/pr77.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"failure"}]}' >"$WORK/runs-77.json"
printf 'api repos/acme/widget/pulls?state=open&head=acme:feat/issue-671*\t%s\t0\napi repos/acme/widget/pulls/77\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
    "$WORK/open-77.json" "$WORK/pr77.json" "$parked_head" "$WORK/runs-77.json" "$routes" >"$FAKE_GH_ROUTES"
# The PR stands in for the park only when it holds everything the parked worktree does: uncommitted work, or a
# commit the PR head lacks, would be left behind while the issue collected and its successor started without it.
printf 'left behind\n' >>"$wt/src/a.txt"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=none ci=none review=skipped note=parked: protected path' 'a park with uncommitted work is not replaced by an open PR'
assert_contains "$out" 'after issue=680 reason=waits-on-parked-#671' 'and still holds its successor'
git -C "$wt" checkout -q -- src/a.txt
git -C "$wt" commit -q --allow-empty -m 'not in the PR'
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=none ' 'a park whose head the PR lacks is not replaced either'
git -C "$wt" reset -q --hard "$parked_head"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/77 ci=red review=skipped note=PR opened after the park; parked: protected path' 'a park whose branch has an open PR collects as that PR, with CI read live'
assert_contains "$out" 'after issue=680 reason=waits-on-red-#671' 'its successor waits on the PR, not on the park'
assert_contains "$out" 'next=issue=671 has red CI on PR 77; hand it to a worker: ak pr-plan --pr 77' 'the next line names the PR found, not the park'
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-77.json"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/77 ci=green' 'once that PR is green the issue collects'
assert_not_contains "$out" 'spawn' 'collect releases nothing mid-wave'
assert_eq queued "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'the wave-2 item stays queued after the wave-1 item is collected'
out=$(wave_go)
assert_contains "$out" 'spawn issue=680 ' 'and the wave release spawns its successor'
assert_not_contains "$out" 'parked in' 'no park line is printed for it'
# Put the run back as the cases below expect it: 671 out, 680 queued behind it.
printf '%s\n' "$routes" >"$FAKE_GH_ROUTES"
git -C "$repo" worktree remove --force "$repo/.worktrees/feat/issue-680" && git -C "$repo" branch -q -D feat/issue-680
jq '(.items[] | select(.n == 671)).state = "spawned" | (.items[] | select(.n == 680)) |= (.state = "queued" | .worktree = "") | .open_wave = 1' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
# A red predecessor holds its successor too, and stays collectable (a field successor was spawned on a red branch).
printf 'pr=https://github.com/acme/widget/pull/9\nci=red\nreview=done\nhead=abc\nnote=lint\n' >"$wt/.ak/result"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'after issue=680 reason=waits-on-red-#671' 'a red issue holds its successor'
assert_not_contains "$out" 'spawn issue=680' 'a red issue spawns no successor'
assert_contains "$out" 'next=issue=671 has red CI on PR 9; hand it to a worker: ak pr-plan --pr 9, spawn what it prints, then ak collect --pr 9 and ak collect --issue 671' 'a red collect hands the PR to a worker (a field root fixed it in the worktree itself)'
assert_eq 'red queued' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$runfile")" 'a red issue is recorded as red, so nothing counts it as done'
# The PR number in that command is a worker's writing: a pr= value that is not a PR URL puts no text into the line.
printf 'pr=https://github.com/acme/widget/pull/9; rm -rf x\nci=red\nreview=done\nhead=abc\nnote=lint\n' >"$wt/.ak/result"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'next=issue=671 has red CI; hand its PR to a worker: ak pr-plan --pr <its PR number>, spawn what it prints, then ak collect --pr <its PR number> and ak collect --issue 671' 'a malformed pr= URL reaches no command'
assert_not_contains "$(grep '^next=' <<<"$out")" 'rm -rf' 'the worker text stays out of the command'
printf 'pr=https://github.com/acme/widget/pull/9\nci=red\nreview=done\nhead=abc\nnote=lint\n' >"$wt/.ak/result"
# A check re-run that turns the same head green releases the successor on the next collect (no new commit needed).
routes=$(cat "$FAKE_GH_ROUTES")
printf '{"number":9,"head":{"sha":"abc"}}' >"$WORK/pr9-same.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-abc.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/abc/check-runs*\t%s\t0\napi repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t-\t1\n%s\n' \
    "$WORK/pr9-same.json" "$WORK/runs-abc.json" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green' 'a recorded red is read live again at the same head'
assert_not_contains "$out" 'waits-on-red' 'a head that went green no longer holds its successor'
# A red receipt's CI-only list is history once the re-read is green: the note never shows ci=green beside ci-only.
printf 'pr=https://github.com/acme/widget/pull/9\nci=red\nreview=done\nhead=abc\nnote=findings=1 fixed=1 declined=0; ci-only: lint\n' >"$wt/.ak/result"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'ci=green review=done note=findings=1 fixed=1 declined=0; ci-caught-earlier: lint' 'a red head that went green relabels its CI-only list'
assert_not_contains "$out" 'ci-only:' 'a green re-read shows no ci-only list'
# A ci=pending receipt (a merge-down worker reported before CI concluded) is waited on inside collect; only a wait
# that times out holds the successor (a field successor was spawned twice on a parent whose CI had not concluded).
printf 'pr=https://github.com/acme/widget/pull/9\nci=pending\nreview=done\nhead=abc\nnote=n\n' >"$wt/.ak/result"
printf '{"check_runs":[{"name":"lint","status":"in_progress","conclusion":null}]}' >"$WORK/runs-abc-pending.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/abc/check-runs*\t%s\t0\napi repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t-\t1\n%s\n' \
    "$WORK/pr9-same.json" "$WORK/runs-abc-pending.json" "$routes" >"$FAKE_GH_ROUTES"
out=$(AK_COLLECT_CI_TIMEOUT=0 "$AK" collect --issue 671 2>&1)
assert_contains "$out" 'ci pending on abc: wait on this' 'collect says it is waiting on the checks'
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=pending' 'a pending receipt is read live and stays pending past the timeout'
assert_contains "$out" 'after issue=680 reason=waits-on-pending-#671' 'a pending issue holds its successor'
assert_not_contains "$out" 'spawn issue=680' 'a pending issue spawns no successor'
assert_eq 1 "$(grep -Ec '^next=issue=671 CI is still pending on abc after [0-9]+s; collect again once it concludes$' <<<"$out")" 'a timed-out wait says to collect again, with the seconds waited'
assert_eq 'spawned queued' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$runfile")" 'a pending issue goes back to spawned'
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/abc/check-runs*\t%s\t0\napi repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t-\t1\n%s\n' \
    "$WORK/pr9-same.json" "$WORK/runs-abc.json" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green' 'a pending receipt whose checks concluded reports the live green'
assert_not_contains "$out" 'waits-on-pending' 'a head that concluded green no longer holds its successor'
assert_not_contains "$out" 'next=' 'a wait that concluded is not an operator step'
assert_eq collected "$(jq -r '.items[] | select(.n == 671) | .state' "$runfile")" 'and the issue is collected, releasing its successor'
# A live read that fails on a moved head keeps no recorded green (fail-open): the item is held and read again.
printf 'pr=https://github.com/acme/widget/pull/9\nci=green\nreview=done\nhead=abc\nnote=n\n' >"$wt/.ak/result"
printf '{"number":9,"head":{"sha":"moved11"}}' >"$WORK/pr9-moved.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/moved11/check-runs*\t-\t1\n%s\n' \
    "$WORK/pr9-moved.json" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=pending' 'a failed live read reports pending, not the stale green'
assert_contains "$out" 'ci read failed at moved11' 'and says the read failed'
assert_contains "$out" 'after issue=680 reason=waits-on-pending-#671' 'a failed live read holds the successor'
assert_eq spawned "$(jq -r '.items[] | select(.n == 671) | .state' "$runfile")" 'and the item goes back to spawned'
printf '%s\n' "$routes" >"$FAKE_GH_ROUTES"
printf 'pr=https://github.com/acme/widget/pull/9\nci=green\nreview=done\nhead=abc\nnote=findings=2 fixed=2 declined=0\n' >"$wt/.ak/result"
# A failed open-PR lookup leaves the successor queued for the next collect instead of reading as an open PR.
routes=$(cat "$FAKE_GH_ROUTES")
printf 'api repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t-\t1\n%s\n' "$routes" >"$FAKE_GH_ROUTES"
"$AK" collect --issue 671 >/dev/null 2>&1
out=$(wave_go)
assert_contains "$out" 'after issue=680 note=open-PR lookup failed; collect again' 'a failed PR lookup is reported'
assert_eq queued "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'a failed PR lookup leaves the successor queued'
# An open PR is not a finished predecessor: with red checks the successor stays queued and says why; green releases it.
printf '[{"number":55,"html_url":"https://github.com/acme/widget/pull/55","head":{"sha":"abc"}}]' >"$WORK/open-55.json"
printf '{"number":55,"head":{"sha":"abc"}}' >"$WORK/pr55.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"failure"}]}' >"$WORK/runs-55-red.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-55-green.json"
open_routes() {
    printf 'api repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t%s\t0\napi repos/acme/widget/pulls/55\t%s\t0\napi repos/acme/widget/commits/abc/check-runs*\t%s\t0\n%s\n' \
        "$WORK/open-55.json" "$WORK/pr55.json" "$1" "$routes" >"$FAKE_GH_ROUTES"
}
open_routes "$WORK/runs-55-red.json"
out=$(wave_go)
assert_contains "$out" 'after issue=680 reason=open-pr-not-green' 'an open PR with red checks keeps the successor queued and says why'
assert_eq queued "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'and the item stays queued'
open_routes "$WORK/runs-55-green.json"
out=$(wave_go)
assert_contains "$out" 'skip issue=680 reason=open-pr' 'an open PR with green checks counts as finished'
assert_eq collected "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'and the item is collected'
jq '(.items[] | select(.n == 680)).state = "queued"' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
printf '%s\n' "$routes" >"$FAKE_GH_ROUTES"
# A successor's worktree left by an earlier run is reused, and still starts from the predecessor branch (a field
# successor reused one that never got its predecessor's work, and parked).
git -C "$repo" worktree add -q -b feat/issue-680 "$repo/.worktrees/feat/issue-680" origin/main
reads=$(grep -c 'api graphql' "$FAKE_GH_LOG")
out=$("$AK" collect --issue 671 2>&1); rc=$?
assert_eq 0 "$rc" 'collect exits 0'
assert_eq 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green review=done note=findings=2 fixed=2 declined=0' "$out" 'collect prints the result and releases nothing'
out=$(wave_go)
wt2="$repo/.worktrees/feat/issue-680"
assert_eq "spawn issue=680 cwd=$wt2 prompt=$wt2/.ak/prompt.md model=gpt-5.6-luna effort=medium name=issue_680" "$out" 'the wave release prints the unblocked successor'
assert_eq "$(git -C "$wt" rev-parse HEAD)" "$(git -C "$wt2" rev-parse HEAD)" 'the successor starts from the predecessor branch'
assert_contains "$(cat "$wt2/.ak/prompt.md")" 'base=feat/issue-671' 'the successor targets the predecessor branch'
assert_eq feat/issue-671 "$(cat "$wt2/.ak/base")" 'the successor .ak/base is the predecessor branch'
assert_eq 'collected spawned' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$runfile")" 'the run file records both states'
assert_eq "$wt2" "$(jq -r '.items[] | select(.n == 680) | .worktree' "$runfile")" 'the run file records the successor worktree'
assert_eq 1 "$(($(grep -c 'api graphql' "$FAKE_GH_LOG") - reads))" 'collect and the wave release read the board once for the successor they move'

printf 'stray\n' >stray.txt
out=$("$AK" collect --issue 693 2>&1)
assert_contains "$out" 'cross-write=stray.txt' 'a new root change is reported'
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'spawn' 'a successor spawns once'

jq --arg wt "$wt" '.items += [{kind: "pr", n: 9, worktree: $wt, branch: "feat/issue-671", state: "spawned", needs: []}]' \
    "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
rm -f stray.txt
out=$("$AK" collect --pr 9 2>&1)
assert_eq 'pr=9 ci=green review=done note=findings=2 fixed=2 declined=0' "$out" 'collect --pr prints the pr line'

# A head that moved past the worker's result (a base update) is read live, not from the stale result (field run: a
# root collected ci=red after the updated head had gone green).
printf 'pr=9\nci=red\nreview=done\nhead=abc\nnote=n\n' >"$wt/.ak/result"
routes=$(cat "$FAKE_GH_ROUTES")
pr_file="$WORK/pr9.json" runs_file="$WORK/runs-def.json"
printf '{"number":9,"head":{"sha":"def4567"}}' >"$pr_file"
printf '{"check_runs":[{"name":"test","status":"completed","conclusion":"success"}]}' >"$runs_file"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/def4567/check-runs*\t%s\t0\n%s\n' \
    "$pr_file" "$runs_file" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --pr 9 2>&1)
assert_contains "$out" 'pr=9 ci=green' 'a moved head reports its live CI'
assert_contains "$out" 'ci read live at def4567; review covers abc' 'collect says it read CI live'
printf '%s\n' "$routes" >"$FAKE_GH_ROUTES"

# The stack parent is the latest predecessor in run order, wherever it sits in the needs list (a field successor whose
# needs were [blocker, colliding, colliding] was based on the branch below its blocker).
git -C "$repo" push -q origin "origin/main:refs/heads/feat/issue-693" 2>/dev/null
git -C "$wt" push -q origin "HEAD:refs/heads/feat/issue-671"
jq --arg wt693 "$repo/.worktrees/feat/issue-693" '.open_wave = 1 | .items += [{kind:"issue",n:692,wave:2,worktree:"",branch:"feat/issue-692",state:"queued",needs:[671,693]}] |
    .items |= ([{kind:"pr",n:671,worktree:"",branch:"x",state:"collected",needs:[]}] + map(select(.n == 693)) + map(select(.n != 693)))' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
routes=$(cat "$FAKE_GH_ROUTES")
printf 'api repos/acme/widget/pulls?state=open&head=acme:feat/issue-692*\t%s\t0\n%s\n' "$WORK/empty.json" "$routes" >"$FAKE_GH_ROUTES"
printf '[]' >"$WORK/empty.json"
printf 'pr=https://github.com/acme/widget/pull/12\nci=green\nreview=done\nhead=def\nnote=n\n' >"$repo/.worktrees/feat/issue-693/.ak/result"
"$AK" collect --issue 693 >/dev/null 2>&1
out=$(wave_go)
assert_contains "$out" 'spawn issue=692' 'the successor of two collected issues spawns'
assert_eq feat/issue-671 "$(cat "$repo/.worktrees/feat/issue-692/.ak/base")" 'its base is the predecessor latest in run order (a PR item sharing the number does not count), not the last listed need'
printf '%s\n' "$routes" >"$FAKE_GH_ROUTES"

out=$(CLAUDECODE=1 AK_SLOW_NOTICE=0 "$AK" collect --pr 9 2>&1)
assert_not_contains "$out" 'still working' 'a slow collect prints no notice under Claude'
out=$(env -u CLAUDECODE CODEX_THREAD_ID=t1 AK_SLOW_NOTICE=0 "$AK" collect --pr 9 2>&1)
assert_not_contains "$out" 'still working' 'a slow collect prints no notice under Codex'
out=$("$AK" collect --issue 12345 2>&1); rc=$?
assert_eq 1 "$rc" 'an issue outside the run refuses'
assert_contains "$out" 'fix: ' 'the refusal names the fix'
out=$("$AK" collect 2>&1); rc=$?
assert_eq 2 "$rc" 'collect needs --issue or --pr'
jq --arg wt "$wt" '.items += [{kind: "pr", n: 10, worktree: $wt, branch: "feat/issue-671", state: "spawned", needs: []}]' \
    "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
out=$("$AK" collect --pr 9 --pr 10 2>&1); rc=$?
assert_eq 0 "$rc" 'two PRs collect in one call'
assert_eq '9 10' "$(sed -n 's/^pr=\([0-9]*\) .*/\1/p' <<<"$out" | paste -sd' ' -)" 'each PR prints its own line, in argument order'
out=$("$AK" collect --pr 9 --pr 12345 2>&1); rc=$?
assert_eq 1 "$rc" 'a PR outside the run refuses'
assert_contains "$out" 'pr=9 ci=' 'the PRs collected before the refusal keep their lines'
assert_contains "$out" 'pr 12345 is not in any run' 'the refusal names the missing PR'

# A later plan makes another run current; collecting an item from the earlier run still finds it (field run
# 2026-10-01: a second issue was planned while the first was still out).
"$AK" plan --issue 700 >/dev/null 2>&1
assert_not_contains "$(jq -r '.items[].n' "$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json")" '693' 'the newer run is current'
printf 'pr=https://github.com/acme/widget/pull/11\nci=green\nreview=done\nhead=def\nnote=findings=0 fixed=0 declined=0\n' \
    >"$repo/.worktrees/feat/issue-693/.ak/result"
out=$("$AK" collect --issue 693 2>&1); rc=$?
assert_eq 0 "$rc" 'an item from an earlier run is still collectable'
assert_contains "$out" 'issue=693 pr=https://github.com/acme/widget/pull/11' 'collect finds the item in its own run'
assert_eq collected "$(jq -r '.items[] | select(.n == 693) | .state' "$runfile")" 'the earlier run file records the collection'

# A batch locates every item as a standalone call would: PR 12 lives only in the earlier run, PR 14 in both, and the
# current run's record of 14 is the one that updates (the batch used to keep searching from the earlier run).
cur="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
for f in "$runfile" "$cur"; do
    jq --arg wt "$repo/.worktrees/feat/issue-693" '.items += [{kind: "pr", n: 14, worktree: $wt, branch: "b", state: "spawned", needs: []}]' \
        "$f" >"$f.tmp" && mv "$f.tmp" "$f"
done
jq --arg wt "$repo/.worktrees/feat/issue-693" '.items += [{kind: "pr", n: 12, worktree: $wt, branch: "b", state: "spawned", needs: []}]' \
    "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
out=$("$AK" collect --pr 12 --pr 14 2>&1); rc=$?
assert_eq 0 "$rc" 'a batch across two runs collects'
assert_eq collected "$(jq -r '.items[] | select(.kind == "pr" and .n == 14) | .state' "$cur")" 'the current run records the second item'
assert_eq spawned "$(jq -r '.items[] | select(.kind == "pr" and .n == 14) | .state' "$runfile")" 'the earlier run keeps its own record of the second item'

# A stack follows its base: when a parent's worker reports a newer green head than the one a shipped child holds,
# collect hands the child back as a merge-down (a field root merged three stacked PRs up by hand for 25 minutes).
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
runfile="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680"
# ship WORKTREE FILE PR CI: commit FILE, push, and write the result a receipt would.
ship() {
    printf '%s\n' "$RANDOM" >>"$1/$2"
    git -C "$1" add -A && git -C "$1" commit -qm work && git -C "$1" push -q origin HEAD
    printf 'pr=https://github.com/acme/widget/pull/%s\nci=%s\nreview=done\nhead=%s\nnote=n\n' "$3" "$4" "$(git -C "$1" rev-parse HEAD)" >"$1/.ak/result"
}
printf '{"number":10,"state":"open"}' >"$WORK/pr10.json"
printf 'api repos/acme/widget/pulls/10\t%s\t0\n%s\n' "$WORK/pr10.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
ship "$wt" src/a.txt 9 green
"$AK" collect --issue 671 >/dev/null 2>&1
wave_go >/dev/null
ship "$wt2" lib/core.sh 10 green
out=$("$AK" collect --issue 680 2>&1)
assert_not_contains "$out" 'merge-up' 'a child that holds its parent head is left alone'
ship "$wt" src/a.txt 9 red
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'merge-up' 'a parent that is not green yet moves nothing'
ship "$wt" src/a.txt 9 green
moved=$(git -C "$wt" rev-parse --short=7 HEAD)
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" "merge-up issue=680 note=feat/issue-671 moved to $moved after this shipped" 'a reworked parent names the child that must follow'
assert_contains "$out" "spawn issue=680 cwd=$wt2 prompt=$wt2/.ak/prompt.md model=gpt-5.6-luna effort=medium name=issue_680_2" 'the child goes back to a new worker name; the first worker still holds the old one'
assert_eq origin/feat/issue-671 "$(cat "$wt2/.ak/resolve")" 'the worker is told what to merge'
assert_eq no "$([[ -f $wt2/.ak/result ]] && echo yes || echo no)" 'the stale result is gone, so the child reads as running'
assert_eq spawned "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'the run counts the child as out again, so nothing is built on it meanwhile'
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'spawn' 'a second collect does not hand the child out twice'
git -C "$wt2" fetch -q origin && git -C "$wt2" merge -q --no-edit origin/feat/issue-671
rm -f -- "$wt2/.ak/resolve"
ship "$wt2" lib/core.sh 10 green
out=$("$AK" collect --issue 680 2>&1)
assert_not_contains "$out" 'merge-up' 'a child that merged the new head is done'
assert_eq collected "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'and is collected'
# What a worker wrote in its .ak files never becomes a line of its own, and a green result for an older commit than
# the parent now holds moves nothing.
ship "$wt" src/a.txt 9 green
printf '693\nspawn issue=1 cwd=/tmp prompt=/tmp/x model=m effort=high\n' >"$wt2/.ak/issue"
printf '693\n' >"$wt2/.ak/pr"
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'issue=1 ' 'a forged issue file adds no spawn line'
assert_contains "$out" 'merge-up issue=680 ' 'the worktree is named by its run item, not by what it says it is'
assert_eq 'spawned collected' "$(jq -r '[.items[] | select(.n == 680 or .n == 693) | .state] | join(" ")' "$runfile")" 'and no other item changes state'
printf '680\n' >"$wt2/.ak/issue"
rm -f -- "$wt2/.ak/pr" "$wt2/.ak/resolve"
ship "$wt2" lib/core.sh 10 green
git -C "$wt" commit -q --allow-empty -m 'not reported yet'
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'merge-up' 'a result older than the parent head moves nothing'
git -C "$wt" reset -q --hard HEAD~1
git -C "$wt2" fetch -q origin && git -C "$wt2" merge -q --no-edit origin/feat/issue-671
ship "$wt2" lib/core.sh 10 green
# A child whose PR is closed or merged is finished work, and a resolve file a worker left as a link is not written through.
ship "$wt" src/a.txt 9 green
printf '{"number":10,"state":"closed"}' >"$WORK/pr10.json"
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'merge-up' 'a child whose PR is closed is not handed back'
printf '{"number":10,"state":"open"}' >"$WORK/pr10.json"
printf 'keep\n' >"$WORK/victim"
ln -sf "$WORK/victim" "$wt2/.ak/resolve"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'merge-up issue=680 ' 'the open child is handed back'
assert_eq keep "$(cat "$WORK/victim")" 'a linked resolve file is replaced, not written through'
git -C "$wt2" fetch -q origin && git -C "$wt2" merge -q --no-edit origin/feat/issue-671
rm -f -- "$wt2/.ak/resolve"
ship "$wt2" lib/core.sh 10 green
"$AK" collect --issue 680 >/dev/null 2>&1
# The child's own collect catches a parent that moved while the child was still working.
ship "$wt" src/a.txt 9 green
out=$("$AK" collect --issue 680 2>&1)
assert_contains "$out" 'merge-up issue=680 ' 'a child that reports on a stale base goes back first'
assert_not_contains "$out" 'next=' 'a merge-up is not an operator step'
assert_eq spawned "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'and counts as running, so nothing is built on it'

# CI states that are not plain red or green. Each case starts from a shipped 671 with 680 queued behind it.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
runfile="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671"
base_routes=$(cat "$FAKE_GH_ROUTES")
printf 'x\n' >"$wt/src/a.txt"
git -C "$wt" commit -qam work && git -C "$wt" push -q
sha=$(git -C "$wt" rev-parse HEAD)
printf '[]' >"$WORK/none.json"
# case_routes PR_FILE RUNS_SHA RUNS_FILE: the routes one case answers with.
case_routes() {
    printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\napi repos/acme/widget/pulls?state=open&head=acme:feat/issue-680*\t%s\t0\n%s\n' \
        "$1" "$2" "$3" "$WORK/none.json" "$base_routes" >"$FAKE_GH_ROUTES"
}
write_result() { printf 'pr=https://github.com/acme/widget/pull/9\nci=%s\nreview=done\nhead=%s\nnote=n\n' "$1" "$sha" >"$wt/.ak/result"; }

# A conflicted PR is not green: a stacked child goes dirty when its parent merges, head and checks unchanged.
write_result green
printf '{"number":9,"mergeable_state":"dirty","head":{"sha":"%s"}}' "$sha" >"$WORK/pr9-dirty.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-ok.json"
case_routes "$WORK/pr9-dirty.json" "$sha" "$WORK/runs-ok.json"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=blocked' 'a dirty PR reports ci=blocked'
assert_contains "$out" 'note=PR #9 conflicts with its base' 'and says why'
assert_contains "$out" 'after issue=680 reason=waits-on-blocked-#671' 'a conflicted PR holds its successor'
assert_not_contains "$out" 'spawn issue=680' 'a conflicted PR spawns no successor'
assert_contains "$out" 'next=issue=671 PR 9 conflicts with its base: ak pr-plan --pr 9, spawn what it prints, then ak collect --pr 9 and ak collect --issue 671' 'a conflict hands the PR to a worker'
assert_eq blocked "$(jq -r '.items[] | select(.n == 671) | .state' "$runfile")" 'a conflicted issue is recorded as blocked'

# Unknown mergeability counts as not dirty.
printf '{"number":9,"mergeable_state":"unknown","head":{"sha":"%s"}}' "$sha" >"$WORK/pr9-unknown.json"
case_routes "$WORK/pr9-unknown.json" "$sha" "$WORK/runs-ok.json"
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'blocked' 'unknown mergeability is not a conflict'

# A repository without CI never registers a run: after the grace period that is ci=none, not a hold.
jq '(.items[] | select(.n == 671)).state = "spawned" | (.items[] | select(.n == 680)).state = "queued" | .open_wave = 1' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
write_result pending
printf '{"number":9,"head":{"sha":"%s"}}' "$sha" >"$WORK/pr9-same.json"
printf '{"check_runs":[]}' >"$WORK/runs-none.json"
case_routes "$WORK/pr9-same.json" "$sha" "$WORK/runs-none.json"
out=$(AK_CI_GRACE=0 "$AK" collect --issue 671 2>&1)
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=none' 'a repository without checks reads as ci=none'
assert_not_contains "$out" 'waits-on-pending' 'ci=none holds no successor'
out=$(wave_go)
assert_contains "$out" 'spawn issue=680' 'ci=none releases the successor'
assert_eq collected "$(jq -r '.items[] | select(.n == 671) | .state' "$runfile")" 'and the issue is collected'

# The head is read again after the wait: a PR that advanced from A to B while A was polled is judged at B.
jq '(.items[] | select(.n == 671)).state = "spawned" | (.items[] | select(.n == 680)).state = "queued" | .open_wave = 1' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
write_result pending
printf '{"check_runs":[{"name":"lint","status":"in_progress","conclusion":null}]}' >"$WORK/runs-a.json"
printf '{"number":9,"head":{"sha":"newhead1"}}' >"$WORK/pr9-b.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"failure"}]}' >"$WORK/runs-b.json"
case_routes "$WORK/pr9-same.json" "$sha" "$WORK/runs-a.json"
printf 'api repos/acme/widget/commits/newhead1/check-runs*\t%s\t0\n%s\n' "$WORK/runs-b.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
printf 'api repos/acme/widget/pulls/9\t%s\t0\n%s\n' "$WORK/pr9-b.json" "$(cat "$FAKE_GH_ROUTES")" >"$WORK/routes-b"
( sleep 1; cp -- "$WORK/routes-b" "$FAKE_GH_ROUTES" ) &
swap=$!
out=$(AK_CI_INTERVAL=1 AK_COLLECT_CI_TIMEOUT=2 "$AK" collect --issue 671 2>&1)
wait "$swap"
assert_contains "$out" 'ci read live at newhead' 'a head that moved during the wait is read at its new value'
assert_contains "$out" 'ci=red' 'the new head is judged by its own checks, not the old head'"'"'s'
assert_not_contains "$out" 'spawn issue=680' 'the moved head is not collected on the old head'"'"'s runs'
# A PR that goes conflicted during the wait is blocked, not accepted on the checks read before the conflict.
jq '(.items[] | select(.n == 671)).state = "spawned" | (.items[] | select(.n == 680)).state = "queued" | .open_wave = 1' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
write_result pending
case_routes "$WORK/pr9-same.json" "$sha" "$WORK/runs-a.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\n%s\n' "$WORK/pr9-dirty.json" "$(cat "$FAKE_GH_ROUTES")" >"$WORK/routes-dirty"
( sleep 1; cp -- "$WORK/routes-dirty" "$FAKE_GH_ROUTES" ) &
swap=$!
out=$(AK_CI_INTERVAL=1 AK_COLLECT_CI_TIMEOUT=2 "$AK" collect --issue 671 2>&1)
wait "$swap"
assert_contains "$out" 'ci=blocked' 'a PR that went dirty during the wait is blocked'
assert_contains "$out" 'note=PR #9 conflicts with its base' 'and says why'
assert_not_contains "$out" 'spawn issue=680' 'a conflict found after the wait holds the successor'

# An empty reread after the wait is not a stable head: the item is held and read again.
jq '(.items[] | select(.n == 671)).state = "spawned" | (.items[] | select(.n == 680)).state = "queued" | .open_wave = 1' "$runfile" >"$runfile.tmp" && mv "$runfile.tmp" "$runfile"
write_result pending
case_routes "$WORK/pr9-same.json" "$sha" "$WORK/runs-a.json"
printf 'api repos/acme/widget/pulls/9\t-\t1\n%s\n' "$(cat "$FAKE_GH_ROUTES")" >"$WORK/routes-fail"
( sleep 1; cp -- "$WORK/routes-fail" "$FAKE_GH_ROUTES" ) &
swap=$!
out=$(AK_CI_INTERVAL=1 AK_COLLECT_CI_TIMEOUT=2 "$AK" collect --issue 671 2>&1)
wait "$swap"
assert_contains "$out" 'ci=pending' 'a failed reread after the wait holds the item'
assert_contains "$out" 'head reread failed at' 'and says the reread failed'
assert_not_contains "$out" 'spawn issue=680' 'a failed reread holds the successor'

# A blocked issue whose pr= is not a PR URL still says it is a conflict, not red CI.
printf 'pr=https://github.com/acme/widget/pull/9; rm -rf x\nci=blocked\nreview=done\nhead=%s\nnote=n\n' "$sha" >"$wt/.ak/result"
case_routes "$WORK/pr9-same.json" "$sha" "$WORK/runs-ok.json"
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" 'next=issue=671 PR conflicts with its base; hand its PR to a worker' 'a blocked state with a malformed pr= names the conflict'
assert_not_contains "$(grep '^next=' <<<"$out")" 'red CI' 'and not red CI'

# The hold after three moving heads (note "head moved during the wait") needs a PR route that changes on every read;
# the stub answers from static files, so that branch is not asserted here.

# A named decision to revisit a parked issue survives when that issue queues behind a predecessor.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
issue_route 671 'Fix src/a.txt'
issue_route 680 'Also touches src/a.txt'
default_routes
"$AK" plan --issue 680 >/dev/null 2>&1
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680"
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: operator must supply a protected path\n' >"$wt2/.ak/result"
"$AK" collect --issue 680 >/dev/null 2>&1
out=$("$AK" plan --issue 671 --issue 680 --serialize 2>&1)
assert_contains "$out" 'after issue=680 needs=671' 'the explicit parked issue is queued behind its predecessor'
runfile="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
assert_eq true "$(jq -r '.items[] | select(.n == 680) | .named' "$runfile")" 'the run records the explicit decision for its queued item'
ship "$wt" src/a.txt 9 green
head=$(git -C "$wt" rev-parse HEAD)
printf '{"number":9,"state":"open","head":{"sha":"%s"}}' "$head" >"$WORK/pr9-named.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-named.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
    "$WORK/pr9-named.json" "$head" "$WORK/runs-named.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
"$AK" collect --issue 671 >/dev/null 2>&1
routes=$(cat "$FAKE_GH_ROUTES")
printf '%s' '[[{"event":"cross-referenced","source":{"issue":{"number":1046,"state":"open","title":"Custom branch PR","pull_request":{"url":"https://api.github.com/repos/acme/widget/pulls/1046"}}}}]]' >"$WORK/timeline-open.json"
printf 'api --paginate --slurp repos/acme/widget/issues/680/timeline?per_page=100\t%s\t0\n%s\n' \
    "$WORK/timeline-open.json" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'after issue=680 reason=open-linked-pr:#1046' 'queued release checks for a linked open PR on any branch'
assert_not_contains "$out" 'spawn issue=680' 'a linked open PR holds a named queued issue'
printf '%s' '[[]]' >"$WORK/timeline-empty.json"
printf 'api --paginate --slurp repos/acme/widget/issues/680/timeline?per_page=100\t%s\t0\n%s\n' \
    "$WORK/timeline-empty.json" "$routes" >"$FAKE_GH_ROUTES"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" "spawn issue=680 cwd=$wt2 " 'collect honors the persisted explicit recovery decision'
assert_eq spawned "$(jq -r '.items[] | select(.n == 680) | .state' "$runfile")" 'the queued parked issue is recorded as spawned'

# A re-planned park releases the successors the earlier run still holds: after `ak plan --issue N` makes a new run for
# the parked issue, collecting it there also walks the earlier run (a field operator re-planned the whole list by
# hand to keep the chain alive).
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_a="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680" wt3="$repo/.worktrees/feat/issue-693"
assert_eq queued "$(jq -r '.items[] | select(.n == 680) | .state' "$run_a")" 'the first run queues the successor'
printf 'x\n' >"$wt/src/a.txt"
git -C "$wt" commit -qam work && git -C "$wt" push -q
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: protected path\n' >"$wt/.ak/result"
"$AK" collect --issue 671 >/dev/null 2>&1
# The other spawned item of the first run finishes, so the re-plan is not a resume of that run.
printf 'pr=https://github.com/acme/widget/pull/12\nci=green\nreview=done\nhead=%s\nnote=n\n' "$(git -C "$wt3" rev-parse HEAD)" >"$wt3/.ak/result"
"$AK" collect --issue 693 >/dev/null 2>&1
assert_eq 'parked queued collected' "$(jq -r '[.items[] | select(.n == 671 or .n == 680 or .n == 693) | .state] | join(" ")' "$run_a")" 'the first run holds the park and its queued successor'
out=$("$AK" plan --issue 671 2>&1)
assert_contains "$out" "spawn issue=671 cwd=$wt " 'the re-plan spawns the parked issue again'
run_b="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
assert_eq yes "$([[ $run_b != "$run_a" ]] && echo yes || echo no)" 'the re-plan is a new current run'
assert_eq spawned "$(jq -r '.items[] | select(.n == 671) | .state' "$run_b")" 'the new run holds the issue as spawned'
assert_eq '' "$(jq -r '.items[] | select(.n == 680) | .n' "$run_b")" 'the new run does not hold the successor'
head=$(git -C "$wt" rev-parse HEAD)
printf '{"number":9,"state":"open","head":{"sha":"%s"}}' "$head" >"$WORK/pr9-head.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-head.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
    "$WORK/pr9-head.json" "$head" "$WORK/runs-head.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
printf 'pr=https://github.com/acme/widget/pull/9\nci=green\nreview=done\nhead=%s\nnote=n\n' "$head" >"$wt/.ak/result"
# An earlier run file that cannot be rewritten (its temp path is blocked) keeps its item and spawns nothing from it.
mkdir -- "$run_a.tmp"
out=$("$AK" collect --issue 671 2>&1)
rmdir -- "$run_a.tmp"
assert_contains "$out" "note=could not update run $(basename -- "$run_a" .json) for issue 671; its successors wait" 'a failed update of the earlier run says so'
assert_not_contains "$out" 'spawn issue=680' 'and spawns no successor from that run'
assert_eq 'parked queued' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$run_a")" 'the earlier run is left as it was'
out=$("$AK" collect --issue 671 2>&1); rc=$?
assert_eq 0 "$rc" 'collecting the re-planned issue exits 0'
assert_contains "$out" 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green' 'the re-planned issue reports its result'
assert_contains "$out" "spawn issue=680 cwd=$wt2 prompt=$wt2/.ak/prompt.md model=gpt-5.6-luna effort=medium" 'the successor queued in the earlier run spawns'
assert_eq "$head" "$(git -C "$wt2" rev-parse HEAD)" 'the successor starts from the predecessor branch'
assert_eq feat/issue-671 "$(cat "$wt2/.ak/base")" 'the successor .ak/base is the predecessor branch'
assert_eq 'collected spawned' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$run_a")" 'the earlier run records the collection and the spawn'
assert_eq "$wt2" "$(jq -r '.items[] | select(.n == 680) | .worktree' "$run_a")" 'the earlier run records the successor worktree'
assert_eq collected "$(jq -r '.items[] | select(.n == 671) | .state' "$run_b")" 'the new run records the collection too'
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'spawn' 'a second collect spawns nothing more'

# ak wait collects a re-planned park the same way: the dependent held in the earlier run is released by the wait.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_a="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680" wt3="$repo/.worktrees/feat/issue-693"
printf 'x\n' >"$wt/src/a.txt"
git -C "$wt" commit -qam work && git -C "$wt" push -q
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: protected path\n' >"$wt/.ak/result"
"$AK" collect --issue 671 >/dev/null 2>&1
printf 'pr=https://github.com/acme/widget/pull/12\nci=green\nreview=done\nhead=%s\nnote=n\n' "$(git -C "$wt3" rev-parse HEAD)" >"$wt3/.ak/result"
"$AK" collect --issue 693 >/dev/null 2>&1
"$AK" plan --issue 671 >/dev/null 2>&1
head=$(git -C "$wt" rev-parse HEAD)
printf '{"number":9,"state":"open","head":{"sha":"%s"}}' "$head" >"$WORK/pr9-head.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-head.json"
printf 'api repos/acme/widget/pulls/9\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
    "$WORK/pr9-head.json" "$head" "$WORK/runs-head.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
printf 'pr=https://github.com/acme/widget/pull/9\nci=green\nreview=done\nhead=%s\nnote=n\n' "$head" >"$wt/.ak/result"
out=$("$AK" wait 2>&1); rc=$?
assert_eq 0 "$rc" 'ak wait settles the re-planned issue'
assert_contains "$out" "spawn issue=680 cwd=$wt2 " 'the wait releases the dependent the earlier run holds'
assert_eq 'collected spawned' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$run_a")" 'the earlier run records the collection and the spawn'

# A queued item is not released: 680 waited behind 671 in run A, 671 parked, and `ak plan --issue 680` started 680 in a
# new run from the default branch. Its branch never held 671's work, so run A must not count it done or build on it.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_a="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680" wt3="$repo/.worktrees/feat/issue-693"
printf 'x\n' >"$wt/src/a.txt"
git -C "$wt" commit -qam work && git -C "$wt" push -q
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: protected path\n' >"$wt/.ak/result"
"$AK" collect --issue 671 >/dev/null 2>&1
printf 'pr=https://github.com/acme/widget/pull/12\nci=green\nreview=done\nhead=%s\nnote=n\n' "$(git -C "$wt3" rev-parse HEAD)" >"$wt3/.ak/result"
"$AK" collect --issue 693 >/dev/null 2>&1
out=$("$AK" plan --issue 680 2>&1)
assert_contains "$out" 'spawn issue=680' 'the re-plan starts the queued issue in a new run'
run_b="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
assert_eq yes "$([[ $run_b != "$run_a" ]] && echo yes || echo no)" 'the new run is not the first run'
# Run A now also holds a descendant of 680 that would spawn if 680 counted as collected there.
jq '(.items[] | select(.n == 693)) |= (.state = "queued" | .needs = [680])' "$run_a" >"$run_a.tmp" && mv "$run_a.tmp" "$run_a"
ship "$wt2" lib/core.sh 10 green
printf '{"number":10,"state":"open","head":{"sha":"%s"}}' "$(git -C "$wt2" rev-parse HEAD)" >"$WORK/pr10.json"
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-10.json"
printf 'api repos/acme/widget/pulls/10\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
    "$WORK/pr10.json" "$(git -C "$wt2" rev-parse HEAD)" "$WORK/runs-10.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
"$AK" collect --issue 680 >/dev/null 2>&1
assert_eq collected "$(jq -r '.items[] | select(.n == 680) | .state' "$run_b")" 'the new run records the collection'
assert_eq 'parked queued' "$(jq -r '[.items[] | select(.n == 671 or .n == 680) | .state] | join(" ")' "$run_a")" 'the first run keeps its queued item queued'
assert_eq queued "$(jq -r '.items[] | select(.n == 693) | .state' "$run_a")" 'and spawns no descendant from it'

# The wave rule: the next wave starts only when the whole open wave is in.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_w="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt3="$repo/.worktrees/feat/issue-693"
for pair in "$wt:9" "$wt3:12"; do
    printf 'x%s\n' "${pair##*:}" >"${pair%%:*}/lib/core.sh"
    git -C "${pair%%:*}" add -A && git -C "${pair%%:*}" commit -qm work && git -C "${pair%%:*}" push -q origin HEAD
    h=$(git -C "${pair%%:*}" rev-parse HEAD)
    printf '{"number":%s,"state":"open","head":{"sha":"%s"}}' "${pair##*:}" "$h" >"$WORK/pr-${pair##*:}.json"
    printf 'api repos/acme/widget/pulls/%s\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
        "${pair##*:}" "$WORK/pr-${pair##*:}.json" "$h" "$WORK/runs-head.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
    printf 'pr=https://github.com/acme/widget/pull/%s\nci=green\nreview=done\nhead=%s\nnote=n\n' "${pair##*:}" "$h" >"${pair%%:*}/.ak/result"
done
printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-head.json"
out=$("$AK" collect --issue 671 2>&1)
assert_not_contains "$out" 'spawn' 'a collected wave-1 issue spawns nothing'
assert_eq queued "$(jq -r '.items[] | select(.n == 680) | .state' "$run_w")" 'and the wave-2 item stays queued'

printf '{"run":"pr-run","items":[{"kind":"pr","n":44,"state":"spawned","worktree":"%s"}]}\n' "$wt" >"$repo/.ak/runs/pr-run.json"
printf 'pr-run\n' >"$repo/.ak/runs/current"
out=$("$AK" collect --wave 2>&1); rc=$?
assert_eq 1 "$rc" 'collect --wave refuses while a wave-1 worker is out'
assert_contains "$out" 'wave 1 is still open: 693' 'and names the open issues'
assert_not_contains "$out" 'workers live=' 'a finished worker that only needs collecting is not called live'
assert_contains "$out" 'fix: ak wait' 'and the command that waits'
"$AK" collect --issue 693 >/dev/null 2>&1
out=$("$AK" collect --wave 2>&1); rc=$?
assert_eq 0 "$rc" 'collect --wave succeeds with the whole wave in'
assert_contains "$out" 'spawn issue=680 ' 'and spawns the wave-2 item'
assert_eq feat/issue-671 "$(cat "$repo/.worktrees/feat/issue-680/.ak/base")" 'stacked on its predecessor branch'
assert_eq 2 "$(jq -r .open_wave "$run_w")" 'and the run opens wave 2'

# A failed item holds its dependents, transitively; the rest of the wave still starts.
jq '.open_wave = 1 | (.items[] | select(.n == 671)).state = "parked" | (.items[] | select(.n == 693)).state = "collected" |
    (.items[] | select(.n == 680)) |= (.state = "queued" | .worktree = "") |
    .items += [{kind:"issue",n:692,wave:3,worktree:"",branch:"feat/issue-692",state:"queued",needs:[680]},
               {kind:"issue",n:690,wave:2,worktree:"",branch:"feat/issue-690",state:"queued",needs:[693]}]' "$run_w" >"$run_w.tmp" && mv "$run_w.tmp" "$run_w"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'held issue=680 reason=waits-on-parked-#671' 'a dependent of a parked item is held'
assert_contains "$out" 'held issue=692 reason=waits-on-held-#680' 'and so is its own dependent'
assert_contains "$out" 'spawn issue=690 ' 'the other wave-2 item spawns'
assert_not_contains "$out" 'spawn issue=680' 'the held item does not'
assert_eq 'held held' "$(jq -r '[.items[] | select(.n == 680 or .n == 692) | .state] | join(" ")' "$run_w")" 'the run records both as held'
jq '(.items[] | select(.n == 690)).state = "collected"' "$run_w" >"$run_w.tmp" && mv "$run_w.tmp" "$run_w"
out=$("$AK" plan --issue 680 2>&1)
assert_contains "$out" 'spawn issue=680 ' 'plan --issue plans a held item again'

# green_pr WORKTREE PR: commit and push a change, answer the PR's live reads for that head, and write the green result.
green_pr() {
    local head
    printf 'x%s\n' "$RANDOM" >>"$1/lib/core.sh"
    git -C "$1" add -A && git -C "$1" commit -qm work && git -C "$1" push -q origin HEAD
    head=$(git -C "$1" rev-parse HEAD)
    printf '{"number":%s,"state":"open","head":{"sha":"%s"}}' "$2" "$head" >"$WORK/pr-$2.json"
    printf '{"check_runs":[{"name":"lint","status":"completed","conclusion":"success"}]}' >"$WORK/runs-ok2.json"
    printf 'api repos/acme/widget/pulls/%s\t%s\t0\napi repos/acme/widget/commits/%s/check-runs*\t%s\t0\n%s\n' \
        "$2" "$WORK/pr-$2.json" "$head" "$WORK/runs-ok2.json" "$(cat "$FAKE_GH_ROUTES")" >"$FAKE_GH_ROUTES"
    printf 'pr=https://github.com/acme/widget/pull/%s\nci=green\nreview=done\nhead=%s\nnote=n\n' "$2" "$head" >"$1/.ak/result"
}

# Red and blocked items are settled for the wave: their dependents are held, the rest of the next wave starts, and a
# later green collect frees what was held.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_r="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt3="$repo/.worktrees/feat/issue-693"
jq '.items += [{kind:"issue",n:691,wave:3,worktree:"",branch:"feat/issue-691",state:"queued",needs:[680]},
    {kind:"issue",n:690,wave:2,worktree:"",branch:"feat/issue-690",state:"queued",needs:[693]}]' "$run_r" >"$run_r.tmp" && mv "$run_r.tmp" "$run_r"
green_pr "$wt3" 12
# A collect that cannot write the run file fails; it used to go on silently.
mkdir -- "$run_r.tmp"
out=$("$AK" collect --issue 693 2>&1); rc=$?
rmdir -- "$run_r.tmp"
assert_eq 1 "$((rc != 0))" 'a collect whose run file write fails exits non-zero'
assert_eq spawned "$(jq -r '.items[] | select(.n == 693) | .state' "$run_r")" 'and records nothing'
"$AK" collect --issue 693 >/dev/null 2>&1
printf 'pr=https://github.com/acme/widget/pull/9\nci=red\nreview=done\nhead=abc\nnote=lint\n' >"$wt/.ak/result"
"$AK" collect --issue 671 >/dev/null 2>&1
assert_eq red "$(jq -r '.items[] | select(.n == 671) | .state' "$run_r")" 'a red issue is recorded as red'
out=$("$AK" collect --wave 2>&1); rc=$?
assert_eq 0 "$rc" 'a red item does not keep the wave open'
assert_contains "$out" 'held issue=680 reason=waits-on-red-#671' 'its dependent is held'
assert_contains "$out" 'held issue=691 reason=waits-on-held-#680' 'and that dependent own dependent'
assert_contains "$out" 'spawn issue=690 ' 'the rest of the next wave starts'
assert_not_contains "$out" 'wave=done' 'queued work is not reported as done'
green_pr "$wt" 9
out=$("$AK" collect --issue 671 2>&1)
assert_eq collected "$(jq -r '.items[] | select(.n == 671) | .state' "$run_r")" 'the red issue collects once it is green'
jq '(.items[] | select(.n == 690)).state = "collected"' "$run_r" >"$run_r.tmp" && mv "$run_r.tmp" "$run_r"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'spawn issue=680 ' 'the next wave releases what was held behind it'
assert_not_contains "$out" 'wave=done' 'with 691 still queued the run is not done'
jq '(.items[] | select(.n == 680)).state = "collected"' "$run_r" >"$run_r.tmp" && mv "$run_r.tmp" "$run_r"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'spawn issue=691 ' 'the last wave spawns'
assert_not_contains "$out" 'wave=done' 'a spawned last wave is not done yet'
jq '(.items[] | select(.n == 691)).state = "collected"' "$run_r" >"$run_r.tmp" && mv "$run_r.tmp" "$run_r"
out=$("$AK" collect --wave 2>&1)
assert_eq 'wave=done' "$out" 'everything collected reads wave=done'
# wave=done comes after every settled wave's item lines, so the root reports without reading the summary files (bench
# 2026-10-27: 5 of 12 roots spent their last turn on `cat .ak/runs/*.summary`). Only this run's waves count, in order.
run_id=$(basename -- "$run_r" .json)
printf 'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green review=done note=n\nwave=1 settled=1/1 summary=x\n' \
    >"$repo/.ak/runs/$run_id.wave1.summary"
printf 'issue=691 pr=https://github.com/acme/widget/pull/14 ci=green review=done note=n\nwave=3 settled=1/1 summary=y\n' \
    >"$repo/.ak/runs/$run_id.wave3.summary"
printf 'issue=999 pr=other\n' >"$repo/.ak/runs/other-run.wave1.summary"
out=$("$AK" collect --wave 2>&1)
assert_eq $'issue=671 pr=https://github.com/acme/widget/pull/9 ci=green review=done note=n\nissue=691 pr=https://github.com/acme/widget/pull/14 ci=green review=done note=n\nwave=done' \
    "$out" 'wave=done follows each wave summary line of this run, in wave order'
rm -f -- "$repo/.ak/runs/$run_id".wave*.summary "$repo/.ak/runs/other-run.wave1.summary"

# A blocked item holds its dependents the same way.
jq '(.items[] | select(.n == 680)) |= (.state = "queued" | .worktree = "") | (.items[] | select(.n == 691)).state = "queued" |
    (.items[] | select(.n == 671)).state = "blocked" | .open_wave = 1' "$run_r" >"$run_r.tmp" && mv "$run_r.tmp" "$run_r"
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'held issue=680 reason=waits-on-blocked-#671' 'a blocked item holds its dependent'

# A held dependent does not defeat the re-planned park: the earlier run releases it when the park ships.
rm -rf -- "$WORK/repo" "$WORK/origin.git"
: >"$FAKE_GH_ROUTES"
repo=$(board_repo)
cd "$repo" || exit 1
standard_board
"$AK" plan --serialize >/dev/null 2>&1
run_a="$repo/.ak/runs/$(cat "$repo/.ak/runs/current").json"
wt="$repo/.worktrees/feat/issue-671" wt2="$repo/.worktrees/feat/issue-680" wt3="$repo/.worktrees/feat/issue-693"
printf 'pr=none\nci=none\nreview=skipped\nhead=abc\nnote=parked: protected path\n' >"$wt/.ak/result"
"$AK" collect --issue 671 >/dev/null 2>&1
green_pr "$wt3" 12
"$AK" collect --issue 693 >/dev/null 2>&1
out=$("$AK" collect --wave 2>&1)
assert_contains "$out" 'held issue=680 reason=waits-on-parked-#671' 'the park holds its dependent'
assert_contains "$out" 'wave=done' 'and nothing else is queued'
"$AK" plan --issue 671 >/dev/null 2>&1
green_pr "$wt" 9
out=$("$AK" collect --issue 671 2>&1)
assert_contains "$out" "spawn issue=680 cwd=$wt2 " 'the earlier run releases the dependent it held'
assert_eq spawned "$(jq -r '.items[] | select(.n == 680) | .state' "$run_a")" 'and records it as out'

# A PR that no run holds is planned by ak pr-plan; the fix line used to plan an issue with the PR's number.
out=$("$AK" collect --pr 842 2>&1); rc=$?
assert_eq 1 "$rc" 'a PR no run holds is refused'
assert_contains "$out" 'ak: pr 842 is not in any run' 'the refusal names the PR'
assert_contains "$out" 'fix: ak pr-plan --pr 842' 'the fix line plans the PR, not an issue of that number'
out=$("$AK" collect --issue 842 2>&1)
assert_contains "$out" 'fix: ak plan --issue 842' 'an issue no run holds is still planned by ak plan'

finish
