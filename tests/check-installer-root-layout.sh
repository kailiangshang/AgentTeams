#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${ROOT_DIR}/install/agentteams-install.sh"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "${TEST_TMP}"' EXIT

die() {
    echo "TEST ERROR: $*" >&2
    exit 1
}

log() {
    :
}

eval "$(
    sed -n \
        -e '/^_runtime_root_enabled()/,/^}/p' \
        -e '/^_runtime_root_preserves_data()/,/^}/p' \
        -e '/^_init_runtime_root_layout()/,/^}/p' \
        -e '/^_ensure_bind_backed_volume()/,/^}/p' \
        "${INSTALLER}"
)"

for helper in \
    _runtime_root_enabled \
    _runtime_root_preserves_data \
    _init_runtime_root_layout \
    _ensure_bind_backed_volume
do
    if ! declare -F "${helper}" >/dev/null; then
        echo "FAIL: installer helper ${helper} is missing" >&2
        exit 1
    fi
done

reset_layout_vars() {
    unset AGENTTEAMS_ROOT_DIR AGENTTEAMS_ENV_FILE AGENTTEAMS_WORKSPACE_DIR \
        AGENTTEAMS_HOST_SHARE_DIR AGENTTEAMS_ROOT_DATA_DIR \
        AGENTTEAMS_ROOT_DASHBOARD_DIR
}

reset_layout_vars
AGENTTEAMS_ROOT_DIR="relative/path"
if (_init_runtime_root_layout create >/dev/null 2>&1); then
    echo "FAIL: relative AGENTTEAMS_ROOT_DIR was accepted" >&2
    exit 1
fi

reset_layout_vars
AGENTTEAMS_ROOT_DIR="/"
if (_init_runtime_root_layout create >/dev/null 2>&1); then
    echo "FAIL: root AGENTTEAMS_ROOT_DIR was accepted" >&2
    exit 1
fi

reset_layout_vars
AGENTTEAMS_ROOT_DIR="${TEST_TMP}/layout/../layout"
_init_runtime_root_layout create
EXPECTED_ROOT="$(realpath -m "${TEST_TMP}/layout")"
[ "${AGENTTEAMS_ROOT_DIR}" = "${EXPECTED_ROOT}" ] || die "root path was not canonicalized"
[ "${AGENTTEAMS_ROOT_DATA_DIR}" = "${EXPECTED_ROOT}/data" ] || die "wrong data path"
[ "${AGENTTEAMS_ROOT_DASHBOARD_DIR}" = "${EXPECTED_ROOT}/dashboard" ] || die "wrong dashboard path"
[ "${AGENTTEAMS_WORKSPACE_DIR}" = "${EXPECTED_ROOT}/manager" ] || die "wrong manager path"
[ "${AGENTTEAMS_HOST_SHARE_DIR}" = "${EXPECTED_ROOT}/share" ] || die "wrong share path"
[ "${AGENTTEAMS_ENV_FILE}" = "${EXPECTED_ROOT}/config/agentteams-manager.env" ] || die "wrong env path"
for child in data dashboard manager share config; do
    [ -d "${EXPECTED_ROOT}/${child}" ] || die "missing root child directory ${child}"
done

reset_layout_vars
AGENTTEAMS_ROOT_DIR="${TEST_TMP}/overrides"
AGENTTEAMS_ENV_FILE="${TEST_TMP}/custom.env"
AGENTTEAMS_WORKSPACE_DIR="${TEST_TMP}/custom-manager"
AGENTTEAMS_HOST_SHARE_DIR="${TEST_TMP}/custom-share"
_init_runtime_root_layout create
[ "${AGENTTEAMS_ENV_FILE}" = "${TEST_TMP}/custom.env" ] || die "env override was replaced"
[ "${AGENTTEAMS_WORKSPACE_DIR}" = "${TEST_TMP}/custom-manager" ] || die "workspace override was replaced"
[ "${AGENTTEAMS_HOST_SHARE_DIR}" = "${TEST_TMP}/custom-share" ] || die "share override was replaced"

reset_layout_vars
_init_runtime_root_layout create
if _runtime_root_enabled; then
    die "root mode enabled with AGENTTEAMS_ROOT_DIR unset"
fi
[ -z "${AGENTTEAMS_ENV_FILE:-}" ] || die "root-unset env default changed"
[ -z "${AGENTTEAMS_WORKSPACE_DIR:-}" ] || die "root-unset workspace default changed"
[ -z "${AGENTTEAMS_HOST_SHARE_DIR:-}" ] || die "root-unset share default changed"

FAKE_STATE="${TEST_TMP}/fake-volume-state"
FAKE_LOG="${TEST_TMP}/fake-volume.log"
FAKE_BIN="${TEST_TMP}/bin"
mkdir -p "${FAKE_STATE}" "${FAKE_BIN}"
export FAKE_STATE FAKE_LOG

cat > "${FAKE_BIN}/fake-container" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [ "$1" != "volume" ]; then
    exit 2
fi
operation="$2"
shift 2

case "${operation}" in
    inspect)
        format=""
        if [ "${1:-}" = "--format" ]; then
            format="$2"
            shift 2
        fi
        name="$1"
        state_file="${FAKE_STATE}/${name}"
        [ -f "${state_file}" ] || exit 1
        IFS='|' read -r driver type options device < "${state_file}"
        if [ -n "${format}" ]; then
            printf '%s|%s|%s|%s\n' "${driver}" "${type}" "${options}" "${device}"
        fi
        ;;
    create)
        driver="local"
        type=""
        options=""
        device=""
        while [ "$#" -gt 1 ]; do
            case "$1" in
                --driver)
                    driver="$2"
                    shift 2
                    ;;
                --opt)
                    case "$2" in
                        type=*) type="${2#type=}" ;;
                        o=*) options="${2#o=}" ;;
                        device=*) device="${2#device=}" ;;
                    esac
                    shift 2
                    ;;
                *)
                    exit 2
                    ;;
            esac
        done
        name="$1"
        printf '%s|%s|%s|%s\n' "${driver}" "${type}" "${options}" "${device}" > "${FAKE_STATE}/${name}"
        printf 'create %s\n' "${name}" >> "${FAKE_LOG}"
        printf '%s\n' "${name}"
        ;;
    *)
        exit 2
        ;;
esac
EOF
chmod +x "${FAKE_BIN}/fake-container"

DOCKER_CMD="${FAKE_BIN}/fake-container"
export DOCKER_CMD

VOLUME_ROOT="${TEST_TMP}/volumes"
mkdir -p "${VOLUME_ROOT}/data" "${VOLUME_ROOT}/dashboard" "${VOLUME_ROOT}/elsewhere"

_ensure_bind_backed_volume "agentteams-data" "${VOLUME_ROOT}/data"
[ "$(cat "${FAKE_STATE}/agentteams-data")" = "local|none|bind|$(realpath -m "${VOLUME_ROOT}/data")" ] || \
    die "data volume was not created with the required bind options"
_ensure_bind_backed_volume "agentteams-data" "${VOLUME_ROOT}/data"
[ "$(grep -c '^create agentteams-data$' "${FAKE_LOG}")" -eq 1 ] || die "matching volume was not reused"

_ensure_bind_backed_volume "agentteams-dashboard-data" "${VOLUME_ROOT}/dashboard"
[ "$(cat "${FAKE_STATE}/agentteams-dashboard-data")" = "local|none|bind|$(realpath -m "${VOLUME_ROOT}/dashboard")" ] || \
    die "dashboard volume was not bound to the dashboard root"

printf 'local|||\n' > "${FAKE_STATE}/ordinary-volume"
if (_ensure_bind_backed_volume "ordinary-volume" "${VOLUME_ROOT}/data" >/dev/null 2>&1); then
    die "ordinary same-name volume was accepted"
fi
[ -f "${FAKE_STATE}/ordinary-volume" ] || die "conflicting ordinary volume was deleted"

printf 'local|none|bind|%s\n' "$(realpath -m "${VOLUME_ROOT}/elsewhere")" > "${FAKE_STATE}/wrong-bind"
if (_ensure_bind_backed_volume "wrong-bind" "${VOLUME_ROOT}/data" >/dev/null 2>&1); then
    die "volume bound to another path was accepted"
fi
[ -f "${FAKE_STATE}/wrong-bind" ] || die "conflicting bind volume was deleted"

unset AGENTTEAMS_ROOT_DIR
if _runtime_root_preserves_data; then
    die "root-unset cleanup would preserve upstream data"
fi
AGENTTEAMS_ROOT_DIR="${TEST_TMP}/preserved"
_runtime_root_preserves_data || die "root-mode cleanup would delete host data"

reinstall_block="$(sed -n '/        2|reinstall)/,/            ;;/p' "${INSTALLER}")"
uninstall_block="$(sed -n '/^uninstall_agentteams()/,/^}/p' "${INSTALLER}")"
grep -Fq '_runtime_root_preserves_data' <<<"${reinstall_block}" || die "reinstall does not guard root data"
grep -Fq '_runtime_root_preserves_data' <<<"${uninstall_block}" || die "uninstall does not guard root data"
grep -Fq '_ensure_bind_backed_volume "${AGENTTEAMS_DATA_DIR}" "${AGENTTEAMS_ROOT_DATA_DIR}"' "${INSTALLER}" || \
    die "main data volume is not wired to the bind helper"
grep -Fq '_ensure_bind_backed_volume "agentteams-dashboard-data" "${AGENTTEAMS_ROOT_DASHBOARD_DIR}"' "${INSTALLER}" || \
    die "dashboard volume is not wired to the bind helper"
grep -Fq 'AGENTTEAMS_ROOT_DIR=${AGENTTEAMS_ROOT_DIR:-}' "${INSTALLER}" || \
    die "root directory is not persisted in the generated env file"

echo "PASS: installer unified runtime root layout and bind volumes are safe and compatible"
