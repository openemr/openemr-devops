# Exercise the actual Bash completion callback with Readline-style words.
load '../test_helper/bats-support/load'
load '../test_helper/bats-assert/load'
load 'helpers'

setup() {
    SCRIPT=$(oc_script_path)
    COMPLETION="${SCRIPT%/*}/openemr-cmd-completion.bash"
    TMP_ROOT=$(oc_mktempdir)
    STUB_DIR=$(oc_make_docker_stub_dir)
    export OPENEMR_ROOT="${TMP_ROOT}/repo with spaces"
    mkdir -p "${OPENEMR_ROOT}"
    oc_init_repo "${OPENEMR_ROOT}"
    git -C "${OPENEMR_ROOT}" branch feature/alpha
    git -C "${OPENEMR_ROOT}" branch feature/beta
    git -C "${OPENEMR_ROOT}" config tag.gpgsign false
    git -C "${OPENEMR_ROOT}" config tag.forceSignAnnotated false
    git -C "${OPENEMR_ROOT}" tag release-test
    printf '%s\n' '{"feature/alpha":{},"feature/beta":{}}' > "${OPENEMR_ROOT}/.worktrees.json"
    export PATH="${STUB_DIR}:${PATH}"
}

teardown() {
    [[ -n "${TMP_ROOT:-}" ]] && rm -rf "${TMP_ROOT}"
    [[ -n "${STUB_DIR:-}" ]] && rm -rf "${STUB_DIR}"
    return 0
}

oc_complete() {
    bash --noprofile --norc -c '
        source "$1"
        shift
        COMP_WORDS=("$@")
        COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
        _openemr_cmd
        if (( ${#COMPREPLY[@]} )); then printf "%s\n" "${COMPREPLY[@]}"; fi
    ' bash "${COMPLETION}" "${SCRIPT}" "$@"
}

@test "completion metadata includes documented long commands, aliases and options without Docker" {
    run "${SCRIPT}" --completion-data commands
    assert_success
    assert_line phpstan
    assert_line pst
    assert_line unit-test
    assert_line ut
    assert_line -- -d
    assert_line -- --help
    assert_line worktree
    assert_line wt
    # Help mentions these commands in two categories; return them only once.
    [[ $(printf '%s\n' "${output}" | grep -cx generate-multisite-bank) -eq 1 ]]
    [[ ! -s "${STUB_DIR}/docker.log" ]]
}

@test "sourcing completion preserves shell options and does not invoke the CLI" {
    run bash --noprofile --norc -c '
        set -eu
        before=$(set +o)
        source "$1"
        after=$(set +o)
        [[ "$before" == "$after" ]]
        complete -p openemr-cmd
    ' bash "${COMPLETION}"
    assert_success
    assert_output --partial '-F _openemr_cmd openemr-cmd'
    # Bash 3.2 has no compopt; registration must enable filename quoting.
    assert_output --partial '-o filenames'
    [[ ! -s "${STUB_DIR}/docker.log" ]]
}

@test "completion filters command prefixes and retains exact command names" {
    run oc_complete phpst
    assert_success
    assert_line phpstan
    assert_line phpstan-generate
    refute_line unit-test
    run oc_complete worktree
    assert_success
    assert_output worktree
    run oc_complete -d
    assert_success
    assert_output -- -d
}

@test "completion reads the installed executable rather than a separate static command list" {
    # A future documented command should be offered without editing completion.
    awk '
        /echo "  bt, build-themes/ { print "    echo \"  future-tool                        Future tool\"" }
        { print }
    ' "${SCRIPT}" > "${STUB_DIR}/openemr-cmd"
    chmod +x "${STUB_DIR}/openemr-cmd"
    run bash -c '
        source "$1"
        COMP_WORDS=(openemr-cmd future-)
        COMP_CWORD=1
        _openemr_cmd
        printf "%s\n" "${COMPREPLY[@]}"
    ' bash "${COMPLETION}"
    assert_success
    assert_output future-tool
}

@test "worktree and wt complete subcommands from the existing help" {
    run oc_complete worktree ''
    assert_success
    assert_line add
    assert_line exec
    assert_line set-env
    assert_line prune
    refute_line '<branch>'
    run oc_complete wt st
    assert_success
    assert_line start
    assert_line stop
}

@test "worktree add completes existing branches and flags in either argument order" {
    run oc_complete worktree add feature/
    assert_success
    assert_line feature/alpha
    assert_line feature/beta
    run oc_complete wt add --env easy feature/
    assert_success
    assert_line feature/alpha
    run oc_complete wt add feature/alpha --
    assert_success
    assert_line -- --env
    assert_line -- --base
    assert_line -- --start
    assert_line -- --new-branch
    run oc_complete wt add -b feature/
    assert_success
    assert_output ''
}

@test "worktree option values complete environments and local base refs" {
    run oc_complete wt add feature/new --env easy-
    assert_success
    assert_line easy-light
    assert_line easy-redis
    refute_line easy
    run oc_complete wt add --base release
    assert_success
    assert_output release-test
    [[ ! -s "${STUB_DIR}/docker.log" ]]
}

@test "worktree actions complete managed branches and their options" {
    run oc_complete wt stop feature/a
    assert_success
    assert_output feature/alpha
    run oc_complete wt remove feature/alpha --
    assert_success
    assert_output -- --keep-volumes
    run oc_complete wt down --keep-volumes feature/b
    assert_success
    assert_output feature/beta
    run oc_complete wt prune --
    assert_success
    assert_output -- --dry-run
    run oc_complete wt set-env feature/alpha easy-r
    assert_success
    assert_output easy-redis
}

@test "worktree exec completes the branch, container commands and command arguments" {
    run oc_complete wt exec feature/a
    assert_success
    assert_output feature/alpha
    run oc_complete worktree exec feature/alpha phpst
    assert_success
    assert_line phpstan
    run oc_complete worktree exec feature/alpha ''
    assert_success
    assert_line unit-test
    refute_line worktree
    refute_line pi
    refute_line prek-install
}

@test "-d completes running containers and then container commands" {
    export DOCKER_PS_OUTPUT=$'practice-openemr-1\nother-openemr-1'
    run oc_complete -d practice-
    assert_success
    assert_output practice-openemr-1
    [[ $(cat "${STUB_DIR}/docker.log") == "ps --format {{.Names}}" ]]
    : > "${STUB_DIR}/docker.log"
    run oc_complete -d practice-openemr-1 phpst
    assert_success
    assert_line phpstan
    [[ ! -s "${STUB_DIR}/docker.log" ]]
    run oc_complete -d practice-openemr-1 ''
    assert_success
    refute_line worktree
    refute_line prek-install
}

@test "Docker failures produce no error message or completion candidates" {
    printf '#!/bin/sh\nexit 1\n' > "${STUB_DIR}/docker"
    run oc_complete -d ''
    assert_success
    assert_output ''
    run oc_complete unit-t
    assert_success
    assert_output unit-test
}

@test "missing or malformed worktree state is quiet and is not initialized or overwritten" {
    rm "${OPENEMR_ROOT}/.worktrees.json"
    run oc_complete wt up feature/
    assert_success
    assert_output ''
    [[ ! -e "${OPENEMR_ROOT}/.worktrees.json" ]]
    printf 'broken JSON' > "${OPENEMR_ROOT}/.worktrees.json"
    run oc_complete wt up feature/
    assert_success
    assert_output ''
    [[ $(cat "${OPENEMR_ROOT}/.worktrees.json") == 'broken JSON' ]]
    [[ ! -e "${OPENEMR_ROOT}/.worktrees.json.lock" ]]
}

@test "worktree branch completion finds primary state when invoked inside a linked checkout" {
    local linked="${TMP_ROOT}/linked checkout"
    git -C "${OPENEMR_ROOT}" worktree add --quiet "${linked}" feature/alpha
    run bash -c '
        unset OPENEMR_ROOT
        cd "$1"
        "$2" --completion-data worktrees
    ' bash "${linked}" "${SCRIPT}"
    assert_success
    assert_line feature/alpha
    assert_line feature/beta
}

@test "host hook installation completes --force" {
    run oc_complete prek-install --f
    assert_success
    assert_output -- --force
    run oc_complete pi --f
    assert_success
    assert_output -- --force
}

@test "put-capsule completes filenames with spaces as a single candidate" {
    cd "${TMP_ROOT}"
    touch 'backup practice.tgz'
    run oc_complete put-capsule 'backup '
    assert_success
    assert_output 'backup practice.tgz'
    run oc_complete -d practice-openemr-1 pc 'backup '
    assert_success
    assert_output 'backup practice.tgz'
    run oc_complete arbitrary-command 'backup '
    assert_success
    assert_output ''
}

@test "branch, ref and worktree candidates preserve literal shell characters" {
    local dangerous='evil/$(touch${IFS}PWNED)' expected
    expected=${dangerous}
    git -C "${OPENEMR_ROOT}" branch "${dangerous}"
    printf '{"evil/$(touch${IFS}PWNED)":{}}\n' > "${OPENEMR_ROOT}/.worktrees.json"
    if (( BASH_VERSINFO[0] >= 4 )); then
        expected='evil/\$\(touch\$\{IFS\}PWNED\)'
    fi

    run oc_complete wt add evil/
    assert_success
    assert_output "${expected}"
    run oc_complete wt add --base evil/
    assert_success
    assert_output "${expected}"
    run oc_complete wt up evil/
    assert_success
    assert_output "${expected}"

    if (( BASH_VERSINFO[0] >= 4 )); then
        run bash -c 'cd "$1"; eval "set -- $2"; printf "%s" "$1"' bash "${OPENEMR_ROOT}" "${expected}"
        assert_success
        assert_output "${dangerous}"
        [[ ! -e "${OPENEMR_ROOT}/PWNED" ]]
    fi
}

@test "double-quoted branch, ref and worktree candidates escape expansion" {
    (( BASH_VERSINFO[0] >= 4 )) || skip 'Bash 3.2 quotes candidates with Readline'
    local dangerous='evil/$(touch${IFS}PWNED)'
    local expected='evil/\$(touch\${IFS}PWNED)'
    git -C "${OPENEMR_ROOT}" branch "${dangerous}"
    printf '{"evil/$(touch${IFS}PWNED)":{}}\n' > "${OPENEMR_ROOT}/.worktrees.json"

    run oc_complete wt add '"evil/'
    assert_success
    assert_output "${expected}"
    run oc_complete wt add --base '"evil/'
    assert_success
    assert_output "${expected}"
    run oc_complete wt up '"evil/'
    assert_success
    assert_output "${expected}"

    run bash -c 'cd "$1"; eval "set -- \"$2\""; printf "%s" "$1"' bash "${OPENEMR_ROOT}" "${expected}"
    assert_success
    assert_output "${dangerous}"
    [[ ! -e "${OPENEMR_ROOT}/PWNED" ]]

    git -C "${OPENEMR_ROOT}" branch 'evil/`touch${IFS}PWNED`'
    run oc_complete wt add '"evil/`'
    assert_success
    assert_output 'evil/\`touch\${IFS}PWNED\`'
}

@test "single-quoted ref candidates escape apostrophes" {
    (( BASH_VERSINFO[0] >= 4 )) || skip 'Bash 3.2 quotes candidates with Readline'
    local dangerous="evil/a'b" expected="evil/a'\\''b"
    git -C "${OPENEMR_ROOT}" branch "${dangerous}"
    run oc_complete wt add "'evil/a"
    assert_success
    assert_output "${expected}"
    run oc_complete wt add --base "'evil/a"
    assert_success
    assert_output "${expected}"
}
