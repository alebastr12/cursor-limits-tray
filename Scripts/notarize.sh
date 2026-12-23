#!/usr/bin/env bash
# Notarize and staple a signed .app bundle or .dmg disk image.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TARGET="${1:-}"
PROFILE="${NOTARY_PROFILE:-trayailimits}"
if [[ -z "${TARGET}" || ! -e "${TARGET}" ]]; then
  echo "Usage: NOTARY_PROFILE=trayailimits $0 <TrayAILimits.app|TrayAILimits.dmg>" >&2
  exit 2
fi

TMP_ZIP=""
cleanup() {
  if [[ -n "${TMP_ZIP}" ]]; then
    rm -f "${TMP_ZIP}"
  fi
}
trap cleanup EXIT

SUBMIT_PATH="${TARGET}"
if [[ "${TARGET}" == *.app ]]; then
  TMP_ZIP="$(mktemp "${TMPDIR:-/tmp}/trayailimits-notarize.XXXXXX.zip")"
  ditto -c -k --sequesterRsrc --keepParent "${TARGET}" "${TMP_ZIP}"
  SUBMIT_PATH="${TMP_ZIP}"
fi

echo "Submitting ${TARGET} for notarization (profile: ${PROFILE})…"
RESULT="$(xcrun notarytool submit "${SUBMIT_PATH}" --keychain-profile "${PROFILE}" --wait --output-format json)"
echo "${RESULT}"
STATUS="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("status", ""))' <<<"${RESULT}")"
if [[ "${STATUS}" != "Accepted" ]]; then
  SUBMISSION_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' <<<"${RESULT}")"
  echo "Notarization failed (status: ${STATUS:-unknown}, id: ${SUBMISSION_ID:-unknown})" >&2
  if [[ -n "${SUBMISSION_ID}" ]]; then
    xcrun notarytool log "${SUBMISSION_ID}" --keychain-profile "${PROFILE}" >&2 || true
  fi
  exit 1
fi

xcrun stapler staple "${TARGET}"
xcrun stapler validate "${TARGET}"
if [[ "${TARGET}" == *.app ]]; then
  spctl -a -vv --type execute "${TARGET}"
else
  spctl -a -vv --type open --context context:primary-signature "${TARGET}" || true
fi
echo "Notarized and stapled ${TARGET}"
