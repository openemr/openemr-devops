# BATS: wt_write_override mounts the primary .git read-only.
#
# The primary repo's .git is bind-mounted read-only so code in the
# container can't change what the host's git runs or reads (hooks/,
# config, modules/, the other worktrees). objects/, refs/, logs/ and this
# worktree's own admin dir are writable again so in-container git can
# commit; the admin dir's commondir, modules/ and config.worktree and the
# worktree's .git pointer stay read-only. These tests pin the emitted
# mounts, their order, and the guards.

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
      - "${GIT_REAL}:${GIT_REAL}:ro"
      - "${GIT_REAL}/objects:${GIT_REAL}/objects:rw"
      - "${GIT_REAL}/refs:${GIT_REAL}/refs:rw"
      - "${GIT_REAL}/logs:${GIT_REAL}/logs:rw"
      - "${admin}:${admin}:rw"
      - "${admin}/commondir:${admin}/commondir:ro"
      - "${admin}/modules:${admin}/modules:ro"
      - "${admin}/config.worktree:${admin}/config.worktree:ro"
      - "${PARENT_REAL}/openemr-wt-${slug}/.git:/var/www/localhost/htdocs/openemr/.git:ro"
EOF
}

@test "git_ro: add emits the read-only .git mount and the writable subpaths in order" {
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

@test "git_ro: no separate mounts for hooks/, config or modules/ (covered by the read-only base)" {
    mkdir -p "${TMP_ROOT}/.git/modules/sub"
    oc_wt add ro-base -b --env easy >/dev/null

    run openemr_volumes "$(override_for ro-base)"
    assert_success
    refute_output --partial "${GIT_REAL}/hooks:"
    refute_output --partial "${GIT_REAL}/config:"
    refute_output --partial "${GIT_REAL}/modules:"
    refute_output --partial "${GIT_REAL}/worktrees:"
    refute_output --partial "${GIT_REAL}/config.worktree:"
}

@test "git_ro: reftable/ is mounted writable when the primary uses the reftable backend" {
    mkdir -p "${TMP_ROOT}/.git/reftable"
    oc_wt add ro-reftable -b --env easy >/dev/null

    run openemr_volumes "$(override_for ro-reftable)"
    assert_success
    assert_line "      - \"${GIT_REAL}/reftable:${GIT_REAL}/reftable:rw\""
}

@test "git_ro: creates a missing logs/ as the current user" {
    # git worktree add writes reflogs itself, so remove logs/ afterwards
    # (as with core.logAllRefUpdates=false) and regenerate.
    oc_wt add ro-logs -b --env easy >/dev/null
    rm -rf "${TMP_ROOT}/.git/logs"
    run oc_wt regen ro-logs
    assert_success

    [[ -d "${TMP_ROOT}/.git/logs" ]] || fail "logs/ not created"
    [[ -O "${TMP_ROOT}/.git/logs" ]] || fail "logs/ not owned by the current user"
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

@test "git_ro: refuses when the primary .git/logs is a symlink" {
    rm -rf "${TMP_ROOT}/.git/logs"
    mkdir -p "${TMP_PARENT}/elsewhere"
    ln -s "${TMP_PARENT}/elsewhere" "${TMP_ROOT}/.git/logs"

    run oc_wt add ro-logslink -b --env easy
    assert_failure
    assert_output --partial "logs' is a symlink"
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

@test "git_ro: regen refuses when the worktree commondir is a symlink" {
    oc_wt add ro-cdlink -b --env easy >/dev/null
    local cd="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-cdlink/commondir"
    cp "${cd}" "${TMP_PARENT}/elsewhere-commondir"
    rm -f "${cd}"
    ln -s "${TMP_PARENT}/elsewhere-commondir" "${cd}"

    run oc_wt regen ro-cdlink
    assert_failure
    assert_output --partial "commondir' is a symlink"
}

@test "git_ro: creates the worktree's own modules/ as the current user" {
    oc_wt add ro-wtmod -b --env easy >/dev/null
    local admin="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtmod"
    [[ -d "${admin}/modules" ]] || fail "worktree modules/ not created"
    [[ -O "${admin}/modules" ]] || fail "worktree modules/ not owned by the current user"
}

@test "git_ro: worktree config.worktree created and mounted read-only when extensions.worktreeConfig is on" {
    git -C "${TMP_ROOT}" config extensions.worktreeConfig true
    oc_wt add ro-wtcfg -b --env easy >/dev/null
    local admin="${GIT_REAL}/worktrees/openemr-wt-ro-wtcfg"
    [[ -f "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtcfg/config.worktree" ]] || fail "worktree config.worktree not created"
    [[ ! -e "${TMP_ROOT}/.git/config.worktree" ]] || fail "primary config.worktree created (the read-only base covers it)"

    run openemr_volumes "$(override_for ro-wtcfg)"
    assert_success
    assert_line "      - \"${admin}/config.worktree:${admin}/config.worktree:ro\""
}

@test "git_ro: notes the stack-down rule only when extensions.worktreeConfig is on" {
    oc_wt add ro-noteoff -b --env easy >/dev/null
    run oc_wt regen ro-noteoff
    assert_success
    refute_output --partial "extensions.worktreeConfig is on"

    git -C "${TMP_ROOT}" config extensions.worktreeConfig true
    run oc_wt regen ro-noteoff
    assert_success
    assert_output --partial "extensions.worktreeConfig is on; run 'git config --worktree' for this worktree only with its stack down"
}

@test "git_ro: worktree config.worktree created and mounted read-only when extensions.worktreeConfig is off" {
    oc_wt add ro-nowtcfg -b --env easy >/dev/null
    local admin="${GIT_REAL}/worktrees/openemr-wt-ro-nowtcfg"
    [[ -f "${admin}/config.worktree" && ! -s "${admin}/config.worktree" ]] || fail "worktree config.worktree not created empty"

    run openemr_volumes "$(override_for ro-nowtcfg)"
    assert_success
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

@test "git_ro: warns about a primary config.worktree that has content" {
    oc_wt add ro-pwarn -b --env easy >/dev/null
    printf '[core]\n\thooksPath = .githooks\n' > "${TMP_ROOT}/.git/config.worktree"

    run oc_wt regen ro-pwarn
    assert_success
    assert_output --partial "/.git/config.worktree' is not empty"
}

@test "git_ro: turns off git auto maintenance for the openemr container" {
    oc_wt add ro-maint -b --env easy >/dev/null
    local override
    override=$(override_for ro-maint)

    run grep -E 'GIT_CONFIG_(COUNT|KEY|VALUE)' "${override}"
    assert_success
    assert_line '      GIT_CONFIG_COUNT: "2"'
    assert_line '      GIT_CONFIG_KEY_0: "maintenance.auto"'
    assert_line '      GIT_CONFIG_VALUE_0: "false"'
    assert_line '      GIT_CONFIG_KEY_1: "gc.auto"'
    assert_line '      GIT_CONFIG_VALUE_1: "0"'
}

@test "git_ro: regen refuses when the worktree config.worktree is a symlink" {
    oc_wt add ro-wtcfglink -b --env easy >/dev/null
    local cfg="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-wtcfglink/config.worktree"
    rm -f "${cfg}"
    : > "${TMP_PARENT}/elsewhere-cfg"
    ln -s "${TMP_PARENT}/elsewhere-cfg" "${cfg}"

    run oc_wt regen ro-wtcfglink
    assert_failure
    assert_output --partial "config.worktree' is a symlink"
}

@test "git_ro: refuses when the primary .git/objects, refs or reftable is a symlink" {
    local sub
    for sub in objects refs reftable; do
        rm -rf "${TMP_PARENT}/moved-${sub}"
        if [[ -d "${TMP_ROOT}/.git/${sub}" ]]; then
            mv "${TMP_ROOT}/.git/${sub}" "${TMP_PARENT}/moved-${sub}"
        else
            mkdir -p "${TMP_PARENT}/moved-${sub}"
        fi
        ln -s "${TMP_PARENT}/moved-${sub}" "${TMP_ROOT}/.git/${sub}"

        run oc_wt add "ro-link-${sub}" -b --env easy
        assert_failure
        assert_output --partial "${sub}' is a symlink"

        rm "${TMP_ROOT}/.git/${sub}"
        if [[ "${sub}" != "reftable" ]]; then
            mv "${TMP_PARENT}/moved-${sub}" "${TMP_ROOT}/.git/${sub}"
        fi
    done
}

@test "git_ro: regen refuses when the primary .git has no refs/" {
    oc_wt add ro-norefs -b --env easy >/dev/null
    mv "${TMP_ROOT}/.git/refs" "${TMP_PARENT}/refs-aside"

    run oc_wt regen ro-norefs
    mv "${TMP_PARENT}/refs-aside" "${TMP_ROOT}/.git/refs"
    assert_failure
    assert_output --partial "missing objects/ or refs/"
}

@test "git_ro: regen refuses when the worktree .git is a symlink or a directory" {
    oc_wt add ro-ptrkind -b --env easy >/dev/null
    local ptr="${TMP_PARENT}/openemr-wt-ro-ptrkind/.git"
    cp "${ptr}" "${TMP_PARENT}/ptr-copy"

    rm "${ptr}"
    ln -s "${TMP_PARENT}/ptr-copy" "${ptr}"
    run oc_wt regen ro-ptrkind
    assert_failure
    assert_output --partial "is not a regular file"

    rm "${ptr}"
    mkdir "${ptr}"
    run oc_wt regen ro-ptrkind
    assert_failure
    assert_output --partial "is not a regular file"
}

@test "git_ro: regen refuses an unparseable or unresolvable worktree .git pointer" {
    oc_wt add ro-ptrbad -b --env easy >/dev/null
    local ptr="${TMP_PARENT}/openemr-wt-ro-ptrbad/.git"

    printf 'not a pointer\n' > "${ptr}"
    run oc_wt regen ro-ptrbad
    assert_failure
    assert_output --partial "Cannot parse worktree .git pointer"

    printf 'gitdir: %s\n' "${TMP_PARENT}/does-not-exist/a/b" > "${ptr}"
    run oc_wt regen ro-ptrbad
    assert_failure
    assert_output --partial "Cannot resolve worktree git dir"
}

@test "git_ro: regen refuses a worktree .git pointer nested below .git/worktrees/<dir>/" {
    oc_wt add ro-ptrdeep -b --env easy >/dev/null
    local deep="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-ptrdeep/nested"
    mkdir -p "${deep}"
    : > "${deep}/commondir"
    printf 'gitdir: %s\n' "${deep}" > "${TMP_PARENT}/openemr-wt-ro-ptrdeep/.git"

    run oc_wt regen ro-ptrdeep
    assert_failure
    assert_output --partial "is not directly under"
}

@test "git_ro: a relative worktree .git pointer resolves to the same mounts" {
    # git >= 2.48 can write relative pointers (worktree.useRelativePaths).
    oc_wt add ro-rel -b --env easy >/dev/null
    printf 'gitdir: ../primary/.git/worktrees/openemr-wt-ro-rel\n' > "${TMP_PARENT}/openemr-wt-ro-rel/.git"

    run oc_wt regen ro-rel
    assert_success
    run openemr_volumes "$(override_for ro-rel)"
    assert_success
    assert_output "$(expected_volumes ro-rel)"
}

@test "git_ro: regen refuses when the worktree commondir is missing" {
    oc_wt add ro-nocd -b --env easy >/dev/null
    rm "${TMP_ROOT}/.git/worktrees/openemr-wt-ro-nocd/commondir"

    run oc_wt regen ro-nocd
    assert_failure
    assert_output --partial "Missing worktree commondir"
}

@test "git_ro: regen refuses when the worktree modules/ is a symlink" {
    oc_wt add ro-modlink -b --env easy >/dev/null
    local mod="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-modlink/modules"
    rm -rf "${mod}"
    mkdir -p "${TMP_PARENT}/elsewhere-modules"
    ln -s "${TMP_PARENT}/elsewhere-modules" "${mod}"

    run oc_wt regen ro-modlink
    assert_failure
    assert_output --partial "modules' is a symlink"
}

@test "git_ro: regen stops when the worktree config.worktree can't be created" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory write permission"
    oc_wt add ro-nocreate -b --env easy >/dev/null
    local admin="${TMP_ROOT}/.git/worktrees/openemr-wt-ro-nocreate"
    rm -f "${admin}/config.worktree"
    chmod a-w "${admin}"

    run oc_wt regen ro-nocreate
    chmod u+w "${admin}"
    assert_failure
    assert_output --partial "Cannot create '"
    [[ ! -e "${admin}/config.worktree" ]] || fail "config.worktree created despite the failure"
}

@test "git_ro: set-env emits the same read-only mounts" {
    oc_wt add ro-setenv -b --env easy >/dev/null

    run oc_wt set-env ro-setenv easy-light
    assert_success
    run openemr_volumes "$(override_for ro-setenv)"
    assert_success
    assert_output "$(expected_volumes ro-setenv)"
}
