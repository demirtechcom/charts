# Infegate

This chart installs Infegate as one product with two independent workloads:
`infegate-api` runs the pinned agentgateway runtime and `infegate-ui` serves the
branded static interface. Both use an external PostgreSQL database. The chart
does not install PostgreSQL, a database operator, an OIDC provider, certificates, or
an Ingress or Gateway API controller, or Gateway API CRDs.

## Install

Chart 2.6.3 packages Infegate 1.2.1. Prepare separate Secrets for the database
URL and runtime provider credentials. Native OIDC also needs its own Secret.
Choose the authentication mode and audit behavior explicitly:

```yaml
publicUrl: https://ai.customer.example

api:
  database:
    existingSecret: infegate-db-app
  oidc:
    issuer: https://id.customer.example/realms/infegate
    clientId: infegate
    existingSecret: infegate-oidc
    authorizationRule: 'jwt.email.endsWith("@customer.example")'
  runtime:
    existingSecret: infegate-runtime
  audit:
    capturePayloads: false
  mcp:
    enabled: true
    jwksUrl: https://id.customer.example/realms/infegate/protocol/openid-connect/certs
    audiences:
      - infegate
    authorizationRule: '"infegate-mcp-users" in jwt.groups'

ingress:
  enabled: true
  className: nginx
  tls:
    existingSecret: infegate-tls
```

```sh
helm install infegate oci://ghcr.io/demirtechcom/charts/infegate \
  --version 2.6.3 --namespace infegate --create-namespace -f values.yaml
```

## Native OIDC

The API workload uses agentgateway's native OIDC Authorization Code flow. The
OIDC Secret must contain `client-secret` and a `cookie-secret` holding 32 random
bytes encoded as 64 hexadecimal characters. Register
`https://ai.customer.example/oauth/callback` with the identity provider.

Authentication alone does not grant administration access. Every install must
provide `api.oidc.authorizationRule`, a fail-closed CEL allow expression. `/ui`,
`/api`, and `/cel` share the same origin and encrypted session cookie.

## External JWT

Set `api.management.authenticationMode: externalJwt` when an edge proxy owns
the login flow. Infegate then validates the token again at the origin, including
its signature, issuer, audience, and required expiry claim. OIDC credentials
and `/oauth/callback` are omitted in this mode.

Configure the issuer, audience, JWKS endpoint, and header used by the upstream
identity-aware proxy:

```yaml
api:
  management:
    authenticationMode: externalJwt
    externalJwt:
      issuer: https://identity-proxy.customer.example
      audiences:
        - "$INFEGATE_ADMIN_AUDIENCE"
      jwksUrl: https://identity-proxy.customer.example/.well-known/jwks.json
      headerName: X-Forwarded-Jwt
      authorizationRule: 'jwt.email != ""'
```

Put audience values in the runtime Secret and reference their environment
variables as shown. This keeps deployment-specific identifiers out of
the values file and avoids repeating the administrator email list at the
origin.

## Virtual API keys

The `/v1` API always uses strict Bearer virtual API key authentication. Keys are
created in the UI and stored in PostgreSQL through hybrid configuration storage.
Use key metadata such as `name`, `owner`, and `team` to attribute audit and cost
records. API OAuth and JWT authentication are not enabled in 1.0.x.

## Claude Code

The default Claude Code integration uses a configured Anthropic provider and an
Infegate virtual key. The real provider credential remains in the runtime
Secret:

```sh
export ANTHROPIC_BASE_URL=https://ai.customer.example
export ANTHROPIC_AUTH_TOKEN=<infegate-virtual-key>
claude
```

## Subscription passthrough

The optional Claude subscription route is fixed to
`/subscriptions/claude/*` and `api.anthropic.com`. It cannot be pointed at an
arbitrary host. The user's subscription credential remains in `Authorization`;
Infegate authentication uses `x-infegate-key` and removes that header before
forwarding. Subscription requests use the same PostgreSQL audit log and
management UI as `/v1` requests. `api.audit.capturePayloads: false` stores only
metadata, usage, timing, and cost; `true` also stores prompts and completions.

Store only `sha256:<hex>` hashes in the runtime Secret and reference their
environment variable names:

```yaml
api:
  subscriptionPassthrough:
    providers:
      claude:
        enabled: true
        accessKeys:
          - keyHashEnvVar: CLAUDE_TEAM_A_KEY_HASH
            metadata:
              name: team-a
              owner: platform-team
```

Two limits apply to the route. `maxRequestBytes` caps the request body and
defaults to 33554432, which is Anthropic's own cap on the Messages API. It
cannot be raised past that, because a larger body cannot succeed upstream, and
it is set explicitly because agentgateway's own ceiling is 2 MiB. A client that
resends a growing conversation, as Claude Code does on every turn, crosses that
ceiling mid-session and is answered 413 from then on. The body is held in
memory while it is priced and audited, so `api.resources.limits.memory` bounds
how many large requests a replica can carry at once.

`rateLimit` is a token bucket held per replica, not per installation, and
`requestsPerInterval` fills it once per `interval` rather than continuously. A
drained bucket therefore stays empty for the rest of the interval, so a long
interval decides how long a throttled client waits. The default of 100 per
minute stays far above an interactive client's rate while keeping a leaked key
from spending the subscription quickly.

When Claude passthrough is disabled, port 3001 and its Ingress route are not
rendered. Claude is the only supported subscription provider in 1.0.x.

## Rollouts and in-flight requests

agentgateway drains on SIGTERM: it tells clients to go away through GOAWAY and
`connection: close`, then keeps serving what is already open. How long it keeps
serving comes from its environment, and with nothing there it assumes five
seconds. A streamed completion usually outlives that, so the client sees the
answer stop mid-sentence and reports a lost connection rather than a restart.

Kubernetes does not expose `terminationGracePeriodSeconds` to the container, so
`api.connectionDrain` passes the budget in. `minSeconds` is how long the pod
keeps accepting new connections after the signal, which covers the gap before
its endpoint is removed everywhere. `maxSeconds` is how long it then waits for
what is still in flight. Their sum must stay below
`api.terminationGracePeriodSeconds`, and the chart refuses to render otherwise,
because SIGKILL would drop exactly the connections the drain exists to protect.

A generation longer than `maxSeconds` is still cut. Raise both that and the
grace period together if your completions run longer than the default 50s.

## Credits integration

`api.credits` connects `/v1` to an external credits service. Before a call, the
gateway asks the service whether the tenant may spend, over the Envoy
`ext_authz` v3 gRPC API. After the call, it sends one usage record per request
as an OTLP log record. The integration is off by default, and with it off the
rendered configuration is unchanged. Subscription passthrough on port 3001 is
never checked or metered.

```yaml
api:
  credits:
    enabled: true
    authz:
      address: credits.billing.svc:9001
    usageLog:
      otlp:
        endpoint: otel-collector.observability.svc:4317
```

Each request is charged to a tenant. By default the tenant comes from the API
key's `tenant` metadata (`tenant.keyField`). A key whose `trustedService`
metadata (`tenant.trustedKeyField`) is `true`, such as a backend that serves
many tenants through one key, may name the tenant per request in the
`x-tenant-id` header (`tenant.header`). The header must carry exactly one value;
a repeated header falls back to the key's own tenant. Any other key's header is
ignored, so a caller cannot charge someone else by sending it. The header is
removed before the request reaches the provider. A request without a tenant, or
without a model such as `GET /v1/models`, gets no check and no usage record, so
a tenant out of credits can still list models. Anyone who can create API keys in the management interface can
create a trusted key, so grant that access as you would billing access.

The gateway generates a UUID for every `/v1` request and writes it to
`x-request-id` (`requestId.header`), overwriting any value the client sent. The
same id goes into the check, the usage record, and the PostgreSQL request log,
so the credits service can match all three. The check carries only that header,
never `Authorization`. Its gRPC metadata entry `infegate.credits` holds
`requestId`, `tenant`, and the requested `model`, and its context carries
`integration: credits`.

To refuse a call, the credits service must return a `CheckResponse` with a
non-OK status and `denied_response.status` set to 402; without the status the
client sees 403. A gRPC error such as `RESOURCE_EXHAUSTED` is not a denial. The
gateway treats it as a failed check, and under the default
`authz.failureMode: allow` the call goes through.

`failureMode: allow` keeps `/v1` working when the credits service is
unreachable, slower than `authz.timeout` (250ms by default), or returns an
error. The usage record is still written, so the call is charged afterwards
rather than refused. `deny` refuses calls instead, which makes a credits
outage a `/v1` outage.

Usage records go to the OTLP receiver at `usageLog.otlp.endpoint` and carry
`infegate.billing.*` attributes: request id, tenant, a SHA-256 key id, model,
uncached input, cached input, cache-write and output tokens, `cost_usd` from
the gateway's own pricing, `cost_status` (`unpriced` when the model has no
price), HTTP status, streaming, finish reasons, and end time. The gateway
batches records in memory, so a crash loses the unsent batch. The request id
and tenant are also written to the PostgreSQL request log as
`infegate.billing.request_id` and `infegate.billing.tenant`, which is the
durable source to reconcile from.

`rateLimit` is an optional token bucket per tenant; untenanted requests get a
bucket per API key so they do not share one. Like the subscription limit, it is
held per replica, so the effective limit grows with the replica count. The
bundled agentgateway v1.8.1 has no concurrency limit, so a cap on concurrent
requests per tenant is not available; this rate limit is the stopgap.

## PostgreSQL

PostgreSQL is mandatory and is not bundled. Provide its connection URI in the
Secret key selected by `api.database.key`, which defaults to `uri`. The database
URL is injected as `INFEGATE_DATABASE_URL` and the ConfigMap
contains only `$INFEGATE_DATABASE_URL`, so `/api/config` cannot expose the
credential. Both API replicas share hybrid configuration, logs, costs, and
virtual keys through this database.

Size PostgreSQL for the API connection ceiling before raising autoscaling
limits. The upper bound is `api.autoscaling.maxReplicas` multiplied by
`api.database.maxConnections`, which is 150 connections with chart defaults.
Reserve additional capacity for operators, migrations, retention, and other
database clients.

Set `api.audit.capturePayloads: false` to retain metadata, usage, timing, and
cost without prompts or completions. Set it to `true` only when full content
retention is approved.

Set `api.audit.captureMcpPayloads: true` to record MCP tool arguments, results,
and errors. The default sensitive-header list redacts authorization headers,
cookies, Infegate keys, and common provider API-key headers
from trace and debug output.

Set `api.audit.session.enabled: true` to record which session a request belongs
to. Each request is stamped with the value of `api.audit.session.header`, which
defaults to `x-infegate-session`, and log search can then filter an entire
session by that attribute. The client chooses the value and holds it for the life
of a session; a request without the header is stamped with nothing.

The stored value is the authenticated consumer joined to the header, so two
clients that happen to choose the same id can never be read as one session. The
header itself is client-controlled input: bound its length and character set at
the edge before turning this on, and prefer an opaque id over anything that
carries customer data.

Set `api.audit.costDetail.enabled: true` to record how a request was priced. The
gateway keeps only the total on the record; the applied per-1M rates and the
per-component amounts go to traces. This records both on the request itself, so
the console can show which rates were charged and can tell an unpriced request
apart from a free one.

Rates are catalog data, not customer data, and no token content is involved.

The optional retention CronJob deletes LLM and MCP payloads before deleting
their metadata:

```yaml
api:
  audit:
    retention:
      enabled: true
      schedule: "17 3 * * *"
      payloadDays: 30
      metadataDays: 365
```

Retention only changes the online database. Backups can preserve deleted rows
until their own retention window expires.

The retention container runs as PostgreSQL's standard UID and GID 70 by
default. Override `api.audit.retention.podSecurityContext.runAsUser` and
`runAsGroup` when the selected image uses different numeric IDs.

The job connects with the standard libpq variables `PGHOST`, `PGPORT`,
`PGDATABASE`, `PGUSER`, and `PGPASSWORD`, each read from its own Secret key, and
runs `psql` directly with no connection arguments, so no credential appears in
the process arguments. The defaults match the keys of a CloudNativePG
`<cluster>-app` Secret, which is usually the Secret already named by
`api.database.existingSecret`:

```yaml
api:
  audit:
    retention:
      database:
        existingSecret: ""   # empty uses api.database.existingSecret
        keys:
          host: host
          port: port
          dbname: dbname     # a plain database name, not a URI
          user: user
          password: password
        sslMode: ""          # PGSSLMODE; empty keeps the libpq default, prefer
```

The job does not read the URI in `api.database.key`. libpq parses a URI only as
a `psql` argument or after a shell splits it, and both would put the password
in a process command line or in fragile parsing code. If the database Secret
holds only a URI, add the five keys to it, or create a separate Secret with
them and set `api.audit.retention.database.existingSecret`. A Secret missing
one of the keys keeps the retention pod in `CreateContainerConfigError`, so the
problem shows on the first scheduled run instead of as a silent no-op. Set
`sslMode` to `verify-full` when the database certificate is verifiable from
the pod; a URI's `sslmode` query parameter is not carried over.

## Metrics

Prometheus metrics are enabled by default on the API Service's named `metrics`
port at `15020`. Set `api.metrics.enabled: false` to render `statsAddr: off` and
remove the metrics ports from the Deployment and Service. The metric names and
labels follow the bundled agentgateway version. Scrapers should drop sensitive
or unbounded labels such as user, email, API key, and request ID.

`api.metrics.fields` adds custom labels, rendered as agentgateway's
`config.metrics.fields.add`. Each key is a Prometheus label name and each value
is a CEL expression evaluated per request. The labels appear on the request
metrics such as `agentgateway_requests_total` and on the gen_ai token and cost
metrics. A string result becomes the label value; an error, `null`, or a
non-string result records `unknown`. Every distinct value is a new time series,
so use only expressions with a bounded result, such as an API key's metadata,
and never a raw caller-supplied header:

```yaml
api:
  metrics:
    fields:
      caller: 'default(apiKey.name, "")'
```

The map is empty by default, and the chart then renders no `metrics` block.

## MCP

Set `api.mcp.enabled: true` to enable PostgreSQL-backed MCP configuration in
hybrid mode. The chart renders an empty target catalog so MCP servers remain
managed through Infegate instead of an unrestricted raw gateway configuration.
MCP listens on the dedicated internal port 3002 and is published at `/mcp` when
Ingress or Gateway API routing is enabled. The default `nativeOAuth` mode uses
the OIDC issuer and publishes the MCP discovery routes. The `externalJwt` mode
expects an upstream OAuth service, reads its
signed assertion from the configured header, and does not expose Infegate's
native discovery routes. Both modes verify the configured JWKS and audience and
require an explicit `api.mcp.authorizationRule`.

## Autoscaling and pod placement

API and UI HorizontalPodAutoscalers are enabled by default with three minimum and
30 maximum replicas. Both use a 70 percent CPU utilization target and require
Kubernetes resource metrics, normally provided by Metrics Server. Configure
CPU, memory, and HPA scaling behavior independently under `api.autoscaling` and
`ui.autoscaling`. The default policy scales up immediately by up to 100 percent
or four pods per minute and stabilizes scale-down for five minutes.

Set `autoscaling.enabled: false` to let another controller or an operator manage
replica counts. The Deployments do not render `spec.replicas` in either mode, so
GitOps reconciliation does not overwrite the active scaler.

Each workload spreads its replicas across zones and nodes by default and exposes
`nodeSelector`, `affinity`, `tolerations`, and `topologySpreadConstraints` for
additional placement rules. Disable the generated constraints with
`defaultTopologySpread.enabled: false`. A PodDisruptionBudget permits one
unavailable replica, while rolling updates permit one surge pod and no
unavailable pods. `podSecurityContext` and
`containerSecurityContext` are also configurable independently for API and UI.
Their defaults require a non-root process, the runtime-default seccomp profile,
no privilege escalation, a read-only root filesystem, and no Linux
capabilities.

Startup, readiness, and liveness probes are configured separately. API
liveness checks only the local listener so a database outage does not restart
every replica. Both workloads use a 60 second termination grace period. Resource
defaults include memory and ephemeral-storage limits; CPU limits are omitted to
avoid throttling latency-sensitive requests. The chart supports Kubernetes
1.30 and newer.

Each probe has a `type` discriminator: `httpGet`, `tcpSocket`, `exec`, or
`grpc`. The chart renders only the selected handler, so changing a probe type
does not combine the new handler with defaults left behind by Helm value
merging. Deployment strategy behaves the same way: setting `strategy.type` to
`Recreate` omits the default `rollingUpdate` block.

## Image digest pinning

Source `values.yaml` uses 1.2.1 tags. The published OCI chart is packaged with
the immutable UI and gateway digests produced by the Infegate release. Private
or offline installations may override each repository while retaining its
digest.

## Ingress routing

Built-in Ingress is disabled by default. When enabled, its single hostname is
derived from the required HTTPS `publicUrl` and an existing TLS Secret is
mandatory.

| Path | Service | Port |
| --- | --- | ---: |
| `/` | UI | 80 |
| `/v1` | API | 3000 |
| `/mcp` when enabled | API | 3002 |
| `/.well-known/oauth-protected-resource/mcp` with native MCP OAuth | API | 3002 |
| `/.well-known/oauth-authorization-server/mcp` with native MCP OAuth | API | 3002 |
| `/ui`, `/api`, `/cel` | API | 4000 |
| `/oauth/callback` with native management OIDC | API | 4000 |
| `/subscriptions/claude` when enabled | API | 3001 |

The exact root path serves the public Infegate landing page. The UI Service
remains cluster-internal, unknown root paths return 404, and the management UI
continues through the OIDC-protected API listener.

## Gateway API routing

Gateway API routing is disabled by default and cannot be enabled together with
Ingress. The HTTPRoute uses the same hostname and paths listed above. It uses
`Exact` matching for `/` and the two MCP discovery paths, and `PathPrefix` for
all other paths.

To create a Gateway with an HTTPS listener, provide the GatewayClass and an
existing TLS Secret:

```yaml
gateway:
  enabled: true
  create: true
  gatewayClassName: envoy-gateway
  tls:
    existingSecret: infegate-tls
```

To attach only the HTTPRoute to an existing Gateway, set `create: false` and
provide its name. The namespace and listener section name are optional:

```yaml
gateway:
  enabled: true
  create: false
  parentRef:
    name: shared-gateway
    namespace: gateway-system
    sectionName: https
```

The cluster must already have the Gateway API CRDs and a controller. See the
[Gateway API HTTP routing guide](https://gateway-api.sigs.k8s.io/guides/user-guides/http-routing/)
and [TLS configuration guide](https://gateway-api.sigs.k8s.io/guides/user-guides/tls/)
for the resources and listener model used by the chart.

## Upgrade

Chart 2.6.4 adds the optional `api.metrics.fields` map of custom metric labels
(see Metrics). It is empty by default, so an upgrade from 2.6.3 that does not set
it renders the same gateway configuration. Infegate and the gateway are
unchanged from 2.6.3.

Chart 2.6.3 keeps the database password out of the retention job's process
arguments. Chart 2.6.2 passed the whole database URI to `psql --dbname`; the job
now reads separate `host`, `port`, `dbname`, `user`, and `password` keys from
the database Secret, as described under PostgreSQL. A CloudNativePG
`<cluster>-app` Secret already has them. With a Secret that holds only a URI,
add those keys or point `api.audit.retention.database.existingSecret` at a
Secret that has them before upgrading with retention enabled. The API still
reads the URI from `api.database.key`, and Infegate and the gateway are
unchanged from 2.6.2.

Chart 2.6.2 fixes the retention CronJob. Earlier charts ran `psql` with the
database URI only in `PGDATABASE`, which libpq does not parse as a URI, so every
run tried a local socket and failed without deleting anything. Installations
that enabled `api.audit.retention` should check that the first run after the
upgrade succeeds. Infegate and the gateway are unchanged from 2.6.1.

Chart 2.6.1 ships Infegate 1.2.1, a UI fix that counts agentgateway guardrail
results as PII inspection. The gateway runtime and the chart templates are
unchanged from 2.6.0, so the upgrade needs no database or values change.

Chart 2.6.0 adds the optional `api.credits` integration. It is off by default,
and an upgrade from 2.5.0 that does not enable it renders the same gateway
configuration.

Chart 2.5.0 ships Infegate 1.2.0 on agentgateway v1.8.1. Back up the PostgreSQL
database first: on startup the gateway migrates `request_logs` to schema
version 3, and a 1.1.0 gateway refuses to start on the migrated database
(`VersionMissing(2)`), so rolling back means restoring the backup. Review the
provider changes in the Infegate 1.2.0 release notes before upgrading: a
`baseUrl` without a path is now the full base path, and OpenAI-compatible
providers other than OpenAI should use the `custom` provider. Add a
`SESSION_KEY` (for example `openssl rand -hex 32`) to the Secret named by
`api.runtime.existingSecret` so that every replica encrypts MCP sessions with
the same key. The chart now reads the request-log `user` and `group`
attributes from the API key's `owner` and `team` metadata; earlier charts
looked them up under `apiKey.metadata`, where agentgateway does not expose
them, so those columns were empty.

Chart 2.0.0 removes `api.replicaCount` and `ui.replicaCount`. Remove those keys
from existing values and configure each workload under `autoscaling`. Rename
`api.audit.retention.securityContext` to `podSecurityContext` and move
container-only settings such as `allowPrivilegeEscalation`, capabilities, and
`readOnlyRootFilesystem` to `containerSecurityContext`.

During an upgrade from 1.x, Helm removes the old Deployment replica field before
the new HPA reconciles its minimum. This can briefly reduce a workload to one
replica. Perform the upgrade during a controlled window and verify both HPAs
have reached `minReplicas` before ending the window. Native
OIDC remains the default, so no authentication migration is required. New
installations require a clean namespace and PostgreSQL database. Render and
inspect the target chart and its two image digests before upgrading.

## Rollback

Rollback the chart and both recorded image digests together. Database schema
compatibility must be checked against the target release before rollback. A
Helm rollback does not modify PostgreSQL, OIDC, DNS, TLS, or runtime Secrets.
