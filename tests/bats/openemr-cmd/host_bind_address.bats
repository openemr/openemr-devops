# BATS: openemr-cmd publishes stack ports on every guest interface inside
# an LXC container or an Incus instance.
#
# The openemr/openemr development compose files publish ports on
# ${HOST_BIND_ADDRESS:-127.0.0.1}. Inside the claude-appliance guests the
# browser runs outside the guest, so export_host_bind_address sets
# HOST_BIND_ADDRESS=0.0.0.0 there unless the user already set it.
#
# Guest detection is faked two ways: a systemd-detect-virt stub on PATH
# for LXC, and a Unix socket at OE_INCUS_GUEST_SOCK for Incus. The value
# compose resolved comes from a fake compose command, except in the tests
# that run the real docker compose where it is installed.

load '../test_helper/bats-support/load'
load '../test_helper/bats-assert/load'
load 'helpers'

# Write a systemd-detect-virt stub that prints $2 and exits like the real
# tool: 0 when it names a container, 1 for "none".
mk_detect_virt_stub() {
    local dir=$1 virt=$2 status=0
    [[ "${virt}" != 'none' ]] || status=1
    cat > "${dir}/systemd-detect-virt" <<STUB
#!/bin/sh
echo '${virt}'
exit ${status}
STUB
    chmod +x "${dir}/systemd-detect-virt"
}

# Docker stub that records HOST_BIND_ADDRESS and the arguments of every
# invocation, and answers `config --environment` with $1 (default: nothing).
mk_bind_recording_stub() {
    local d resolved=${1:-}
    d=$(oc_mktempdir)
    : > "${d}/docker.env"
    : > "${d}/docker.args"
    cat > "${d}/docker" <<STUB
#!/bin/sh
printf 'HOST_BIND_ADDRESS=%s\n' "\${HOST_BIND_ADDRESS-unset}" >> "${d}/docker.env"
printf '%s\n' "\$*" >> "${d}/docker.args"
case "\$*" in
    *'config --environment') [ -z '${resolved}' ] || printf '%s\n' '${resolved}' ;;
esac
exit 0
STUB
    chmod +x "${d}/docker"
    echo "${d}"
}

# A fake compose command: logs its arguments to fake-compose.args, prints
# FAKE_ENV (lines of KEY=value) and exits with FAKE_STATUS (default 0).
mk_fake_compose() {
    local dir=$1
    cat > "${dir}/fake-compose" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> '${dir}/fake-compose.args'
[ -z "\${FAKE_ENV:-}" ] || printf '%s\n' "\${FAKE_ENV}"
exit "\${FAKE_STATUS:-0}"
STUB
    chmod +x "${dir}/fake-compose"
}

# Source openemr-cmd's functions in a clean shell, point the Incus socket
# at $2, run export_host_bind_address with PATH=$1 and the compose command
# in COMPOSE (default: the fake), and print the result as
# result=<HOST_BIND_ADDRESS or unset>. Extra args are env assignments.
run_export_with_path() {
    local path=$1 sock=$2
    shift 2
    run env -i HOME="${HOME:-/tmp}" PATH="${PATH}" COMPOSE="${STUB_DIR}/fake-compose" "$@" \
        OPENEMR_ROOT="${TMP_PARENT}" SOCK="${sock}" DETECT_PATH="${path}" \
        bash -c "
            set -euo pipefail
            __OPENEMR_CMD_SOURCE_FUNCS_ONLY=1
            source '${SCRIPT}'
            OE_INCUS_GUEST_SOCK=\"\${SOCK}\"
            PATH=\"\${DETECT_PATH}\"
            read -r -a compose <<< \"\${COMPOSE}\"
            export_host_bind_address \"\${compose[@]}\"
            printf 'result=%s\n' \"\${HOST_BIND_ADDRESS-unset}\"
        "
}

# Same, with the stub dir first on PATH.
run_export() {
    local sock=$1
    shift
    run_export_with_path "${STUB_DIR}:${PATH}" "${sock}" "$@"
}

# Skip unless the real docker compose can print its interpolation
# environment.
require_compose_environment() {
    local help
    help=$(docker compose config --help 2>/dev/null) || help=''
    [[ "${help}" = *--environment* ]] || skip 'needs docker compose with config --environment'
}

setup() {
    SCRIPT="$(oc_script_path)"
    [[ -x "$SCRIPT" ]] || skip "openemr-cmd script not found"
    TMP_PARENT=$(oc_mktempdir)
    STUB_DIR=$(oc_mktempdir)
    NO_SOCK="${TMP_PARENT}/no-such-sock"
    mk_fake_compose "${STUB_DIR}"
    export TMP_PARENT STUB_DIR NO_SOCK
}

teardown() {
    [[ -n "${TMP_PARENT:-}" ]] && rm -rf "${TMP_PARENT}"
    [[ -n "${STUB_DIR:-}" ]] && rm -rf "${STUB_DIR}"
    return 0
}

# --- export_host_bind_address ----------------------------------------------

@test "host_bind_address: leaves HOST_BIND_ADDRESS unset outside a guest" {
    mk_detect_virt_stub "${STUB_DIR}" none
    run_export "${NO_SOCK}"
    assert_success
    assert_output --partial 'result=unset'
    refute_output --partial 'guest detected'
    # Outside a guest, compose is not asked at all.
    [[ ! -e "${STUB_DIR}/fake-compose.args" ]] || fail 'compose was asked outside a guest'
}

@test "host_bind_address: leaves HOST_BIND_ADDRESS unset in a non-LXC container" {
    mk_detect_virt_stub "${STUB_DIR}" docker
    run_export "${NO_SOCK}"
    assert_success
    assert_output --partial 'result=unset'
}

@test "host_bind_address: leaves HOST_BIND_ADDRESS unset when systemd-detect-virt is missing" {
    # A PATH with no systemd-detect-virt (macOS, minimal images).
    run_export_with_path "${STUB_DIR}" "${NO_SOCK}"
    assert_success
    assert_output --partial 'result=unset'
}

@test "host_bind_address: publishes on 0.0.0.0 inside an LXC container" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" FAKE_ENV='WT_NAME=x'
    assert_success
    assert_output --partial 'result=0.0.0.0'
    assert_output --partial 'LXC or Incus guest detected'
}

@test "host_bind_address: publishes on 0.0.0.0 inside an Incus VM" {
    local sock
    command -v python3 >/dev/null || skip 'python3 needed to create a Unix socket'
    mk_detect_virt_stub "${STUB_DIR}" none
    sock="${TMP_PARENT}/incus.sock"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "${sock}"
    run_export "${sock}"
    assert_success
    assert_output --partial 'result=0.0.0.0'
}

@test "host_bind_address: asks compose with the caller's arguments" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" COMPOSE="${STUB_DIR}/fake-compose --env-file /x/.env -p demo"
    assert_success
    run cat "${STUB_DIR}/fake-compose.args"
    assert_output -- '--env-file /x/.env -p demo config --environment'
}

@test "host_bind_address: a user-set HOST_BIND_ADDRESS wins inside a guest" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" HOST_BIND_ADDRESS=10.0.3.50
    assert_success
    assert_output --partial 'result=10.0.3.50'
    refute_output --partial 'guest detected'
}

@test "host_bind_address: a nonempty value compose resolved wins inside a guest" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" FAKE_ENV="$(printf 'WT_NAME=x\nHOST_BIND_ADDRESS=127.0.0.1')"
    assert_success
    # Left unset in the shell so compose keeps the value it resolved.
    assert_output --partial 'result=unset'
    refute_output --partial 'guest detected'
}

@test "host_bind_address: an empty value compose resolved gets the guest default" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" HOST_BIND_ADDRESS= FAKE_ENV='HOST_BIND_ADDRESS='
    assert_success
    assert_output --partial 'result=0.0.0.0'
}

@test "host_bind_address: leaves HOST_BIND_ADDRESS alone and says so when compose cannot report it" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" FAKE_STATUS=1
    assert_success
    assert_output --partial 'result=unset'
    assert_output --partial 'export HOST_BIND_ADDRESS=0.0.0.0'
}

# --- the real docker compose resolves the env files -------------------------

@test "host_bind_address: real compose: an env file expanding to empty gets the guest default" {
    require_compose_environment
    mk_detect_virt_stub "${STUB_DIR}" lxc
    mkdir -p "${TMP_PARENT}/stack"
    printf 'services:\n  a:\n    image: alpine\n' > "${TMP_PARENT}/stack/docker-compose.yml"
    # compose expands this reference, not the shell.
    cat > "${TMP_PARENT}/stack/.env" <<'ENV'
HOST_BIND_ADDRESS=${BIND_ADDRESS:-}
ENV
    run_export "${NO_SOCK}" \
        COMPOSE="docker compose --project-directory ${TMP_PARENT}/stack"
    assert_success
    assert_output --partial 'result=0.0.0.0'
}

@test "host_bind_address: real compose: the last COMPOSE_ENV_FILES file wins, and .env is ignored" {
    require_compose_environment
    mk_detect_virt_stub "${STUB_DIR}" lxc
    mkdir -p "${TMP_PARENT}/stack"
    printf 'services:\n  a:\n    image: alpine\n' > "${TMP_PARENT}/stack/docker-compose.yml"
    printf 'HOST_BIND_ADDRESS=127.0.0.1\n' > "${TMP_PARENT}/stack/.env"
    printf 'HOST_BIND_ADDRESS=127.0.0.1\n' > "${TMP_PARENT}/a.env"
    printf 'HOST_BIND_ADDRESS=""\n' > "${TMP_PARENT}/b.env"
    run_export "${NO_SOCK}" \
        COMPOSE_ENV_FILES="${TMP_PARENT}/a.env,${TMP_PARENT}/b.env" \
        COMPOSE="docker compose --project-directory ${TMP_PARENT}/stack"
    assert_success
    assert_output --partial 'result=0.0.0.0'
}

@test "host_bind_address: real compose: a loopback env file wins inside a guest" {
    require_compose_environment
    mk_detect_virt_stub "${STUB_DIR}" lxc
    mkdir -p "${TMP_PARENT}/stack"
    printf 'services:\n  a:\n    image: alpine\n' > "${TMP_PARENT}/stack/docker-compose.yml"
    printf 'HOST_BIND_ADDRESS="127.0.0.1" # loopback\n' > "${TMP_PARENT}/stack/.env"
    run_export "${NO_SOCK}" \
        COMPOSE="docker compose --project-directory ${TMP_PARENT}/stack"
    assert_success
    assert_output --partial 'result=unset'
}

# --- end to end: both compose paths export it ------------------------------

@test "host_bind_address: non-worktree up passes HOST_BIND_ADDRESS=0.0.0.0 to compose in an LXC guest" {
    local docker_dir base
    docker_dir=$(mk_bind_recording_stub)
    mk_detect_virt_stub "${docker_dir}" lxc
    base="${TMP_PARENT}/openemr"
    mkdir -p "${base}/docker/development-easy"
    echo 'services: {}' > "${base}/docker/development-easy/docker-compose.yml"

    run env -i HOME="${HOME:-/tmp}" PATH="${docker_dir}:${PATH}" \
        bash -c "cd '${base}/docker/development-easy' && '${SCRIPT}' up"
    assert_success
    grep -qx 'HOST_BIND_ADDRESS=0.0.0.0' "${docker_dir}/docker.env" \
        || { cat "${docker_dir}/docker.env"; fail 'compose did not see HOST_BIND_ADDRESS=0.0.0.0'; }
    rm -rf "${docker_dir}"
}

@test "host_bind_address: non-worktree up keeps the address compose resolved in an LXC guest" {
    local docker_dir base
    docker_dir=$(mk_bind_recording_stub 'HOST_BIND_ADDRESS=127.0.0.1')
    mk_detect_virt_stub "${docker_dir}" lxc
    base="${TMP_PARENT}/openemr"
    mkdir -p "${base}/docker/development-easy"
    echo 'services: {}' > "${base}/docker/development-easy/docker-compose.yml"

    run env -i HOME="${HOME:-/tmp}" PATH="${docker_dir}:${PATH}" \
        bash -c "cd '${base}/docker/development-easy' && '${SCRIPT}' up"
    assert_success
    if grep -q 'HOST_BIND_ADDRESS=0.0.0.0' "${docker_dir}/docker.env"; then
        cat "${docker_dir}/docker.env"
        fail 'openemr-cmd overrode the address compose resolved'
    fi
    rm -rf "${docker_dir}"
}

@test "host_bind_address: worktree up passes HOST_BIND_ADDRESS=0.0.0.0 to compose in an LXC guest" {
    local docker_dir root
    docker_dir=$(mk_bind_recording_stub)
    mk_detect_virt_stub "${docker_dir}" lxc
    root="${TMP_PARENT}/primary"
    mkdir -p "${root}"
    oc_init_repo_with_fixtures "${root}"

    run env -u HOST_BIND_ADDRESS PATH="${docker_dir}:${PATH}" OPENEMR_ROOT="${root}" \
        WORKTREE_PARENT="${TMP_PARENT}" WT_CANONICAL_URL="file://${root}" \
        "${SCRIPT}" worktree add bind-test -b --env easy-light
    assert_success
    : > "${docker_dir}/docker.env"

    run env -u HOST_BIND_ADDRESS PATH="${docker_dir}:${PATH}" OPENEMR_ROOT="${root}" \
        WORKTREE_PARENT="${TMP_PARENT}" \
        "${SCRIPT}" worktree up bind-test
    assert_success
    grep -qx 'HOST_BIND_ADDRESS=0.0.0.0' "${docker_dir}/docker.env" \
        || { cat "${docker_dir}/docker.env"; fail 'compose did not see HOST_BIND_ADDRESS=0.0.0.0'; }
    # compose was asked with the worktree's own env file and project.
    grep -q -- '--env-file .*/\.env -p openemr-bind-test .*config --environment' "${docker_dir}/docker.args" \
        || { cat "${docker_dir}/docker.args"; fail 'compose was not asked with the worktree env file'; }
    rm -rf "${docker_dir}"
}
