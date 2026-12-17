#!/bin/sh
set -euf

readonly chart=charts/infegate
readonly work_dir="$(mktemp -d)"
readonly container="infegate-retention-$$"
readonly retention_password="retention-Pw-$$-not-in-argv"

cleanup() {
  docker rm -f "${container}" >/dev/null 2>&1 || true
  rm -rf "${work_dir}"
}
trap cleanup EXIT INT TERM

render() {
  helm template infegate "${chart}" \
    --set-string publicUrl=https://ai.test.example \
    --set-string api.database.existingSecret=infegate-db \
    --set-string api.oidc.issuer=https://id.test.example \
    --set-string api.oidc.clientId=infegate \
    --set-string api.oidc.existingSecret=infegate-oidc \
    --set-string api.oidc.authorizationRule=true \
    --set-string api.runtime.existingSecret=infegate-runtime \
    --set api.audit.capturePayloads=true \
    --set api.audit.retention.enabled=true \
    "$@"
}

# Prints "NAME secret/key" or "NAME =value" for each env entry of the container.
env_entries() {
  awk '
    /^              env:$/ { capture = 1; next }
    capture && /^              [a-zA-Z]/ { exit }
    capture && /^                - name: / { name = $3 }
    capture && /^                      name: / { secret = $2; gsub(/"/, "", secret) }
    capture && /^                      key: / { key = $2; gsub(/"/, "", key); print name, secret "/" key }
    capture && /^                  value: / { value = $2; gsub(/"/, "", value); print name, "=" value }
  ' "$1"
}

render --show-only templates/retention-configmap.yaml > "${work_dir}/rendered.yaml"
render --show-only templates/retention-cronjob.yaml > "${work_dir}/cronjob.yaml"
grep -q '^            runAsUser: 70$' "${work_dir}/cronjob.yaml"
grep -q '^            runAsGroup: 70$' "${work_dir}/cronjob.yaml"
grep -q '^                allowPrivilegeEscalation: false$' "${work_dir}/cronjob.yaml"
grep -q '^                readOnlyRootFilesystem: true$' "${work_dir}/cronjob.yaml"

# The connection must reach psql through libpq variables only, so no shell, no
# --dbname, and no expansion of a variable into the process arguments.
awk '
  /^              command:$/ { capture = 1; next }
  capture && /^                - / { sub(/^                - /, ""); print; next }
  capture { exit }
' "${work_dir}/cronjob.yaml" > "${work_dir}/command.txt"
printf '%s\n' psql --no-password --file=/etc/infegate/retention.sql | diff -u - "${work_dir}/command.txt"
# shellcheck disable=SC2016
if grep -Eq '^              args:|dbname=|--dbname|\$PG|/bin/sh|postgres(ql)?://|key: "uri"' "${work_dir}/cronjob.yaml"; then
  echo "the retention CronJob can put connection details in the process arguments" >&2
  exit 1
fi

env_entries "${work_dir}/cronjob.yaml" > "${work_dir}/env.txt"
cat > "${work_dir}/expected-env.txt" <<'ENV'
PGDATABASE infegate-db/dbname
PGHOST infegate-db/host
PGPASSWORD infegate-db/password
PGPORT infegate-db/port
PGUSER infegate-db/user
ENV
diff -u "${work_dir}/expected-env.txt" "${work_dir}/env.txt"

render --show-only templates/retention-cronjob.yaml \
  --set-string api.audit.retention.database.existingSecret=infegate-retention-db \
  --set-string api.audit.retention.database.keys.host=PGHOST \
  --set-string api.audit.retention.database.keys.password=retention-password \
  --set-string api.audit.retention.database.sslMode=verify-full \
  > "${work_dir}/cronjob-override.yaml"
env_entries "${work_dir}/cronjob-override.yaml" > "${work_dir}/env-override.txt"
cat > "${work_dir}/expected-env-override.txt" <<'ENV'
PGDATABASE infegate-retention-db/dbname
PGHOST infegate-retention-db/PGHOST
PGPASSWORD infegate-retention-db/retention-password
PGPORT infegate-retention-db/port
PGUSER infegate-retention-db/user
PGSSLMODE =verify-full
ENV
diff -u "${work_dir}/expected-env-override.txt" "${work_dir}/env-override.txt"

if render --show-only templates/retention-cronjob.yaml \
  --set-string api.audit.retention.database.sslMode=sometimes \
  > "${work_dir}/invalid-sslmode.txt" 2>&1; then
  echo "an unknown sslMode rendered" >&2
  exit 1
fi

awk '
  /^  retention.sql: \|$/ { capture = 1; next }
  capture && /^---$/ { exit }
  capture { sub(/^    /, ""); print }
' "${work_dir}/rendered.yaml" > "${work_dir}/retention.sql"

docker run --detach --name "${container}" \
  --env POSTGRES_PASSWORD=test \
  --env POSTGRES_DB=infegate \
  postgres:18-alpine >/dev/null

attempt=0
until docker exec "${container}" psql --username postgres --dbname infegate \
  --tuples-only --command='SELECT 1' >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if test "${attempt}" -ge 60; then
    docker logs "${container}" >&2
    exit 1
  fi
  sleep 1
done

docker exec --interactive "${container}" psql \
  --username postgres --dbname infegate --set ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE request_logs (
  id text PRIMARY KEY,
  completed_at timestamptz NOT NULL,
  has_payload boolean NOT NULL,
  attributes_json jsonb NOT NULL
);

CREATE TABLE request_log_payloads (
  log_id text PRIMARY KEY REFERENCES request_logs(id) ON DELETE CASCADE,
  request_prompt_json jsonb,
  response_completion_json jsonb
);

INSERT INTO request_logs (id, completed_at, has_payload, attributes_json) VALUES
  ('recent', CURRENT_TIMESTAMP - INTERVAL '29 days', true, '{"mcp.tool.arguments":{"safe":true},"route":"recent"}'),
  ('payload-expired', CURRENT_TIMESTAMP - INTERVAL '31 days', true, '{"mcp.tool.arguments":{"secret":true},"mcp.tool.result":"secret","mcp.tool.error":"secret","route":"kept"}'),
  ('metadata-expired', CURRENT_TIMESTAMP - INTERVAL '366 days', true, '{"route":"expired"}');

INSERT INTO request_log_payloads (log_id, request_prompt_json, response_completion_json) VALUES
  ('recent', '{"prompt":"recent"}', '{"completion":"recent"}'),
  ('payload-expired', '{"prompt":"expired"}', '{"completion":"expired"}'),
  ('metadata-expired', '{"prompt":"expired"}', '{"completion":"expired"}');

CREATE ROLE infegate_retention LOGIN;
GRANT SELECT, UPDATE, DELETE ON request_logs, request_log_payloads TO infegate_retention;
SQL
printf "ALTER ROLE infegate_retention PASSWORD '%s';\n" "${retention_password}" |
  docker exec --interactive "${container}" psql \
    --username postgres --dbname infegate --set ON_ERROR_STOP=1 --quiet

# Values of a CloudNativePG-shaped Secret, looked up through the rendered keys.
secret_value() {
  case "$1" in
    infegate-db/host) echo 127.0.0.1 ;;
    infegate-db/port) echo 5432 ;;
    infegate-db/dbname) echo infegate ;;
    infegate-db/user) echo infegate_retention ;;
    infegate-db/password) echo "${retention_password}" ;;
    *) echo "unexpected Secret reference: $1" >&2; return 1 ;;
  esac
}

: > "${work_dir}/job.env"
while read -r name source; do
  case "${source}" in
    =*) value=${source#=} ;;
    *) value=$(secret_value "${source}") ;;
  esac
  printf '%s=%s\n' "${name}" "${value}" >> "${work_dir}/job.env"
done < "${work_dir}/env.txt"

docker exec "${container}" mkdir -p /etc/infegate
docker cp "${work_dir}/retention.sql" "${container}:/etc/infegate/retention.sql"

# Hold a lock on request_logs so the job blocks while its argv is inspected.
docker exec --detach --env PGAPPNAME=retention-lock "${container}" psql \
  --username postgres --dbname infegate \
  --command='BEGIN; LOCK TABLE request_logs IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(600); COMMIT;'

wait_for_query() {
  attempt=0
  until test "$(docker exec "${container}" psql --username postgres --dbname infegate \
    --tuples-only --no-align --command="$1")" = 1; do
    attempt=$((attempt + 1))
    if test "${attempt}" -ge 60; then
      echo "timed out waiting for: $1" >&2
      exit 1
    fi
    sleep 1
  done
}

wait_for_query "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'retention-lock' AND wait_event = 'PgSleep'"

# Run the rendered command as the CronJob does: libpq variables over TCP, as UID 70.
# An env file keeps the password out of this docker client's own arguments too.
# shellcheck disable=SC2046
docker exec --user 70:70 --env-file "${work_dir}/job.env" \
  "${container}" $(cat "${work_dir}/command.txt") \
  > "${work_dir}/first-run.txt" 2>&1 &
job_pid=$!

wait_for_query "SELECT count(*) FROM pg_stat_activity WHERE usename = 'infegate_retention' AND wait_event_type = 'Lock'"

docker exec "${container}" sh -c \
  'for f in /proc/[0-9]*/cmdline; do tr "\000" " " < "$f" 2>/dev/null; echo; done' \
  > "${work_dir}/cmdlines.txt"
grep -q 'psql --no-password --file=/etc/infegate/retention.sql' "${work_dir}/cmdlines.txt" || {
  echo "the retention psql process was not running during the argv scan" >&2
  exit 1
}
if grep -Fq "${retention_password}" "${work_dir}/cmdlines.txt"; then
  echo "the database password appears in a process command line" >&2
  exit 1
fi
if grep -Eq 'postgres(ql)?://' "${work_dir}/cmdlines.txt"; then
  echo "a database URI appears in a process command line" >&2
  exit 1
fi

docker exec "${container}" psql --username postgres --dbname infegate --quiet \
  --command="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'retention-lock'" \
  > /dev/null
if ! wait "${job_pid}"; then
  cat "${work_dir}/first-run.txt" >&2
  echo "the retention job failed" >&2
  exit 1
fi
cat "${work_dir}/first-run.txt"

docker exec --interactive "${container}" psql \
  --username postgres --dbname infegate --set ON_ERROR_STOP=1 <<'SQL'
DO $$
BEGIN
  IF (SELECT count(*) FROM request_logs) <> 2 THEN
    RAISE EXCEPTION 'expected two metadata rows after retention';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM request_log_payloads WHERE log_id = 'recent') THEN
    RAISE EXCEPTION 'recent payload was removed';
  END IF;
  IF EXISTS (SELECT 1 FROM request_log_payloads WHERE log_id = 'payload-expired') THEN
    RAISE EXCEPTION 'expired payload was retained';
  END IF;
  IF EXISTS (SELECT 1 FROM request_logs WHERE id = 'metadata-expired') THEN
    RAISE EXCEPTION 'expired metadata was retained';
  END IF;
  IF EXISTS (
    SELECT 1 FROM request_logs
    WHERE id = 'payload-expired'
      AND (has_payload OR attributes_json ?| ARRAY['mcp.tool.arguments', 'mcp.tool.result', 'mcp.tool.error'])
  ) THEN
    RAISE EXCEPTION 'expired MCP payload was retained';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM request_logs
    WHERE id = 'payload-expired' AND attributes_json ->> 'route' = 'kept'
  ) THEN
    RAISE EXCEPTION 'non-payload metadata was removed early';
  END IF;
END
$$;
SQL

# Tuple identity changes even for an UPDATE that writes the same values.
# Compare it across runs so repeated payload cleanup must be a physical no-op.
docker exec "${container}" psql --username postgres --dbname infegate \
  --tuples-only --no-align --command='SELECT id, xmin, ctid FROM request_logs ORDER BY id' \
  > "${work_dir}/before-second-run.txt"
docker exec --interactive "${container}" psql \
  --username postgres --dbname infegate --set ON_ERROR_STOP=1 \
  < "${work_dir}/retention.sql" > "${work_dir}/second-run.txt"
cat "${work_dir}/second-run.txt"
docker exec "${container}" psql --username postgres --dbname infegate \
  --tuples-only --no-align --command='SELECT id, xmin, ctid FROM request_logs ORDER BY id' \
  > "${work_dir}/after-second-run.txt"
diff -u "${work_dir}/before-second-run.txt" "${work_dir}/after-second-run.txt"
grep -qx 'UPDATE 0' "${work_dir}/second-run.txt"
