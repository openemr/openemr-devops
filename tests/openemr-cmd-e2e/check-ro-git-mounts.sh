#!/usr/bin/env bash
# Check the git mounts openemr-cmd gives a running worktree stack (see
# wt_write_override in utilities/openemr-cmd/openemr-cmd): the primary .git
# read-only, with objects/, refs/, logs/ and this worktree's admin dir
# writable so in-container git can commit.
#
# Usage: check-ro-git-mounts.sh <container> <worktree-dir> <primary-dir>
#
# Runs as the host uid inside the container (the same uid apache adopts),
# so files git writes stay host-owned. Checks that:
#   1. docker reports the expected read-only and writable mounts, and git
#      in the container has automatic maintenance turned off;
#   2. git inside the container can still commit (index, objects, refs,
#      and the worktree's own HEAD/logs stay writable);
#   3. writes to every protected path fail inside the container;
#   4. none of the protected files changed on the host, no lock files
#      were left behind, and host 'git config' still writes;
#   5. host git still works after the in-container commit;
#   6. after the host rewrites config (git writes a new file and renames it
#      over the old one), the container still can't write it. A separate
#      single-file mount on config would be dropped by that rename.
# The in-container commit is left in place; the worktree is removed by
# the calling job.

set -euo pipefail

container=$1
wt_dir=$(cd "$2" && pwd -P)
primary_git=$(cd "$3/.git" && pwd -P)

gitdir_line=$(head -n 1 "${wt_dir}/.git")
admin=$(cd "${gitdir_line#gitdir: }" && pwd -P)
in_wt=/var/www/localhost/htdocs/openemr

host_uid=$(id -u)
host_gid=$(id -g)

fail() { echo "FAIL: $*" >&2; exit 1; }
cexec() { docker exec -u "${host_uid}:${host_gid}" -e HOME=/tmp -w "${in_wt}" "${container}" sh -c "$1"; }

protected_files=(
    "${primary_git}/config"
    "${admin}/commondir"
    "${admin}/config.worktree"
    "${wt_dir}/.git"
)

snapshot() {
    {
        sha256sum "${protected_files[@]}"
        find "${primary_git}/hooks" "${admin}/modules" -type f -exec sha256sum {} +
        find "${primary_git}/hooks" "${admin}/modules" "${primary_git}/worktrees" -mindepth 1 -maxdepth 1 | sort
    } | sort
}
before=$(snapshot)

echo "== 1. docker mount flags"
mounts=$(docker inspect --format '{{range .Mounts}}{{.Destination}} {{.RW}}{{"\n"}}{{end}}' "${container}")
expect_mount() {
    local dest=$1 rw=$2
    grep -Fxq "${dest} ${rw}" <<< "${mounts}" || fail "mount '${dest}' not present with RW=${rw}"
    echo "  ok ${dest} RW=${rw}"
}
expect_mount "${primary_git}" false
expect_mount "${primary_git}/objects" true
expect_mount "${primary_git}/refs" true
expect_mount "${primary_git}/logs" true
expect_mount "${admin}" true
expect_mount "${admin}/commondir" false
expect_mount "${admin}/modules" false
expect_mount "${admin}/config.worktree" false
expect_mount "${in_wt}/.git" false
# The override turns off git's automatic maintenance in the container
# (gc and pack-refs can't work against the read-only .git).
# shellcheck disable=SC2016 # expanded by sh inside the container
maint=$(cexec 'echo "$(git config --get maintenance.auto) $(git config --get gc.auto)"')
[[ "${maint}" == "false 0" ]] || fail "maintenance settings not applied in the container (got '${maint}')"
echo "  ok maintenance.auto=false gc.auto=0 in the container"

echo "== 2. in-container commit"
# Pack every ref first, as gc does on long-lived repos, so the commit has
# to move a branch that only exists in packed-refs (read-only here).
git -C "${wt_dir}" pack-refs --all
probe="ro-git-probe-${container}-$$-${RANDOM}"
# shellcheck disable=SC2310 # failure is handled by the || fail
cexec "echo '${probe}' > '${probe}.txt' && git add '${probe}.txt' \
    && git -c user.name='ro e2e' -c user.email='ro-e2e@example.invalid' -c commit.gpgsign=false \
       commit --no-verify -q -m 'test: ${probe}'" || fail "in-container commit failed"
subject=$(git -C "${wt_dir}" log -1 --format=%s)
[[ "${subject}" == "test: ${probe}" ]] || fail "host does not see the in-container commit (HEAD subject '${subject}')"
echo "  ok commit visible on host: ${subject}"
# Other everyday git operations that only write objects, refs, logs and
# the worktree's admin dir.
expect_works() {
    local what=$1 cmd=$2
    # shellcheck disable=SC2310 # failure is handled by the || fail
    cexec "${cmd}" > /dev/null 2>&1 || fail "container could not ${what}"
    echo "  ok works: ${what}"
}
gitid="git -c user.name='ro e2e' -c user.email='ro-e2e@example.invalid' -c commit.gpgsign=false"
expect_works "create and switch branches" \
    "git switch -q -c '${probe}-b' && git switch -q -"
expect_works "stash and pop" \
    "echo stash >> '${probe}.txt' && ${gitid} stash push -q && git stash pop -q && git checkout -q -- '${probe}.txt'"
expect_works "commit when auto gc triggers (gc itself can't run here)" \
    "${gitid} -c gc.auto=1 -c gc.autoDetach=false commit -q --allow-empty --no-verify -m 'test: ${probe} gc'"

echo "== 3. writes to protected paths fail in the container"
expect_blocked() {
    local what=$1 cmd=$2
    # shellcheck disable=SC2310 # a failing command is the expected result
    if cexec "${cmd}" > /dev/null 2>&1; then
        fail "container could ${what}"
    fi
    echo "  ok blocked: ${what}"
}
expect_blocked "add a hook" "touch '${primary_git}/hooks/pre-commit-ro-probe'"
expect_blocked "append to config" "echo '[x]' >> '${primary_git}/config'"
expect_blocked "set config via git" "git config core.fsmonitor 'echo ro-probe'"
expect_blocked "set config via git --file" "git config --file '${primary_git}/config' core.hooksPath /tmp"
expect_blocked "create primary config.worktree" "echo '[x]' > '${primary_git}/config.worktree'"
expect_blocked "write worktree config.worktree" "echo '[x]' >> '${admin}/config.worktree'"
expect_blocked "replace worktree config.worktree" "mv '${admin}/config.worktree' '${admin}/ro-probe'"
expect_blocked "write info/attributes" "mkdir -p '${primary_git}/info' && echo '* filter=x' >> '${primary_git}/info/attributes'"
expect_blocked "write commondir" "echo x >> '${admin}/commondir'"
expect_blocked "write the worktree .git pointer" "echo x >> '${in_wt}/.git'"
expect_blocked "add a worktrees/ entry" "mkdir '${primary_git}/worktrees/ro-probe'"
expect_blocked "write worktree modules/" "touch '${admin}/modules/ro-probe'"
for other in "${primary_git}"/worktrees/*; do
    [[ "${other}" == "${admin}" ]] && continue
    expect_blocked "write another worktree's HEAD (${other##*/})" "echo x >> '${other}/HEAD'"
done

echo "== 4. protected files unchanged on the host"
after=$(snapshot)
if [[ "${before}" != "${after}" ]]; then
    diff <(echo "${before}") <(echo "${after}") || true
    fail "protected paths changed on the host"
fi
# A refused config write must not leave config.lock behind, or host
# 'git config' would fail until it's removed.
leftover=$(find "${primary_git}" "${admin}" -maxdepth 1 \( -name 'config.lock' -o -name 'config.worktree.lock' -o -name 'ro-probe' \))
[[ -z "${leftover}" ]] || fail "left behind on the host: ${leftover}"
git -C "${wt_dir}" config --local openemr-cmd-ro-probe.check ok || fail "host git config write failed"
git -C "${wt_dir}" config --local --unset openemr-cmd-ro-probe.check
echo "  ok"

echo "== 5. host git still works"
status=$(git -C "${wt_dir}" status --porcelain -- "${probe}.txt") || fail "host git status failed"
[[ -z "${status}" ]] || fail "committed file still shows as changed on the host: ${status}"
git -C "${wt_dir}" cat-file -e HEAD:"${probe}.txt" || fail "committed file not readable from host git"
echo "  ok"

echo "== 6. config stays read-only after the host rewrites it"
git -C "${wt_dir}" config --local openemr-cmd-ro-probe.rewrite ok
expect_blocked "append to config after a host rewrite" "echo '[x]' >> '${primary_git}/config'"
expect_blocked "set config via git after a host rewrite" "git config core.fsmonitor 'echo ro-probe'"
git -C "${wt_dir}" config --local --unset openemr-cmd-ro-probe.rewrite
if grep -q 'ro-probe' "${primary_git}/config"; then
    fail "container content found in the host config"
fi

echo "read-only git mounts verified for ${container}"
