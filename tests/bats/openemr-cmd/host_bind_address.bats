# BATS: openemr-cmd publishes stack ports on every guest interface inside
# an LXC container or an Incus instance.
#
# The openemr/openemr development compose files publish ports on
# ${HOST_BIND_ADDRESS:-127.0.0.1}. Inside the claude-appliance guests the
# browser runs outside the guest, so export_host_bind_address sets
# HOST_BIND_ADDRESS=0.0.0.0 there unless the user already set it.
#
# Guest detection is faked two ways: a systemd-detect-virt stub on PATH
# for LXC, and a Unix socket at OE_INCUS_GUEST_SOCK for Incus.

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

# Docker stub that records HOST_BIND_ADDRESS at every invocation.
mk_bind_recording_stub() {
    local d
    d=$(oc_mktempdir)
    : > "${d}/docker.env"
    cat > "${d}/docker" <<STUB
#!/bin/sh
printf 'HOST_BIND_ADDRESS=%s\n' "\${HOST_BIND_ADDRESS-unset}" >> "${d}/docker.env"
exit 0
STUB
    chmod +x "${d}/docker"
    echo "${d}"
}

# Source openemr-cmd's functions in a clean shell, point the Incus socket
# at $2, run export_host_bind_address with PATH=$1, and print the result
# as result=<HOST_BIND_ADDRESS or unset>. Extra args are env assignments.
run_export_with_path() {
    local path=$1 sock=$2
    shift 2
    run env -i HOME="${HOME:-/tmp}" PATH="${PATH}" "$@" \
        OPENEMR_ROOT="${TMP_PARENT}" SOCK="${sock}" DETECT_PATH="${path}" ENV_FILE="${ENV_FILE}" \
        bash -c "
            set -euo pipefail
            __OPENEMR_CMD_SOURCE_FUNCS_ONLY=1
            source '${SCRIPT}'
            OE_INCUS_GUEST_SOCK=\"\${SOCK}\"
            PATH=\"\${DETECT_PATH}\"
            export_host_bind_address \"\${ENV_FILE}\"
            printf 'result=%s\n' \"\${HOST_BIND_ADDRESS-unset}\"
        "
}

# Same, with the stub dir first on PATH.
run_export() {
    local sock=$1
    shift
    run_export_with_path "${STUB_DIR}:${PATH}" "${sock}" "$@"
}

setup() {
    SCRIPT="$(oc_script_path)"
    [[ -x "$SCRIPT" ]] || skip "openemr-cmd script not found"
    TMP_PARENT=$(oc_mktempdir)
    STUB_DIR=$(oc_mktempdir)
    NO_SOCK="${TMP_PARENT}/no-such-sock"
    ENV_FILE="${TMP_PARENT}/compose.env"
    export TMP_PARENT STUB_DIR NO_SOCK ENV_FILE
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
    run_export "${NO_SOCK}"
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

@test "host_bind_address: a user-set HOST_BIND_ADDRESS wins inside a guest" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    run_export "${NO_SOCK}" HOST_BIND_ADDRESS=10.0.3.50
    assert_success
    assert_output --partial 'result=10.0.3.50'
    refute_output --partial 'guest detected'
}

@test "host_bind_address: a HOST_BIND_ADDRESS in the compose env file wins inside a guest" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    printf 'WT_NAME=x\nexport HOST_BIND_ADDRESS=127.0.0.1\n' > "${ENV_FILE}"
    run_export "${NO_SOCK}"
    assert_success
    # Left unset in the shell so compose reads the file's value.
    assert_output --partial 'result=unset'
    refute_output --partial 'guest detected'
}

@test "host_bind_address: an empty or commented HOST_BIND_ADDRESS in the env file does not count" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    printf '# HOST_BIND_ADDRESS=127.0.0.1\nHOST_BIND_ADDRESS=\n' > "${ENV_FILE}"
    run_export "${NO_SOCK}"
    assert_success
    assert_output --partial 'result=0.0.0.0'
}

@test "host_bind_address: a quoted-empty HOST_BIND_ADDRESS in the env file does not count" {
    local value
    mk_detect_virt_stub "${STUB_DIR}" lxc
    for value in '""' "''"; do
        printf 'HOST_BIND_ADDRESS=%s\n' "${value}" > "${ENV_FILE}"
        run_export "${NO_SOCK}"
        assert_success
        assert_output --partial 'result=0.0.0.0'
    done
}

@test "host_bind_address: the last env-file assignment wins, with a trailing comment" {
    mk_detect_virt_stub "${STUB_DIR}" lxc
    printf 'HOST_BIND_ADDRESS=\nHOST_BIND_ADDRESS="127.0.0.1" # loopback\n' > "${ENV_FILE}"
    run_export "${NO_SOCK}"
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

@test "host_bind_address: non-worktree up leaves a COMPOSE_ENV_FILES setting alone in an LXC guest" {
    local docker_dir base
    docker_dir=$(mk_bind_recording_stub)
    mk_detect_virt_stub "${docker_dir}" lxc
    base="${TMP_PARENT}/openemr"
    mkdir -p "${base}/docker/development-easy"
    echo 'services: {}' > "${base}/docker/development-easy/docker-compose.yml"
    printf 'HOST_BIND_ADDRESS=127.0.0.1\n' > "${TMP_PARENT}/private.env"

    run env -i HOME="${HOME:-/tmp}" PATH="${docker_dir}:${PATH}" \
        COMPOSE_ENV_FILES="${TMP_PARENT}/none.env,${TMP_PARENT}/private.env" \
        bash -c "cd '${base}/docker/development-easy' && '${SCRIPT}' up"
    assert_success
    # The compose probe logs a line before any export, so assert that no
    # call ever saw the guest default rather than that one saw it unset.
    if grep -q 'HOST_BIND_ADDRESS=0.0.0.0' "${docker_dir}/docker.env"; then
        cat "${docker_dir}/docker.env"
        fail 'openemr-cmd overrode the COMPOSE_ENV_FILES value'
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
    rm -rf "${docker_dir}"
}
