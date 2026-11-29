#!/usr/bin/env bash
#
# Start an OpenVoxDB image against a throwaway PostgreSQL, wait for it to
# report healthy and check the version it serves.
#
# With an OpenVox Server image as the fourth argument, the test runs the image's
# default TLS path instead: the server acts as the CA, OpenVoxDB fetches a
# certificate from it, and the test checks the HTTPS listener on port 8081.
#
# Usage: tests/smoke.sh <image> <expected version> [postgresql major] [openvoxserver image]

set -euo pipefail

usage="usage: $0 <image> <expected version> [postgresql major] [openvoxserver image]"
image=${1:?${usage}}
expected=${2:?${usage}}
pg_major=${3:-17}
server_image=${4:-}
# The TLS path also waits for the OpenVox Server CA to start before OpenVoxDB
# can fetch its certificate, so it gets longer to become healthy.
if [ -n "${server_image}" ]; then
  timeout=${SMOKE_TIMEOUT:-600}
else
  timeout=${SMOKE_TIMEOUT:-300}
fi

name="openvoxdb-smoke-$$"
network="${name}"
pg="${name}-postgres"
server="${name}-openvoxserver"
db="${name}-openvoxdb"

cleanup() {
  docker rm -f "${db}" "${server}" "${pg}" > /dev/null 2>&1 || true
  docker network rm "${network}" > /dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "smoke: $*" >&2
  for c in "${pg}" "${server}" "${db}"; do
    if docker inspect "${c}" > /dev/null 2>&1; then
      echo "----- ${c} logs -----" >&2
      docker logs "${c}" >&2 || true
    fi
  done
  exit 1
}

# OpenVoxDB 9 no longer ships these, so the 9 images leave them out (see
# MIGRATION.md); the 8 images keep them.
major=${expected%%.*}
for path in \
  /opt/puppetlabs/server/apps/puppetdb/ezbake-functions.sh \
  /opt/puppetlabs/server/apps/puppetdb/cli/apps/start \
  /opt/puppetlabs/server/apps/puppetdb/cli/apps/stop; do
  rc=0
  docker run --rm --entrypoint /bin/sh "${image}" -c "test -e '${path}'" || rc=$?
  case "${rc}" in
    0) present=true ;;
    1) present=false ;;
    *) fail "could not check for ${path} in ${image} (exit ${rc})" ;;
  esac
  if [ "${major}" -lt 9 ] && [ "${present}" = false ]; then
    fail "${path} is missing from an OpenVoxDB ${major} image"
  elif [ "${major}" -ge 9 ] && [ "${present}" = true ]; then
    fail "${path} is present in an OpenVoxDB ${major} image"
  fi
done

docker network create "${network}" > /dev/null || fail "could not create network ${network}"

# The floating tag is deliberate: the test should track the PostgreSQL minor
# releases users run, not a pinned build.
docker run -d --name "${pg}" --network "${network}" \
  -e POSTGRES_USER=openvoxdb \
  -e POSTGRES_PASSWORD=openvoxdb \
  -e POSTGRES_DB=openvoxdb \
  "postgres:${pg_major}-alpine" > /dev/null || fail "could not start PostgreSQL"

if [ -n "${server_image}" ]; then
  # Start the CA alongside PostgreSQL; OpenVoxDB waits for it to be healthy.
  # CI passes the floating openvoxserver:<release> tag on purpose: the test
  # should catch an incompatibility with the server release users pair with
  # this OpenVoxDB release. If the server image itself is broken, its logs are
  # printed on failure.
  docker run -d --name "${server}" --network "${network}" --network-alias puppet \
    -e USE_OPENVOXDB=false \
    "${server_image}" > /dev/null || fail "could not start ${server_image}"
fi

# Start OpenVoxDB only once PostgreSQL answers: the image waits just 30s for it
# by default (OPENVOXDB_WAITFORHOST_SECONDS), which a slow runner can exceed.
# The PostgreSQL image's init phase only listens on the Unix socket, so a TCP
# answer means the final server is up. The database stays empty: creating the
# pg_trgm extension is the OpenVoxDB image's job, checked below.
pg_ready=false
for _ in $(seq 1 60); do
  if docker exec "${pg}" pg_isready -q -h 127.0.0.1 -U openvoxdb; then
    pg_ready=true
    break
  fi
  sleep 1
done
if [ "${pg_ready}" = false ]; then
  fail "PostgreSQL not ready after 60s"
fi

if [ -n "${server_image}" ]; then
  use_server=true
else
  use_server=false
fi
docker run -d --name "${db}" --network "${network}" --network-alias openvoxdb \
  -e USE_OPENVOXSERVER="${use_server}" \
  -e OPENVOXDB_POSTGRES_HOSTNAME="${pg}" \
  "${image}" > /dev/null || fail "could not start ${image}"

deadline=$((SECONDS + timeout))
while :; do
  status=$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' "${db}") \
    || fail "could not inspect ${db}"
  case "${status}" in
    "running healthy") break ;;
    "running "*) ;;
    *) fail "container stopped (${status})" ;;
  esac
  if [ "${SECONDS}" -ge "${deadline}" ]; then
    fail "not healthy after ${timeout}s (${status})"
  fi
  sleep 5
done

version=$(docker exec "${db}" curl -fsS http://localhost:8080/pdb/meta/v1/version) \
  || fail "version endpoint did not answer"
if ! grep -q "\"version\" *: *\"${expected}\"" <<< "${version}"; then
  fail "expected version ${expected}, got: ${version}"
fi

extension=$(docker exec "${pg}" psql -q -h 127.0.0.1 -U openvoxdb -d openvoxdb -tA \
  -c "SELECT extname FROM pg_extension WHERE extname = 'pg_trgm'") \
  || fail "could not query PostgreSQL for the pg_trgm extension"
if [ "${extension}" != pg_trgm ]; then
  fail "the image did not create the pg_trgm extension"
fi

if [ "${use_server}" = true ]; then
  # Use the certificate the CA signed for this host as the client certificate.
  # shellcheck disable=SC2016 # expanded inside the container
  if ! docker exec "${db}" sh -c 'curl -fsS \
      --resolve "${CERTNAME}:8081:127.0.0.1" \
      --cacert "${SSLDIR}/certs/ca.pem" \
      --cert "${SSLDIR}/certs/server.crt" \
      --key "${SSLDIR}/private_keys/server.key" \
      "https://${CERTNAME}:8081/status/v1/services/puppetdb-status"' \
      | grep -q '"state":"running"'; then
    fail "HTTPS listener on 8081 did not answer with a CA-signed certificate"
  fi
  echo "smoke: ${image} is healthy over TLS and serves OpenVoxDB ${expected}"
else
  echo "smoke: ${image} is healthy and serves OpenVoxDB ${expected}"
fi
