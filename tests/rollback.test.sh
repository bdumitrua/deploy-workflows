#!/usr/bin/env bash
# The plan and revert steps of .github/workflows/rollback.yml, run as they are
# written there: the run blocks are cut out of the YAML and executed against a
# fake gh and throwaway git repositories. Needs bash, git, jq.
#   bash tests/rollback.test.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
wf=.github/workflows/rollback.yml
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export WORK=$work

# A run block: from the "run: |" after the line matching $1 to the line matching $2 (or the end), dedented
cut_run() {
    awk -v from="$1" -v to="${2:-}" '
        index($0, from) { p = 1 }
        s && to != "" && index($0, to) { exit }
        s { print }
        p && /run: \|/ { s = 1 }' "$wf" | sed 's/^          //'
}
cut_run "- id: plan" "# Nested call" >"$work/plan.sh"
cut_run "- name: Open the revert PR" >"$work/revert.sh"
[[ -s $work/plan.sh && -s $work/revert.sh ]] || {
    echo "cannot find the plan or revert step in $wf"
    exit 1
}

# Fake gh. api: run history ($FIX/runs.json), rolled-back tags ($FIX/tags.json), commit lookup.
# pr list: $WORK/prs, one "head state url" per line. pr create: appends a line, saves its arguments.
mkdir "$work/bin"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [[ $1 == api ]]; then
    path=$2 expr=.
    shift 2
    while (($#)); do
        [[ $1 == --jq ]] && expr=$2 && shift
        shift
    done
    case $path in
        */actions/workflows/*) jq -rc "$expr" "$FIX/runs.json" ;;
        */git/matching-refs/*) jq -rc "$expr" "$FIX/tags.json" ;;
        */commits/*)
            sha=$(jq -r --arg p "${path##*/}" '.workflow_runs[].head_sha | select(startswith($p))' "$FIX/runs.json" | head -1)
            [[ -n $sha ]] || exit 1
            jq -n --arg s "$sha" '{sha: $s}' | jq -r "$expr" ;;
        *) exit 1 ;;
    esac
    exit
fi
head=$(sed -n 's/.* --head \([^ ]*\) .*/\1/p' <<<" $* ")
case $2 in
    list) [[ -f $WORK/prs ]] && awk -v h="$head" '$1 == h { print $2, $3; exit }' "$WORK/prs"; exit 0 ;;
    create)
        [[ -f $WORK/refuse ]] && exit 1
        echo "$head OPEN https://example.test/pr/1" >>"$WORK/prs"
        printf '%s\n' "$@" >"$WORK/created" ;;
esac
EOF
chmod +x "$work/bin/gh"

passed=0 failed=0
result() { # name, 0 for pass
    if [[ $2 == 0 ]]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL $1"
        sed 's/^/    /' "$work/log" 2>/dev/null
    fi
}

# ---- plan ----

sha() { printf '%040d' 0 | tr 0 "$1"; }
F=$(sha d) G=$(sha a) X=$(sha b) Y=$(sha c) B=$(sha e) C=$(sha f)
run() { # sha status conclusion started
    jq -nc --arg sha "$1" --arg st "$2" --arg c "$3" --arg t "$4" \
        '{head_sha: $sha, head_branch: "main", status: $st, conclusion: (if $c == "-" then null else $c end), run_started_at: $t}'
}
plan() { # name, to, rolled-back shas, expected ("refused: <text>" or "<bad> <good> <undone>"), runs...
    local name=$1 to=$2 tags=$3 want=$4 got
    shift 4
    export FIX=$work/plan/$name
    mkdir -p "$FIX"
    printf '%s\n' "$@" | jq -s '{workflow_runs: .}' >"$FIX/runs.json"
    tr " " "\n" <<<"$tags" | jq -R 'select(. != "") | {ref: "refs/tags/rolled-back/\(.)"}' | jq -s . >"$FIX/tags.json"
    : >"$FIX/out"
    if (cd "$FIX" && PATH=$work/bin:$PATH TO=$to WORKFLOW=deploy.yml GITHUB_REPOSITORY=o/r \
        GITHUB_OUTPUT=$FIX/out GITHUB_STEP_SUMMARY=/dev/null bash -eo pipefail "$work/plan.sh") >"$work/log" 2>&1; then
        got="$(sed -n 's/^bad=//p' "$FIX/out") $(sed -n 's/^good=//p' "$FIX/out") $(sed -n 's/^undone=//p' "$FIX/out")"
    else
        got="refused: $(sed -n 's/^::error:://p' "$work/log")"
    fi
    [[ $got == "$want"* ]]
    result "$name (got: $got)" $?
}

F1=$(run "$F" completed success 2026-12-01T00:00:00Z)
G2=$(run "$G" completed success 2026-12-02T00:00:00Z)
X3=$(run "$X" completed success 2026-12-03T00:00:00Z)
Y5=$(run "$Y" completed success 2026-12-05T00:00:00Z)

plan "ROLL-1 refuses while a deploy runs" "" "" "refused: a deploy is running" \
    "$G2" "$X3" "$(run "$Y" in_progress - 2026-12-06T00:00:00Z)"
plan "ROLL-2 rolls a green deploy back to the one before" "" "" "$X $G $X" "$F1" "$G2" "$X3"
plan "ROLL-2 rolls a red deploy back too" "" "" "$B $G $B" \
    "$F1" "$G2" "$(run "$B" completed failure 2026-12-04T00:00:00Z)"
plan "ROLL-2 ignores cancelled runs" "" "" "$X $G $X" \
    "$G2" "$X3" "$(run "$C" completed cancelled 2026-12-04T00:00:00Z)"
plan "ROLL-2 skips earlier deploys of the same commit" "" "" "$X $G $X" \
    "$G2" "$(run "$X" completed success 2026-12-02T06:00:00Z)" "$X3"
plan "ROLL-3 never targets a rolled-back release" "" "$X" "$Y $G $X $Y" "$F1" "$G2" "$X3" "$Y5"
plan "ROLL-4 takes a short to" "ddddddd" "" "$X $F $G $X" "$F1" "$G2" "$X3"
plan "ROLL-4 refuses a to never deployed green" "eeeeeee" "" "refused: $B was never deployed successfully" \
    "$G2" "$(run "$B" completed failure 2026-12-02T12:00:00Z)" "$X3"
plan "ROLL-4 refuses the last deploy as to" "bbbbbbb" "" "refused: $X is the last deploy itself" "$G2" "$X3"
plan "ROLL-4 refuses a to that is not a SHA" "main" "" "refused: to must be a commit SHA" "$G2" "$X3"
plan "ROLL-5 refuses with nothing before" "" "" "refused: no successful deploy before $X" "$X3"
plan "ROLL-5 refuses with no deploys" "" "" "refused: deploy.yml has no finished deploy"
plan "ROLL-10 a second run plans the same" "" "$X" "$X $G $X" "$F1" "$G2" "$X3"

# ---- revert ----

g() { git -C "$work/clone" "$@"; }
remote() { git -C "$work/origin.git" "$@"; }
commit() { # file content message → sha
    printf '%s\n' "$2" >"$work/clone/$1"
    g add "$1" && g commit -qm "$3" && g rev-parse HEAD
}
fresh() { # main: base, G (good), two feature commits, X (bad)
    rm -rf "$work/origin.git" "$work/clone" "$work/prs" "$work/created" "$work/refuse"
    git init -q --bare -b main "$work/origin.git"
    git clone -q "$work/origin.git" "$work/clone" 2>/dev/null
    g config user.name test && g config user.email test@example.test
    commit a.txt 1 base >/dev/null
    G=$(commit b.txt 1 "good release")
    commit a.txt 2 "feature part 1" >/dev/null
    X=$(commit c.txt new "feature part 2")
    g push -q origin main
}
revert() { # [good]: runs the step on main; returns its status
    g switch -q main
    (cd "$work/clone" && PATH=$work/bin:$PATH BAD=$X GOOD=${1:-$G} BRANCH=main GITHUB_REPOSITORY=o/r \
        bash -eo pipefail "$work/revert.sh") >"$work/log" 2>&1
}
pr_branch() { echo "rollback/${X:0:12}"; }
same() { [[ $1 == "$2" ]]; }

fresh
revert
result "ROLL-8 the step succeeds" $?
same "$(remote rev-parse "$(pr_branch)^{tree}")" "$(g rev-parse "$G^{tree}")"
result "ROLL-8 the PR branch has the good release's files" $?
remote log -1 --format=%B "$(pr_branch)" | grep -qx "Rollback-of: $X"
result "ROLL-8 the commit carries the trailer" $?
grep -qx main "$work/created" && grep -q "feature part 1" "$work/created"
result "ROLL-8 the PR goes into the deploy branch and lists the commits" $?
revert
result "ROLL-10 a second run succeeds" $?
same "$(wc -l <"$work/prs" | tr -d " ")" 1
result "ROLL-10 a second run opens no second PR" $?

fresh
commit d.txt later "after the release" >/dev/null
g push -q origin main
revert
result "ROLL-8 commits after the bad release: the step succeeds" $?
[[ $(remote show "$(pr_branch):d.txt") == later && $(remote show "$(pr_branch):a.txt") == 1 ]] &&
    ! remote cat-file -e "$(pr_branch):c.txt" 2>/dev/null
result "ROLL-8 commits after the bad release stay, the rest is reverted" $?

fresh
commit a.txt 3 "the same line again" >/dev/null
g push -q origin main
! revert && grep -q "revert main by hand" "$work/log" && ! remote rev-parse -q --verify "$(pr_branch)" >/dev/null
result "ROLL-9 a later change to the same lines: fails, says how, pushes nothing" $?

fresh
revert
remote branch -q -f main "$(pr_branch)" && remote branch -q -D "$(pr_branch)" && : >"$work/prs"
g fetch -q origin && g switch -q main && g reset -q --hard origin/main
revert && grep -q "already reverts" "$work/log"
result "ROLL-10 the branch already holds the revert: nothing to do" $?

fresh
touch "$work/refuse"
! revert && grep -q "Allow GitHub Actions" "$work/log"
result "ROLL-11 a refused PR names the setting" $?
rm "$work/refuse"
g switch -q main && g branch -q -D "$(pr_branch)"
revert && [[ -f $work/created ]]
result "ROLL-11 re-running the job opens the PR" $?

fresh
revert "$X" && grep -q "nothing to revert" "$work/log" && [[ ! -f $work/created ]]
result "ROLL-12 the same files: no PR" $?

echo "rollback: $passed passed, $failed failed"
((failed == 0))
