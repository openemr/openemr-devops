# BATS: wt_write_override mounts the host-git control files read-only.
#
# The primary repo's .git is bind-mounted RW so in-container git works.
# On top of it, the files the host's git reads to decide what to run
# (hooks/, config, modules/) and the pointers that pick the git directory
# (.git/worktrees/ with each commondir, and the worktree's .git file) are
# mounted read-only, with this worktree's own admin dir writable again.
# These tests pin the emitted mounts, their order, and the guards.

load '../test_helper/bats-support/load'
load '../test_helper/bats-assert/load'
load 'helpers'

setup() {
    SCRIPT="$(oc_script_path)"
    [[ -x "$SCRIPT" ]] || skip "openemr-cmd script not found"
    TMP_PARENT=$(oc_mktempdir)
    TMP_ROOT="${TMP_PARENT}/primary"
    mkdir -p "${TMP_ROOT}"
    oc_init_repo_with_fixtures "${TMP_ROOT}"
    STUB_DIR=$(oc_make_docker_stub_dir)
    STATE_FILE="${TMP_ROOT}/.worktrees.json"
    # Paths in the override are fully resolved (macOS /tmp -> /private/tmp).
    PARENT_REAL=$(cd "${TMP_PARENT}" && pwd -P)
    GIT_REAL="${PARENT_REAL}/primary/.git"
    export TMP_PARENT TMP_ROOT STUB_DIR STATE_FILE PARENT_REAL GIT_REAL
}

teardown() {
    [[ -n "${TMP_PARENT:-}" ]] && rm -rf "${TMP_PARENT}"
    [[ -n "${STUB_DIR:-}" ]] && rm -rf "${STUB_DIR}"
    return 0
}

oc_wt() {
    env \
        PATH="${STUB_DIR}:${PATH}" \
        OPENEMR_ROOT="${TMP_ROOT}" \
        WORKTREE_PARENT="${TMP_PARENT}" \
        WT_CANONICAL_URL="file://${TMP_ROOT}" \
        "${SCRIPT}" worktree "$@"
}

override_for() {
    echo "${TMP_PARENT}/openemr-wt-$1/docker/development-easy/docker-compose.override.yml"
}

# Print the openemr service's volume lines, in order.
openemr_volumes() {
    awk '
        /^  openemr:/ { in_svc = 1; next }
        in_svc && /^  [a-z]/ { in_svc = 0 }
        in_svc && /^    volumes:/ { in_vol = 1; next }
        in_vol && /^      - / { print; next }
        in_vol { in_vol = 0 }
    ' "$1"
}

expected_volumes() {
    local slug=$1 admin="${GIT_REAL}/worktrees/openemr-wt-$1"
    cat <<EOF
      - "${GIT_REAL}:${GIT_REAL}:rw"
      - "${GIT_REAL}/hooks:${GIT_REAL}/hooks:ro"
      - "${GIT_REAL}/config:${GIT_REAL}/config:ro"
      - "${GIT_REAL}/worktrees:${GIT_REAL}/worktrees:ro"
      - "${admin}:${admin}:rw"
      - "${admin}/commondir:${admin}/commondir:ro"
      - "${admin}/modules:${admin}/modules:ro"
      - "${PARENT_REAL}/openemr-wt-${slug}/.git:/var/www/localhost/htdocs/openemr/.git:ro"
      - "${GIT_REAL}/config.worktree:${GIT_REAL}/config.worktree:ro"
      - "${admin}/config.worktree:${admin}/config.worktree:ro"
EOF
}

@test "git_ro: add emits the read-only git mounts in order after the RW .git mount" {
    oc_wt add ro-order -b --env easy >/dev/null
    local override
    override=$(override_for ro-order)
    [[ -f "${override}" ]] || fail "override file missing"

    run openemr_volumes "${override}"
    assert_success
    assert_output "$(expected_volumes ro-order)"
}

@test "git_ro: every mount source exists on the host after add" {
    oc_wt add ro-src -b --env easy >/dev/null
    local line src
    while IFS= read -r line; do
        src=${line#*\"}
        src=${src%%:*}
        [[ -e "${src}" ]] || fail "mount source missing: ${src}"
    done < <(openemr_volumes "$(override_for ro-src)")
}

@test "git_ro: modules/ is mounted read-only when the primary has submodules" {
    mkdir -p "${TMP_ROOT}/.git/modules/sub"
    oc_wt add ro-mod -b --env easy >/dev/null

    run openemr_volumes "$(override_for ro-mod)"
    assert_success
    assert_line "      - \"${GIT_REAL}/modules:${GIT_REAL}/modules:ro\""
}

@test "git_ro: no modules/ mount when the primary has no submodules" {
    rm -rf "${TMP_ROOT}/.git/modules"
    oc_wt add ro-nomod -b --env easy >/dev/null

    run openemr_volumes "$(override_for ro-nomod)"
    assert_success
    refute_output --partial "${GIT_REAL}/modules:"
}

@test "git_ro: creates a missing hooks/ as the current user" {
    rm -rf "${TMP_ROOT}/.git/hooks"
    oc_wt add ro-hooks -b --env easy >/dev/null

    [[ -d "${TMP_ROOT}/.git/hooks" ]] || fail "hooks/ not created"
    [[ -O "${TMP_ROOT}/.git/hooks" ]] || fail "hooks/ not owned by the current user"
}

@test "git_ro: regen emits the same read-only mounts" {
    oc_wt add ro-regen -b --env easy >/dev/null
    local override
    override=$(override_for ro-regen)
    : > "${override}"

    run oc_wt regen ro-regen
    assert_success
    run openemr_volumes "${override}"
    assert_success
    assert_output "$(expected_volumes ro-regen)"
}

@test "git_ro: refuses when the primary .git/hooks is a symlink" {
    rm -rf "${TMP_ROOT}/.git/hooks"
    mkdir -p "${TMP_PARENT}/elsewhere"
    ln -s "${TMP_PARENT}/elsewhere" "${TMP_ROOT}/.git/hooks"

    run oc_wt add ro-hooklink -b --env easy
    assert_failure
    assert_output --partial "hooks' is a symlink"
}

@test "git_ro: regen refuses when the worktree .git pointer leaves .git/worktrees/" {
    oc_wt add ro-ptr -b --env easy >/dev/null
    mkdir -p "${TMP_PARENT}/fake-gitdir"
    : > "${TMP_PARENT}/fake-gitdir/commondir"
    printf 'gitdir: %s\n' "${TMP_PARENT}/fake-gitdir" > "${TMP_PARENT}/openemr-wt-ro-ptr/.git"

    run oc_wt regen ro-ptr
    assert_failure
    assert_output --partial "is not directly under"
}

@test "git_ro: creates the worktree's own modules/ as the current user" {
    oc_wt add ro-wtmod -b --env easy >/dev/null
    local admin="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtmod"
    [[ -d "${admin}/modules" ]] || fail "worktree modules/ not created"
    [[ -O "${admin}/modules" ]] || fail "worktree modules/ not owned by the current user"
}

@test "git_ro: config.worktree files mounted read-only when extensions.worktreeConfig is on" {
    git -C "${TMP_ROOT}" config extensions.worktreeConfig true
    oc_wt add ro-wtcfg -b --env easy >/dev/null
    local admin="${GIT_REAL}/worktrees/openemr-wt-ro-wtcfg"
    [[ -f "${TMP_ROOT}/.git/config.worktree" ]] || fail "primary config.worktree not created"
    [[ -f "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtcfg/config.worktree" ]] || fail "worktree config.worktree not created"

    run openemr_volumes "$(override_for ro-wtcfg)"
    assert_success
    assert_line "      - \"${GIT_REAL}/config.worktree:${GIT_REAL}/config.worktree:ro\""
    assert_line "      - \"${admin}/config.worktree:${admin}/config.worktree:ro\""
}

@test "git_ro: config.worktree files created and mounted read-only when extensions.worktreeConfig is off" {
    oc_wt add ro-nowtcfg -b --env easy >/dev/null
    local admin="${GIT_REAL}/worktrees/openemr-wt-ro-nowtcfg"
    [[ -f "${TMP_ROOT}/.git/config.worktree" && ! -s "${TMP_ROOT}/.git/config.worktree" ]] || fail "primary config.worktree not created empty"
    [[ -f "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-nowtcfg/config.worktree" ]] || fail "worktree config.worktree not created"

    run openemr_volumes "$(override_for ro-nowtcfg)"
    assert_success
    assert_line "      - \"${GIT_REAL}/config.worktree:${GIT_REAL}/config.worktree:ro\""
    assert_line "      - \"${admin}/config.worktree:${admin}/config.worktree:ro\""
}

@test "git_ro: warns about a config.worktree that already has content" {
    oc_wt add ro-wtwarn -b --env easy >/dev/null
    printf '[core]\n\thooksPath = .githooks\n' > "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtwarn/config.worktree"

    run oc_wt regen ro-wtwarn
    assert_success
    assert_output --partial "openemr-wt-ro-wtwarn/config.worktree' is not empty"
    grep -q hooksPath "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtwarn/config.worktree" || fail "existing content was changed"
}

@test "git_ro: refuses when a config.worktree is a symlink" {
    : > "${TMP_PARENT}/elsewhere-cfg"
    ln -s "${TMP_PARENT}/elsewhere-cfg" "${TMP_ROOT}/.git/config.worktree"

    run oc_wt add ro-wtcfglink -b --env easy
    assert_failure
    assert_output --partial "config.worktree' is a symlink"
}
