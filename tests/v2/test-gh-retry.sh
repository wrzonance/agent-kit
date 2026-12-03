#!/usr/bin/env bash
# gh() retries transient failures safely: reads on resets, writes only on rate limits, refusals never.
TEST_NAME=v2-gh-retry
# shellcheck source=lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=../../v2/lib/common.sh
source "$REPO/v2/lib/common.sh"

# A gh that fails with $FAIL_MSG (exit $FAIL_RC) for the first $FAIL_TIMES calls, then succeeds. Calls are counted.
mkdir "$WORK/bin"
cat >"$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
n=$(($(cat "$WORK/count" 2>/dev/null || echo 0) + 1))
echo "$n" >"$WORK/count"
if ((n <= FAIL_TIMES)); then echo "$FAIL_MSG" >&2; [[ -z ${FAIL_OUT:-} ]] || echo "$FAIL_OUT"; exit "${FAIL_RC:-1}"; fi
echo ok
STUB
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" WORK AK_GH_RETRY_SLEEP=0

# attempt FAIL_TIMES MSG ARGS...: run gh, leaving stdout in $out, stderr in $err, status in $rc, calls in $calls.
attempt() {
    FAIL_TIMES=$1 FAIL_MSG=$2
    export FAIL_TIMES FAIL_MSG
    shift 2
    rm -f "$WORK/count"
    rc=0
    out=$(gh "$@" 2>"$WORK/err") || rc=$?
    err=$(cat "$WORK/err")
    calls=$(cat "$WORK/count")
}

attempt 2 'read tcp: connection reset by peer' api repos/o/r/issues
assert_eq '0 ok 3' "$rc $out $calls" 'a GET is retried on a reset until it succeeds'
assert_eq '' "$err" 'a recovered GET leaves no stderr behind'

attempt 9 'Post: EOF' api -X POST repos/o/r/pulls -f title=x
assert_eq '1 1' "$rc $calls" 'a POST is not retried on a reset'
assert_eq 'Post: EOF' "$err" 'the failed POST keeps its stderr'

attempt 1 'You have exceeded a secondary rate limit' api repos/o/r/issues/1/comments -f body=x
assert_eq '0 ok 2' "$rc $out $calls" 'a POST is retried on a secondary rate limit'

attempt 9 'HTTP 422: Validation Failed' api repos/o/r/pulls -X GET
assert_eq '1 1' "$rc $calls" 'a 422 is never retried'

FAIL_RC=4 attempt 9 'HTTP 503: unavailable' api repos/o/r/issues
assert_eq '4 3' "$rc $calls" 'a persistent transient failure stops after 3 attempts with its exit code'
assert_eq 'HTTP 503: unavailable' "$err" 'only the final attempt stderr is emitted'

attempt 1 'connection reset' pr ready 5
assert_eq '0 2' "$rc $calls" 'the idempotent pr ready is retried on a reset'

attempt 1 'connection reset' pr merge 5
assert_eq '1 1' "$rc $calls" 'pr merge is not retried on a reset'

attempt 1 'connection reset' api graphql -f query='query { repository { id } }' -F number=5
assert_eq '0 2' "$rc $calls" 'a GraphQL query is retried on a reset'

printf '  {\n repository { id } }' >"$WORK/q.graphql"
attempt 1 'connection reset' api graphql -F query=@"$WORK/q.graphql"
assert_eq '0 2' "$rc $calls" 'a GraphQL query read from a file is retried on a reset'

attempt 1 'connection reset' api graphql -f query='mutation { x }'
assert_eq '1 1' "$rc $calls" 'a GraphQL mutation is not retried on a reset'

attempt 1 'connection reset' api graphql -F query=@"$WORK/missing.graphql"
assert_eq '1 1' "$rc $calls" 'a GraphQL query that cannot be read counts as a write'

# stdout is response payload, never a retry signal: only gh's own stderr diagnostic is matched.
stdout_noise() {
    FAIL_TIMES=9 FAIL_MSG=$1 FAIL_OUT=$2
    export FAIL_TIMES FAIL_MSG FAIL_OUT
    shift 2
    rm -f "$WORK/count"
    rc=0
    gh "$@" >/dev/null 2>&1 || rc=$?
    calls=$(cat "$WORK/count")
    unset FAIL_OUT
}
stdout_noise 'gh: Not Found (HTTP 404)' '{"message":"unexpected EOF HTTP 502 "}' api repos/o/r/issues/9
assert_eq '1 1' "$rc $calls" 'a read whose stdout mentions EOF/502 but whose stderr is a 404 is not retried'
stdout_noise 'gh: Unprocessable (HTTP 422)' 'too many requests' api -X POST repos/o/r/issues -f title=x
assert_eq '1 1' "$rc $calls" 'a write whose stdout mentions too many requests but whose stderr is a 422 is not retried'

# Attached flag forms classify like the separated ones; a stdin body never retries.
while IFS='|' read -r msg label; do
    read -ra argv <<<"${label%%#*}"
    attempt 1 "$msg" "${argv[@]}"
    assert_eq '1 1' "$rc $calls" "not retried: ${label%%#*}"
done <<'TABLE'
read: EOF|api --method=POST repos/o/r/issues/1/comments
read: EOF|api -XPOST repos/o/r/issues/1/comments
read: EOF|api --raw-field=body=x repos/o/r/issues/1/comments
read: EOF|api -fbody=x repos/o/r/issues/1/comments
read: EOF|api --input=/dev/null repos/o/r/issues/1/comments
secondary rate limit|api repos/o/r/issues/1/comments -F body=@-
secondary rate limit|api repos/o/r/issues/1/comments --input=-
secondary rate limit|api repos/o/r/issues/1/comments --input -
secondary rate limit|pr comment 5 -F -
TABLE
for form in --method=GET -XGET -Xget; do
    attempt 1 'connection reset' api "$form" repos/o/r/issues -f state=open
    assert_eq '0 2' "$rc $calls" "an attached $form read is retried on a reset"
done

export AK_GH_RETRY_SLEEP='3 3'
sleep() { echo "slept $1" >>"$WORK/sleeps"; }
attempt 1 'HTTP 502' api repos/o/r
assert_eq 'slept 3' "$(cat "$WORK/sleeps")" 'AK_GH_RETRY_SLEEP sets the backoff'
export AK_GH_RETRY_SLEEP=0
unset -f sleep
: >"$WORK/sleeps"
sleep() { echo "slept $1" >>"$WORK/sleeps"; }
attempt 2 'HTTP 502' api repos/o/r
assert_eq '' "$(cat "$WORK/sleeps")" 'AK_GH_RETRY_SLEEP=0 never sleeps'
finish
