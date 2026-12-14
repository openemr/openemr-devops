#!/usr/bin/env bash
#
# Copy OpenEMR's PHPUnit test files into a running OpenEMR pod.
#
# OpenEMR's published images ship what the release tarball ships, so from
# 8.7.0 on (and in every master-built image) they carry no tests/, tools/ or
# phpunit*.xml (openemr/openemr#16264). Older images still carry them. Either
# way the in-pod PHPUnit runs need the test files that match the code in the
# image, so this script fetches them from the commit the image was built from
# and copies them over the web root. On an image that already has them, it
# rewrites the same files.
#
# The commit comes from, in order:
#   1. OPENEMR_REVISION, when set.
#   2. /root/openemr-source-commit in the container. Images built after
#      openemr/openemr#16264 record the exact commit there.
#   3. The image's org.opencontainers.image.revision label, but only when it
#      names a release tag (v8_6_0) or a commit SHA. Master and rel-branch
#      builds label the branch name, and that branch's head moves on after
#      the build, so fetching it could pair the image with newer tests. The
#      script fails instead and asks for OPENEMR_REVISION.
#
# Usage: install-openemr-test-files.sh <pod> [container]
#   container defaults to "openemr".
#
# Environment
#   OPENEMR_REPO       git URL to fetch from
#                      (default https://github.com/openemr/openemr.git)
#   OPENEMR_REVISION   use this ref instead of the one the image records
#                      (a local image, or a branch-labelled one without
#                      the commit file)
#
# Needs kubectl, git, jq, and docker buildx (for `imagetools inspect`).

set -euo pipefail

WEB_ROOT=/var/www/localhost/htdocs/openemr

fail() {
    echo "::error::$*" >&2
    exit 1
}

pod="${1:-}"
container="${2:-openemr}"
[[ -n "${pod}" ]] || fail "usage: $0 <pod> [container]"
repo="${OPENEMR_REPO:-https://github.com/openemr/openemr.git}"

COMMIT_FILE=/root/openemr-source-commit

revision="${OPENEMR_REVISION:-}"
if [[ -z "${revision}" ]]; then
    recorded=$(kubectl exec "${pod}" -c "${container}" -- cat "${COMMIT_FILE}" 2>/dev/null || true)
    if [[ "${recorded}" =~ ^[0-9a-f]{40}$ ]]; then
        revision="${recorded}"
        echo "${pod} records its source commit ${revision} in ${COMMIT_FILE}"
    fi
fi
if [[ -z "${revision}" ]]; then
    image=$(kubectl get pod "${pod}" -o jsonpath="{.spec.containers[?(@.name==\"${container}\")].image}")
    [[ -n "${image}" ]] || fail "pod ${pod} has no container named ${container}"
    # A multi-arch image reports one config per platform; every platform must
    # name the same revision, or the test files can't match them all.
    config=$(docker buildx imagetools inspect "${image}" --format '{{json .Image}}')
    revisions=$(jq -r 'if has("config") then [.config] else [.[].config] end
                       | map(.Labels["org.opencontainers.image.revision"] // "") | unique | .[]' <<< "${config}")
    revs=()
    while IFS= read -r rev; do
        revs+=("${rev}")
    done <<< "${revisions}"
    if (( ${#revs[@]} != 1 )) || [[ -z "${revs[0]}" ]]; then
        fail "${image} does not record exactly one org.opencontainers.image.revision (got: ${revs[*]:-none})"
    fi
    if [[ ! "${revs[0]}" =~ ^(v[0-9]+(_[0-9]+)+|[0-9a-f]{40})$ ]]; then
        fail "${image} has no ${COMMIT_FILE} and its revision label '${revs[0]}' is a branch, whose head may have moved since the build; set OPENEMR_REVISION to the commit the image was built from"
    fi
    revision="${revs[0]}"
    echo "${image} was built from ${revision}"
fi

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# fetch, not clone --branch: the revision may be a branch, a tag or a SHA.
# Sparse and blob-filtered so only tests/, tools/ and the root files download.
git init --quiet "${work}/src"
git -C "${work}/src" sparse-checkout set --cone tests tools
git -C "${work}/src" fetch --quiet --depth 1 --filter=blob:none "${repo}" "${revision}"
git -C "${work}/src" checkout --quiet FETCH_HEAD

[[ -f "${work}/src/tests/bootstrap.php" ]] || fail "${revision} has no tests/bootstrap.php"
[[ -f "${work}/src/phpunit.xml" ]] || fail "${revision} has no phpunit.xml"

# tools/ holds composer.json's autoload-dev OpenEMR\Release\ classes on
# releases that have it; older releases don't, so copy it only if present.
paths=(tests)
[[ -d "${work}/src/tools" ]] && paths+=(tools)
for config in "${work}/src"/phpunit*.xml; do
    paths+=("$(basename "${config}")")
done

echo "Copying ${paths[*]} from ${revision} into ${pod}:${WEB_ROOT}"
tar -C "${work}/src" -cf - "${paths[@]}" \
    | kubectl exec -i "${pod}" -c "${container}" -- tar -xf - -C "${WEB_ROOT}"

kubectl exec "${pod}" -c "${container}" -- \
    sh -c "test -f '${WEB_ROOT}/tests/bootstrap.php' && test -f '${WEB_ROOT}/phpunit.xml'" \
    || fail "the test files did not land in ${pod}:${WEB_ROOT}"
echo "✓ ${pod} has the test files from ${revision}"
