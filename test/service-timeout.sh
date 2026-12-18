#!/usr/bin/env bash
#
# Service-timeout smoke tests: scripts/set-service-timeout.sh against the live Admin API.
#
# Covers: dry run, module matching (version suffix and digit check), partial merge of the three timeouts,
# idempotency, module-id lookup of a long name (sha1 service id), reset, argument and connectivity errors, and that
# the gateway enforces the configured read timeout (504 when the upstream is slower, 200 once it is raised).
#
# The script is run from the host, as an operator would run it. Created resources are removed on exit.
# Runnable standalone: bash test/service-timeout.sh
#
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib.sh
source "${SCRIPT_DIR}/lib.sh"

TOOL="${SCRIPT_DIR}/../scripts/set-service-timeout.sh"
ADMIN_URL="http://${HOST}:${ADMIN_PORT}"
MODULE="mod-tmo-foo"
CONTROL="mod-tmo-foo-bar-1.0.0"   # shares the prefix, must never be touched by --module mod-tmo-foo
LONG_NAME="mod-tmo-long-service-name-that-needs-a-sha1-id-because-it-is-over-sixty-four-chars-1.0.0"
ROUTE="smoke-service-timeout"

# Service id: the name itself, or its sha1 when longer than 64 characters (as folio-integration-apisix does).
service_id() {
  if [ "${#1}" -le 64 ]; then
    printf '%s' "$1"
  else
    if command -v sha1sum >/dev/null; then
      printf '%s' "$1" | sha1sum | cut -d' ' -f1
    else
      printf '%s' "$1" | shasum -a 1 | cut -d' ' -f1
    fi
  fi
}

# Reads one field of a stored service, without CR (jq on Windows emits CRLF).
svc_field() { # <name> <jq-filter>
  curl -s "${ADMIN_HDR[@]}" "${ADMIN}/services/$(service_id "$1")" | jq -r ".value | $2" | tr -d '\r'
}

put_service() { # <name>
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "${ADMIN_HDR[@]}" \
    "${ADMIN}/services/$(service_id "$1")" \
    -d "{\"name\":\"$1\",\"upstream\":{\"type\":\"roundrobin\",\"scheme\":\"http\",\"pass_host\":\"pass\",\"nodes\":{\"echo:8080\":1}}}")
  { [ "${code}" = "200" ] || [ "${code}" = "201" ]; }
}

expect() { # <description> <expected> <actual>
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail "$1 (expected: $2, got: $3)"
  fi
}

# Runs the tool with the suite's connection settings. Sets RC (exit code), OUT (stdout) and ERR (stderr).
run_tool() {
  local errfile
  errfile="$(mktemp)"
  OUT="$(APISIX_ADMIN_URL="${ADMIN_URL}" APISIX_ADMIN_KEY="${ADMIN_KEY}" bash "${TOOL}" "$@" 2>"${errfile}")"
  RC=$?
  ERR="$(cat "${errfile}")"
  rm -f "${errfile}"
}

# shellcheck disable=SC2329  # run by the EXIT trap below
cleanup() {
  curl -s -o /dev/null -X DELETE "${ADMIN_HDR[@]}" "${ADMIN}/routes/${ROUTE}"
  local name
  for name in "${MODULE}-1.0.0" "${MODULE}-2.0.0" "${CONTROL}" "${LONG_NAME}"; do
    curl -s -o /dev/null -X DELETE "${ADMIN_HDR[@]}" "${ADMIN}/services/$(service_id "${name}")"
  done
}
trap cleanup EXIT

echo "== Service-timeout smoke tests =="
wait_for "${ADMIN}/routes" "Admin API" || exit 1
[ -f "${TOOL}" ] || { fail "script not found: ${TOOL}"; finish "Service timeout"; }

if put_service "${MODULE}-1.0.0" && put_service "${MODULE}-2.0.0" && put_service "${CONTROL}" \
  && put_service "${LONG_NAME}"; then
  pass "Created test services (two versions of ${MODULE}, a control, a long-name service)"
else
  fail "Could not create test services"
  finish "Service timeout"
fi

# 1. Dry run reports the change and writes nothing
run_tool --module "${MODULE}" --read 5 --dry-run
expect "Dry run exits 0" "0" "${RC}"
expect "Dry run reports both versions as would-update" "2" "$(grep -c '"result":"would-update"' <<<"${OUT}")"
expect "Dry run leaves the timeout unset" "null" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout')"

# 2. Set read on every version; the control service with the shared prefix is untouched
run_tool --module "${MODULE}" --read 5
expect "Set read exits 0" "0" "${RC}"
expect "${MODULE}-1.0.0 read=5" "5" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout.read')"
expect "${MODULE}-2.0.0 read=5" "5" "$(svc_field "${MODULE}-2.0.0" '.upstream.timeout.read')"
expect "Control ${CONTROL} is untouched" "null" "$(svc_field "${CONTROL}" '.upstream.timeout')"

# 3. Partial merge: setting send keeps read, and connect takes the APISIX default of 60
run_tool --module "${MODULE}" --send 7
expect "Partial set exits 0" "0" "${RC}"
expect "Partial set keeps read=5" "5" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout.read')"
expect "Partial set writes send=7" "7" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout.send')"
expect "Partial set fills connect with 60" "60" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout.connect')"
expect "Upstream nodes are unchanged after PATCH" '{"echo:8080":1}' \
  "$(svc_field "${MODULE}-1.0.0" '.upstream.nodes | tojson')"

# 4. Idempotent: the same request changes nothing
run_tool --module "${MODULE}" --send 7 --read 5
expect "Repeat run exits 0" "0" "${RC}"
expect "Repeat run reports both versions as unchanged" "2" "$(grep -c '"result":"unchanged"' <<<"${OUT}")"

# 5. Long name (sha1 service id) is found by its module id and updated
run_tool --module-id "${LONG_NAME}" --read 4
expect "Long-name service exits 0" "0" "${RC}"
expect "Long-name service read=4 (sha1 id)" "4" "$(svc_field "${LONG_NAME}" '.upstream.timeout.read')"

# 6. Name matching: a prefix that ends mid-name must not match, and an unknown module exits 1
run_tool --module "mod-tmo" --read 5
expect "Module 'mod-tmo' (prefix of mod-tmo-foo) matches nothing" "1" "${RC}"
run_tool --module "mod-tmo-nope" --read 5
expect "Unknown module exits 1" "1" "${RC}"

# 7. Reset removes the custom timeout and keeps the rest of the service
run_tool --module "${MODULE}" --reset
expect "Reset exits 0" "0" "${RC}"
expect "Reset removes the timeout from ${MODULE}-1.0.0" "null" "$(svc_field "${MODULE}-1.0.0" '.upstream.timeout')"
expect "Reset keeps upstream nodes" '{"echo:8080":1}' "$(svc_field "${MODULE}-1.0.0" '.upstream.nodes | tojson')"

# 8. Usage and connectivity errors exit 2
run_tool --module "${MODULE}"
expect "No --connect/--send/--read/--reset exits 2" "2" "${RC}"
run_tool --module "${MODULE}" --read abc
expect "Non-numeric timeout exits 2" "2" "${RC}"
run_tool --module "${MODULE}" --reset --read 5
expect "--reset with a timeout exits 2" "2" "${RC}"
run_tool --module "${MODULE}" --read 5 --apisix-key wrong-key
expect "Rejected key exits 2" "2" "${RC}"
expect "Rejected key is reported" "1" "$(grep -c 'rejected the key' <<<"${ERR}")"
RC=0
OUT="$(APISIX_ADMIN_URL="http://${HOST}:1" APISIX_ADMIN_KEY="${ADMIN_KEY}" bash "${TOOL}" --module "${MODULE}" --read 5 2>/dev/null)" || RC=$?
expect "Unreachable Admin API exits 2" "2" "${RC}"
RC=0
OUT="$(env -u APISIX_ADMIN_KEY APISIX_ADMIN_URL="${ADMIN_URL}" bash "${TOOL}" --module "${MODULE}" --read 5 2>/dev/null)" || RC=$?
expect "Missing key exits 2" "2" "${RC}"
# Missing curl/jq: PATH is emptied for the child shell, so the tool check must fail before any request is made
BASH_BIN="$(command -v bash)"
RC=0
ERR="$(env PATH=/nonexistent "${BASH_BIN}" "${TOOL}" --module "${MODULE}" --read 5 2>&1 >/dev/null)" || RC=$?
expect "Missing curl/jq exits 2" "2" "${RC}"
expect "Missing curl/jq is reported as such (not as a bad timeout)" "1" "$(grep -c 'is required' <<<"${ERR}")"

# 9. The gateway enforces the configured read timeout (route -> ${MODULE}-1.0.0, upstream delays 2 s)
route_code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "${ADMIN_HDR[@]}" "${ADMIN}/routes/${ROUTE}" \
  -d "{\"uri\":\"/svc-timeout-test/*\",\"service_id\":\"${MODULE}-1.0.0\"}")
if [ "${route_code}" = "200" ] || [ "${route_code}" = "201" ]; then
  pass "Created route ${ROUTE} (${route_code})"
else
  fail "Failed to create route ${ROUTE} (${route_code})"
fi

# APISIX applies etcd changes asynchronously, so poll the proxy until the expected code appears (up to 10 tries).
proxy_expect() { # <expected-code> <description>
  local want="$1" desc="$2" code="" i
  for ((i = 0; i < 10; i++)); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -H 'x-set-response-delay-ms: 2000' \
      "${PROXY}/svc-timeout-test/")
    [ "${code}" = "${want}" ] && break
    sleep 1
  done
  expect "${desc}" "${want}" "${code}"
}

run_tool --module-id "${MODULE}-1.0.0" --read 1
proxy_expect "504" "Upstream slower than read=1 returns 504 through the gateway"

run_tool --module-id "${MODULE}-1.0.0" --read 5
proxy_expect "200" "Same upstream with read=5 returns 200 through the gateway"

finish "Service timeout"
