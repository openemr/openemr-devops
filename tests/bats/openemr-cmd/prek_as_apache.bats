# BATS: `openemr-cmd prek` runs the hooks as apache.
#
# The prek dispatch hands docker exec two inline POSIX sh scripts: a root
# step (prepare apache's HOME, repair the shared caches, check that apache
# can write the checkout) and the hook script it then runs as apache, or
# as root on an image that predates HOST_UID. prek_dispatch.bats pins the
# outer docker exec shape; these tests run the scripts themselves.
#
# The docker stub below runs the scripts on the host instead of in a
# container. It points their container paths at a per-test directory and
# puts stubs for the container-side commands (su-exec, chown, find, git,
# id, stat, pre-commit) first on PATH. Each stub logs what it was asked to do to
# calls.log. Knobs, as env vars read by the stubs:
#   ROOT_OWNED         space-separated cache names (tmp-phpstan, rector)
#                      whose scan finds a root-owned file
#   FIND_RC            exit status of the root-owned scan
#   CHOWN_RC           exit status of the chown of apache's HOME
#   CHOWN_R_RC         exit status of chown -R on a cache
#   APACHE_WRITE_RC    exit status of `su-exec apache test -w ...`
#   FAKE_UID           what `id -u` prints (0 in the fallback)
#   APACHE_UID         what `id -u apache` prints
#   OWNER_UID          what `stat -c %u .` prints (the checkout's owner)
#   STAT_RC            exit status of that stat
#   GIT_FIND_RC        exit status of the git dir repair's find -exec chown
#   PRECOMMIT_RC       exit status of `pre-commit run`
#   INSTALL_RC         exit status of `pre-commit install-hooks`

load '../test_helper/bats-support/load'
load '../test_helper/bats-assert/load'
load 'helpers'

setup() {
    SCRIPT="$(oc_script_path)"
    [[ -x "$SCRIPT" ]] || skip "openemr-cmd script not found"
    STUB_DIR=$(oc_make_docker_stub_dir)
    T=$(oc_mktempdir)
    mkdir -p "${T}/checkout" "${T}/cstubs" "${T}/tmp-phpstan" "${T}/rector"
    LOG="${T}/calls.log"
    : > "${LOG}"
    cat > "${T}/checkout/.pre-commit-config.yaml" <<'YAML'
repos:
  - repo: https://github.com/rhysd/actionlint
    hooks:
      - id: actionlint-docker
  - repo: local
    hooks:
      - id: license-headers
        entry: php bin/console --skip-globals openemr:license-headers
YAML
    write_stubs
    export T LOG STUB_DIR
}

teardown() {
    [[ -n "${STUB_DIR:-}" ]] && rm -rf "${STUB_DIR}"
    [[ -n "${T:-}" ]] && rm -rf "${T}"
    return 0
}

write_stubs() {
    # docker: run `exec ... sh -c <root> sh <hook> <args>` on the host.
    cat > "${STUB_DIR}/docker" <<'STUB'
#!/bin/sh
[ "$1" = exec ] || exit 0
shift
while [ $# -gt 0 ] && [ "$1" != sh ]; do
    case "$1" in
        -w) shift 2 ;;
        *) shift ;;
    esac
done
# $1=sh $2=-c $3=root script $4=argv0 $5=hook script, then the args.
root=$3
hook=$5
shift 5
rewrite() {
    printf '%s' "$1" | sed \
        -e "s|/var/cache/devtools-apache-home|${T}/home|g" \
        -e "s|/var/www/localhost/htdocs/openemr/tmp-phpstan|${T}/tmp-phpstan|g" \
        -e "s|/tmp/rector|${T}/rector|g" \
        -e "s|/var/cache/pre-commit|${T}/pre-commit-root|g"
}
root=$(rewrite "${root}")
hook=$(rewrite "${hook}")
cd "${T}/checkout" || exit 99
PATH="${T}/cstubs:${PATH}" exec sh -c "${root}" sh "${hook}" "$@"
STUB
    chmod +x "${STUB_DIR}/docker"

    cat > "${T}/cstubs/chown" <<'STUB'
#!/bin/sh
echo "chown $*" >> "${LOG}"
if [ "$1" = -R ]; then exit "${CHOWN_R_RC:-0}"; fi
exit "${CHOWN_RC:-0}"
STUB
    cat > "${T}/cstubs/find" <<'STUB'
#!/bin/sh
case " $* " in
    *" -user root -exec "*)
        echo "find $*" >> "${LOG}"
        exit "${GIT_FIND_RC:-0}"
        ;;
    *" -user root "*)
        [ "${FIND_RC:-0}" = 0 ] || exit "${FIND_RC}"
        for name in ${ROOT_OWNED-}; do
            [ "$1" = "${T}/${name}" ] && echo "$1/rootfile"
        done
        exit 0
        ;;
esac
echo "find $*" >> "${LOG}"
STUB
    cat > "${T}/cstubs/su-exec" <<'STUB'
#!/bin/sh
user=$1
shift
if [ "$1" = test ]; then
    echo "su-exec ${user} $*" >> "${LOG}"
    exit "${APACHE_WRITE_RC:-0}"
fi
echo "su-exec ${user} $1 $2 $3" >> "${LOG}"
exec "$@"
STUB
    cat > "${T}/cstubs/git" <<'STUB'
#!/bin/sh
echo .git
STUB
    cat > "${T}/cstubs/id" <<'STUB'
#!/bin/sh
if [ "$2" = apache ]; then
    echo "${APACHE_UID:-1000}"
else
    echo "${FAKE_UID:-1000}"
fi
STUB
    cat > "${T}/cstubs/stat" <<'STUB'
#!/bin/sh
[ "${STAT_RC:-0}" = 0 ] || exit "${STAT_RC}"
echo "${OWNER_UID:-1000}"
STUB
    cat > "${T}/cstubs/pre-commit" <<'STUB'
#!/bin/sh
echo "pre-commit $* (HOME=${HOME} PRE_COMMIT_HOME=${PRE_COMMIT_HOME-})" >> "${LOG}"
prev=
for arg in "$@"; do
    [ "${prev}" = --config ] && cp "${arg}" "${T}/used-config.yaml"
    prev=${arg}
done
if [ "$1" = install-hooks ]; then exit "${INSTALL_RC:-0}"; fi
exit "${PRECOMMIT_RC:-0}"
STUB
    chmod +x "${T}/cstubs/"*
}

oc_run() {
    env PATH="${STUB_DIR}:${PATH}" "${SCRIPT}" -d fixed-prek-target "$@"
}

@test "prek as apache: hooks run as apache with a writable HOME and their own environments" {
    run oc_run prek run --all-files
    assert_success
    run cat "${LOG}"
    assert_line "chown apache:apache ${T}/home"
    assert_line "su-exec apache test -w ."
    assert_line "su-exec apache test -w .git"
    assert_line "find .git -user root -exec chown -h apache:apache {} +"
    assert_line "su-exec apache env HOME=${T}/home PRE_COMMIT_HOME=${T}/home/.cache/pre-commit"
    assert_line --regexp "^pre-commit run --config [^ ]+ --all-files \(HOME=${T}/home PRE_COMMIT_HOME=${T}/home/.cache/pre-commit\)$"
    # No up-front install-hooks, no chmod of the environments: apache owns them.
    refute_line --partial "pre-commit install-hooks"
    refute_line --partial "chmod"
    [[ -d "${T}/home" ]]
}

@test "prek as apache: the config copy swaps actionlint but keeps 'php bin/console' entries" {
    run oc_run prek run
    assert_success
    run cat "${T}/used-config.yaml"
    assert_line --partial "id: actionlint-system"
    assert_line --partial "entry: php bin/console --skip-globals"
    refute_line --partial "su-exec"
}

@test "prek as apache: non-config subcommands pass straight through as apache" {
    run oc_run prek --version
    assert_success
    run cat "${LOG}"
    assert_line --partial "su-exec apache env HOME=${T}/home"
    assert_line "pre-commit --version (HOME=${T}/home PRE_COMMIT_HOME=${T}/home/.cache/pre-commit)"
    [[ ! -e "${T}/used-config.yaml" ]]
}

@test "prek as apache: a failing hook run fails the command" {
    PRECOMMIT_RC=1 run oc_run prek run
    assert_failure
}

@test "prek as apache: only a cache holding a root-owned file is handed back to apache" {
    ROOT_OWNED="tmp-phpstan" run oc_run prek run
    assert_success
    run cat "${LOG}"
    assert_line "chown -R apache:apache ${T}/tmp-phpstan"
    refute_line "chown -R apache:apache ${T}/rector"
}

@test "prek as apache: a missing cache is skipped" {
    rmdir "${T}/rector"
    ROOT_OWNED="tmp-phpstan rector" run oc_run prek run
    assert_success
    run cat "${LOG}"
    assert_line "chown -R apache:apache ${T}/tmp-phpstan"
    refute_line --partial "${T}/rector"
}

@test "prek as apache: a failed cache scan stops before any hook runs" {
    FIND_RC=1 run oc_run prek run
    assert_failure
    assert_output --partial "prek: could not scan ${T}/tmp-phpstan for root-owned files"
    run cat "${LOG}"
    refute_line --partial "pre-commit"
}

@test "prek as apache: a cache that cannot be handed back stops before any hook runs" {
    ROOT_OWNED="rector" CHOWN_R_RC=1 run oc_run prek run
    assert_failure
    assert_output --partial "prek: could not hand ${T}/rector back to apache"
    run cat "${LOG}"
    refute_line --partial "pre-commit"
}

@test "prek as apache: a HOME that cannot be prepared stops before any hook runs" {
    CHOWN_RC=1 run oc_run prek run
    assert_failure
    assert_output --partial "prek: could not prepare ${T}/home for apache"
    run cat "${LOG}"
    refute_line --partial "pre-commit"
}

@test "prek fallback: when apache cannot write the checkout, hooks run as root as before" {
    # An openemr image without HOST_UID support leaves apache at uid 1000,
    # which may not own the host's checkout or its git dir.
    APACHE_WRITE_RC=1 FAKE_UID=0 run oc_run prek run
    assert_success
    assert_output --partial "prek: apache does not own this checkout or cannot write it or its git dir, so the hooks run as root."
    run cat "${LOG}"
    refute_line --partial "su-exec apache env"
    assert_line --regexp "^pre-commit install-hooks --config [^ ]+ \(HOME=.* PRE_COMMIT_HOME=${T}/pre-commit-root\)$"
    assert_line "find ${T}/pre-commit-root -mindepth 1 -maxdepth 1 -type d -name repo* -exec chmod go+rx {} +"
    assert_line --regexp "^pre-commit run --config [^ ]+ \(HOME=.* PRE_COMMIT_HOME=${T}/pre-commit-root\)$"
    run cat "${T}/used-config.yaml"
    assert_line --partial "id: actionlint-system"
    assert_line --partial "entry: su-exec apache php bin/console --skip-globals"
}

@test "prek fallback: a failed up-front install-hooks warns and still runs the hooks" {
    APACHE_WRITE_RC=1 FAKE_UID=0 INSTALL_RC=1 run oc_run prek run
    assert_success
    assert_output --partial "prek: could not prepare every hook environment; running anyway"
    run cat "${LOG}"
    assert_line --regexp "^pre-commit run --config "
}

@test "prek as apache: without a config file, run passes straight through" {
    rm "${T}/checkout/.pre-commit-config.yaml"
    run oc_run prek run
    assert_success
    run cat "${LOG}"
    assert_line "pre-commit run (HOME=${T}/home PRE_COMMIT_HOME=${T}/home/.cache/pre-commit)"
}

@test "prek fallback: an apache uid that does not own the checkout runs the hooks as root" {
    # An image that ignores HOST_UID can leave apache at another uid that
    # still passes the write checks on a group- or world-writable checkout.
    # Running as that uid would leave files the host user cannot edit.
    APACHE_UID=1001 FAKE_UID=0 run oc_run prek run
    assert_success
    assert_output --partial "prek: apache does not own this checkout or cannot write it or its git dir, so the hooks run as root."
    run cat "${LOG}"
    refute_line --partial "su-exec apache test"
    refute_line --partial "su-exec apache env"
    refute_line --partial "chown -h"
    assert_line --regexp "^pre-commit run --config [^ ]+ \(HOME=.* PRE_COMMIT_HOME=${T}/pre-commit-root\)$"
}

@test "prek fallback: an unreadable checkout owner runs the hooks as root" {
    STAT_RC=1 FAKE_UID=0 run oc_run prek run
    assert_success
    assert_output --partial "so the hooks run as root."
    run cat "${LOG}"
    refute_line --partial "su-exec apache env"
}

@test "prek as apache: root-owned git dir entries that cannot be handed back stop the hooks" {
    GIT_FIND_RC=1 run oc_run prek run
    assert_failure
    assert_output --partial "prek: could not hand root-owned files in .git back to apache"
    run cat "${LOG}"
    refute_line --partial "pre-commit"
    refute_line --partial "su-exec apache env"
}
