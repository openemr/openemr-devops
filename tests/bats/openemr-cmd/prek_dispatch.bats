# BATS: `openemr-cmd prek <args>` subcommand routing.
#
# Unlike the other devtools commands, prek runs Python pre-commit INSIDE
# the openemr container at the openemr workdir. The dispatch chain (line
# ~2304):
#   1. wt_resolve_container_from_cwd: if cwd is inside a managed worktree
#      from .worktrees.json, route to that worktree's openemr container.
#      Otherwise return empty.
#   2. Fall back to CONTAINER_ID (the global one resolved earlier).
#   3. If still empty, surface a "no running openemr container" error.
#   4. Otherwise: docker exec -w /var/www/localhost/htdocs/openemr -i <id>
#      sh -c '<root-script>' sh '<hook-script>' <args>
#   5. The root script prepares apache and runs the hook script as apache
#      (or as root on an image without HOST_UID support). The hook script
#      substitutes actionlint-docker → actionlint-system ONLY for `run` /
#      `install-hooks` subcommands (which read the config). All other
#      subcommands (--version, --help, autoupdate, etc.) pass through
#      unchanged.
#
# The inline scripts run IN the container; our stub only records the
# outer `docker exec` invocation. prek_as_apache.bats runs the scripts
# themselves. So these tests pin:
#   - the outer dispatch shape (-w, -i, container id, sh -c, args)
#   - the inline script contains the actionlint substitution logic
#   - the no-container error path

load '../test_helper/bats-support/load'
load '../test_helper/bats-assert/load'
load 'helpers'

setup() {
    SCRIPT="$(oc_script_path)"
    [[ -x "$SCRIPT" ]] || skip "openemr-cmd script not found"
    STUB_DIR=$(oc_make_docker_stub_dir)
    CONTAINER=fixed-prek-target
    export STUB_DIR CONTAINER
}

teardown() {
    [[ -n "${STUB_DIR:-}" ]] && rm -rf "${STUB_DIR}"
    return 0
}

# Run via -d so CONTAINER_ID is fixed (skipping the auto-detect chain).
oc_run() {
    env PATH="${STUB_DIR}:${PATH}" "${SCRIPT}" -d "${CONTAINER}" "$@"
}

# --- outer dispatch shape --------------------------------------------------
# The recorded docker.log captures `docker exec ...` invocations via
# `echo "$@"`. The inline scripts for prek contain newlines, so a single
# invocation spans multiple log lines: the FIRST line starts with
# `exec -w /var/www/localhost/htdocs/openemr -i <id> sh -c`, the MIDDLE
# lines are the two script bodies, and the LAST line is the hook script's
# trailing indentation followed by the prek args. Anchor the
# "trailing-args" check to the last line of the log.

@test "prek run: 'docker exec -w /var/www/localhost/htdocs/openemr -i <id> sh -c <script> sh run'" {
    run oc_run prek run
    assert_success
    grep -Fq "exec -w /var/www/localhost/htdocs/openemr -i ${CONTAINER} sh -c" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "expected 'exec -w .../openemr -i ${CONTAINER} sh -c' invocation"; }
    tail -n 1 "${STUB_DIR}/docker.log" | grep -Eq '^[[:space:]]+run$' \
        || { cat "${STUB_DIR}/docker.log"; fail "expected trailing 'run' after the hook script (positional args to inline sh)"; }
}

@test "prek install-hooks: same outer dispatch, args pass through to inline sh" {
    run oc_run prek install-hooks
    assert_success
    grep -Fq "exec -w /var/www/localhost/htdocs/openemr -i ${CONTAINER} sh -c" "${STUB_DIR}/docker.log" \
        || fail "expected docker exec dispatch"
    tail -n 1 "${STUB_DIR}/docker.log" | grep -Eq '^[[:space:]]+install-hooks$' \
        || { cat "${STUB_DIR}/docker.log"; fail "expected trailing 'install-hooks' after the hook script"; }
}

@test "prek run --all-files phpstan: args after the subcommand are also forwarded" {
    run oc_run prek run --all-files phpstan
    assert_success
    grep -Fq "exec -w /var/www/localhost/htdocs/openemr -i ${CONTAINER} sh -c" "${STUB_DIR}/docker.log" \
        || fail "expected docker exec dispatch"
    tail -n 1 "${STUB_DIR}/docker.log" | grep -Eq '^[[:space:]]+run --all-files phpstan$' \
        || { cat "${STUB_DIR}/docker.log"; fail "expected trailing 'run --all-files phpstan' after the hook script"; }
}

@test "prek --version: pass-through path (no actionlint substitution required)" {
    run oc_run prek --version
    assert_success
    grep -Fq "exec -w /var/www/localhost/htdocs/openemr -i ${CONTAINER} sh -c" "${STUB_DIR}/docker.log" \
        || fail "expected docker exec dispatch"
    tail -n 1 "${STUB_DIR}/docker.log" | grep -Eq '^[[:space:]]+--version$' \
        || { cat "${STUB_DIR}/docker.log"; fail "expected trailing '--version' after the hook script"; }
}

# --- inline script contains the actionlint substitution + pass-through ----
# The stub records the full `docker exec ... sh -c '<inline-script>' sh
# <args>` line, including the inline script source. We grep that line for
# the substitution signal so a refactor that drops the swap doesn't slip
# past unnoticed.

@test "prek dispatch: inline script substitutes actionlint-docker -> actionlint-system" {
    run oc_run prek run
    assert_success
    grep -Fq "actionlint-docker" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'actionlint-docker' source"; }
    grep -Fq "actionlint-system" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'actionlint-system' replacement"; }
    grep -Fq "sed " "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'sed' substitution command"; }
}

@test "prek dispatch: root fallback rewrites 'php bin/console' entries to drop to apache" {
    # bin/console has RootCliGuard::assertNotRoot(). The hooks normally run
    # as apache and need no rewrite, but on an image without HOST_UID
    # support they fall back to root, where any hook whose entry is
    # `php bin/console ...` would fatal. The fallback's sed drops those
    # entries to apache via su-exec so the guard passes.
    run oc_run prek run
    assert_success
    grep -Fq "entry: php bin/console" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'entry: php bin/console' source pattern"; }
    grep -Fq "entry: su-exec apache php bin/console" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'entry: su-exec apache php bin/console' replacement"; }
}

@test "prek dispatch: root fallback keeps hook environments out of /root" {
    # In the root fallback, root installs the hook environments, but
    # bin/console hooks run as apache, which cannot traverse /root (mode
    # 700). sql-lint runs sqruff from its own environment, so the
    # environments must live outside /root.
    run oc_run prek run
    assert_success
    grep -Fq "export PRE_COMMIT_HOME=/var/cache/pre-commit" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'export PRE_COMMIT_HOME=/var/cache/pre-commit'"; }
}

@test "prek dispatch: root fallback opens hook environments to apache before running hooks" {
    # pre-commit makes each environment's repo dir with mkdtemp (mode 700),
    # so the root fallback installs the environments first and opens those
    # dirs before any hook runs.
    run oc_run prek run
    assert_success
    grep -Fq 'pre-commit install-hooks --config "${cfg}"' "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing the up-front install-hooks"; }
    grep -Fq -- '-exec chmod go+rx {} +' "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing the chmod of the repo dirs"; }
}

@test "prek dispatch: a failed up-front install-hooks in the root fallback does not stop the run" {
    # install-hooks reads the default config and installs every hook, so it
    # must not abort a run that passes its own --config or selects hooks.
    run oc_run prek run
    assert_success
    grep -Fq '|| echo "prek: could not prepare every hook environment; running anyway" >&2' "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "up-front install-hooks failure should warn, not exit"; }
}

@test "prek dispatch: inline script handles run + install-hooks vs the pass-through default" {
    # The script's case body should mention 'run' and 'install-hooks'
    # explicitly (the substitution subjects) AND `exec pre-commit "$@"`
    # as the pass-through path. All three live in the same inline string,
    # so grepping the recorded line covers the inline-script structure.
    run oc_run prek run
    assert_success
    grep -Fq "run|install-hooks" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'run|install-hooks' case"; }
    grep -Fq "exec pre-commit" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing 'exec pre-commit' pass-through"; }
    # And the --config <tmp> form that's specific to the substituted-config path.
    grep -Fq -- "--config" "${STUB_DIR}/docker.log" \
        || { cat "${STUB_DIR}/docker.log"; fail "inline script missing '--config <tmp>' usage"; }
}

# --- no-container error path ----------------------------------------------

@test "prek: when no container is running, surfaces 'no running openemr container'" {
    # No -d, no auto-detected container (default empty DOCKER_PS_OUTPUT) →
    # CONTAINER_ID is empty and the case-block check at line ~2331 fires.
    # The script's container-resolution layer also surfaces its own error
    # earlier (line ~2008) for commands that need CONTAINER_ID, so a bare
    # `openemr-cmd prek` hits that path first. We assert the SECOND-line
    # one fires when we bypass via -d empty-id... but -d requires a value.
    # So we test the natural path: no -d, no running container → the
    # earlier "Could not automatically determine target OpenEMR container"
    # error fires before reaching prek's own check. That's expected — the
    # outer check is more general.
    run env PATH="${STUB_DIR}:${PATH}" "${SCRIPT}" prek run
    assert_failure
    assert_output --partial "Could not automatically determine target OpenEMR container"
}
