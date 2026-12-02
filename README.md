# eagle-analytics

Product analytics for EPIC. An Azure Functions app (Node 24, Flex Consumption) that:

- takes batched events from eagle-public, eagle-admin, eagle-api and eagle-demi,
- writes them into custom tables in a Log Analytics workspace through a Direct data collection rule,
- answers metric queries for staff dashboards (the admin UI that showed them is retired; a future
  app, EPIC.centre 2, will host it),
- stores saved dashboards in Table Storage.

## Endpoints

Every route is served both under `/analytics` and at the root, because APIM and the nginx proxy mount
the API under the prefix while the Function host serves it at the root.

| Route | Auth | What it takes and answers |
|---|---|---|
| `GET /health` | none | nothing in, `200 {status, env}` out |
| `POST /events` | APIM shared header | `{ "events": [...] }`, at most 50. `202 {accepted, dropped, rejected}`, or `429` past the per-address cap |
| `POST /audit` | APIM shared header, `X-Analytics-Audit`, keyed APIM product | `{ "rows": [...] }`, at most 50. `202 {accepted, rejected}` |
| `POST /query` | APIM shared header, staff bearer token | a builder request. `200 {rows}`, plus `kql` for a sysadmin on `?debug=1` |
| `GET /query/schema` | APIM shared header, staff bearer token | nothing in, `200` with the measures, dimensions and operators the builder may offer |
| `GET /dashboards` | APIM shared header, staff bearer token | nothing in, `200 {dashboards}` — own, plus what others shared |
| `GET /dashboards/:id` | APIM shared header, staff bearer token | nothing in, `200` with the dashboard, or `404` |
| `PUT /dashboards/:id` | APIM shared header, staff bearer token | a dashboard. `201` on create, `200` on update, `403` for somebody else's |
| `DELETE /dashboards/:id` | APIM shared header, staff bearer token | nothing in, `204`, or `403` for somebody else's |

Every route except `/health` needs the gateway header, so the Function host is not callable directly.
`POST /audit` needs a second header on top of it: the `analytics-machine` API in `demi-apim-<env>` must
stamp `X-Analytics-Audit` on what it forwards, which is set on the eagle-demi side.

CORS belongs to APIM. The Function App declares none, and `POST /events` separately refuses a request
whose `Origin` header is set to something outside `ALLOWED_ORIGINS`.

A staff bearer token is a Keycloak token from a client named in `KEYCLOAK_ALLOWED_CLIENTS` carrying
one of the `sysadmin`, `staff` or `demi-admin` realm roles. Authentication is the route table's job
(`src/http/routes.js`); a controller reads the identity off `req.user` and never verifies a second
time.

An event is `{timestamp, eventType, sessionId, sourceApp, userId?, properties?}`. Properties named
`path`, `url`, `referrer`, `project_id`, `document_id` and `duration_ms` become their own columns;
`user_agent`, `screen_width` and `screen_height` become the device columns and are not stored as
sent. Everything else is kept in `Detail`. The caller's address is used to look up country, region
and city, and is then thrown away.

Which address that is takes some care, because APIM is in the way. A browser event travels
`browser -> OpenShift router -> nginx -> demi-apim-<env> -> Functions front end -> here`. The router
appends the visitor to `X-Forwarded-For`, APIM adds nothing to that header but stamps the address it
saw in `X-Client-Ip`, and Azure then appends APIM's own outbound address as the last hop — so the last
hop is Azure's, not the visitor's. When `X-Client-Ip` is one of the addresses in `TRUSTED_PROXY_IPS`
the request came through our cluster and the visitor is the hop before the Azure one. With no such hop
the caller is a server-side producer like eagle-api: it comes out of the same cluster addresses as
every browser behind it, so it is exempt from the per-address cap, which cannot tell them apart.
Everyone else is read as their own caller and capped normally. Nothing further left in
`X-Forwarded-For` is read, because a caller can write what it likes there.

A `POST /query` body names a measure, a bin, a range and optional dimensions and filters. Every one
is a key into `src/query/schema.js`; no column, table or operator name can come out of a request
body, and the time range never reaches the query text at all.

## Run it locally

Needs Node 24 and [Azure Functions Core Tools v4](https://learn.microsoft.com/azure/azure-functions/functions-run-local).
Yarn 4 through Corepack; do not use npm.

```bash
corepack enable
yarn install
cp local.settings.example.json local.settings.json
yarn start          # func start, serves http://localhost:7071
curl http://localhost:7071/health
```

Lint and test:

```bash
yarn check          # yarn lint && yarn test
```

`local.settings.json` is git-ignored. The example exists for `FUNCTIONS_WORKER_RUNTIME`, which
`func start` needs; `ENVIRONMENT=dev` is the default, listed so the value is explicit. With no DCR
endpoint set, ingest logs a warning and drops events.

`/query` and `/dashboards` answer `401` until `KEYCLOAK_URL` is set. After that they need Azure AD
access to Log Analytics and Table storage. `/query` also answers `503` without
`ANALYTICS_WORKSPACE_CUSTOMER_ID`.

## Environment variables

`src/config.js` is the only reader of these, apart from `index.js`, which reads
`APPLICATIONINSIGHTS_CONNECTION_STRING` before anything else is required so the telemetry distro can
instrument what loads after it. Outside `ENVIRONMENT=dev` the
app refuses to start without `APIM_SHARED_HEADER_VALUE`, `AUDIT_SHARED_HEADER_VALUE`,
`KEYCLOAK_ALLOWED_CLIENTS` or `ANALYTICS_WORKSPACE_CUSTOMER_ID`, so a deploy that forgot one fails
instead of serving an open or a permanently-401 API.

| Name | Default | What it does |
|---|---|---|
| `ALLOWED_ORIGINS` | empty | Comma list of origins `POST /events` accepts a browser request from. No `Origin` header means a server-side producer and is allowed; empty refuses every browser origin |
| `ALLOWED_SOURCE_APPS` | the four EPIC apps | Comma list. An event from anything else is refused |
| `ANALYTICS_FLUSH_MS` | `1000` | How long a buffered row waits before it is sent |
| `ANALYTICS_MAX_BATCH` | `100` | Rows per request to the ingestion API |
| `ANALYTICS_MAX_BATCH_BYTES` | `800000` | Byte ceiling per request, under the 1 MB API limit |
| `ANALYTICS_WORKSPACE_CUSTOMER_ID` | empty | Workspace GUID the query API reads. Empty answers `503` |
| `APIM_SHARED_HEADER_NAME` | `X-Analytics-Gateway` | Header APIM stamps on what it forwards |
| `APIM_SHARED_HEADER_VALUE` | empty | Value every route but `/health` requires. Empty skips the check |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | empty | Set by the Function App. Empty means no telemetry |
| `AUDIT_SHARED_HEADER_VALUE` | empty | Value `POST /audit` requires in `X-Analytics-Audit`, on top of the gateway header. Empty skips the check |
| `DEMI_AUDIT_WORKSPACE` | empty | Customer id (GUID) of `demi-audit-<env>`, unioned in for pre-cutover audit rows |
| `EAGLE_LOGS_WORKSPACE` | empty | Customer id (GUID) of the workspace behind `eagle-insights-<env>`, where the error measure reads |
| `ENVIRONMENT` | `dev` | Labels every row and picks per-environment behaviour |
| `EVENTS_DCR_ENDPOINT` | empty | Data collection endpoint for the events and audit tables, from the deployment output `eventsDcrEndpoint`: Azure assigns it when the rule is created, so it cannot be composed from the name. Empty turns ingest off |
| `EVENTS_DCR_IMMUTABLE_ID` | empty | Immutable id of the data collection rule, from the deployment output `eventsDcrImmutableId` |
| `FRONT_DOOR_ID` | empty | Front Door's own id. Only on a match is `X-Azure-SocketIP` trusted over `X-Forwarded-For` |
| `IP_EVENT_CAP` | `600` | Events one client address may send per minute per instance; over that, `POST /events` answers `429` |
| `KEYCLOAK_ALLOWED_CLIENTS` | empty | Comma list of client ids the read API accepts, matched on `aud` and `azp`. Empty admits nobody |
| `KEYCLOAK_REALM` | `eao-epic` | Realm the read API validates staff tokens against |
| `KEYCLOAK_URL` | empty | Keycloak base URL. Empty refuses every staff request |
| `LOG_LEVEL` | `info` | winston level |
| `NODE_ENV` | empty | Set to `production` by the Function App, which picks the JSON log format over the readable one |
| `SESSION_EVENT_CAP` | `2000` | Events one session may contribute per hour per instance; the rest are dropped |
| `STORAGE_ACCOUNT_NAME` | empty | Holds the GeoLite2 database and the saved dashboards. Empty means no location lookup |
| `TRUSTED_PROXY_IPS` | empty | Comma list of the addresses our own proxies call out from, as APIM reports them in `X-Client-Ip`. Decides which requests are read one `X-Forwarded-For` hop further back for the visitor, and which producers are exempt from the per-address cap. Empty trusts nothing |

`ALLOWED_SOURCE_APPS`, `SESSION_EVENT_CAP` and `IP_EVENT_CAP` are readable but unset by the template:
`src/config.js` owns those defaults, and a second copy in the Bicep would drift from it.

Authentication to Azure is managed identity only. There are no keys or secrets in this repo. The two
header values are stored in Key Vault and reach the app as references (see "The estate"); the
remaining secret-shaped setting, `FRONT_DOOR_ID`, is read from the environment by the param files and
never written into one.

## Deploy

Infrastructure and application deploy from separate workflows.

| When | What runs |
|---|---|
| Pull request | `.github/workflows/pr.yaml` — lint and test, the client package, `az bicep build` |
| Pull request that touches `azure/**` | `.github/workflows/infra.yaml` — a what-if on test |
| Push to `main` | `.github/workflows/azure-deploy-staging-api.yaml` — the Function on test; `infra.yaml` deploys the estate to test when `azure/**` changed |
| Release | `.github/workflows/azure-deploy-prod.yaml`, dispatch only, with a tag verified on test |
| Estate release | `.github/workflows/infra.yaml`, dispatch only: a `v*` tag deploys prod, `main` deploys test |

### The estate

`.github/workflows/infra.yaml` deploys `azure/main.bicep`. Every run writes the what-if to the job summary as change types and property paths, never values. A deploy also writes the `eventsDcrEndpoint` and `eventsDcrImmutableId` outputs there, which eagle-demi's audit writer settings need.

To deploy prod, run the workflow on a `v*` tag with the `what-if-only` input set. Read the summary, then run it again on the same tag without the input:

```
gh workflow run infra.yaml -R digitalspace/eagle-analytics --ref v1.2.3 -f what-if-only=true
gh workflow run infra.yaml -R digitalspace/eagle-analytics --ref v1.2.3
```

App settings are written as one whole collection. A deploy therefore removes any setting added by hand on the Function App, on test after every merge that touches `azure/**`.

The workflow logs in as one of two managed identities per environment. The plan identity holds Reader and runs only what-ifs: pull requests and `what-if-only` runs, in GitHub environment `<env>-infra-plan`. The deploy identity runs deploys, in `<env>-infra`.

The management group forbids granting Contributor, so the deploy identity holds custom roles instead:

| Role | Scope | What it allows |
|---|---|---|
| `eagle-analytics infra` | the environment's resource group | Deploy the resource types the templates use. No storage key or SAS actions: the storage account takes no shared key |
| `eagle-analytics infra linked` | `rg-demi-prod`, prod only | Run the nested deployment there, and read the vault, `demi-audit-prod` and `demi-alerts-prod` |
| `eagle-analytics infra role grants` | the resource group, and `demi-kv-prod` in prod | Grant or revoke only the roles the templates name, only to `analytics-identity-<env>` and `demi-identity-<env>` |
| `eagle-analytics subnet join` | the `vnetSubnetId` subnet | Join the Function App to it |

The role grants stay at resource-group scope in the environment's own group, because they land on the storage account, rule and workspace the first deploy creates. The script looks up `analytics-identity-<env>` and stops if it does not exist yet.

`scripts/bootstrap-infra.sh` creates both identities, their roles and their federated credentials, once per environment. Run it with `--dry-run` first to read every write. It ends by listing the GitHub environments, secrets and variables to create.

```
bash scripts/bootstrap-infra.sh --dry-run --env test c4b0a8-test-rg
bash scripts/bootstrap-infra.sh --env prod rg-eagle-public-prod
```

| GitHub environment | Deployment policy |
|---|---|
| `test-infra-plan` | none |
| `test-infra` | `main` only |
| `prod-infra-plan`, `prod-infra` | `v*` tags only, and required reviewers |

Anyone who can push a `v*` tag can start a prod run. The repository therefore needs a tag ruleset on `v*` that lets only release maintainers create, update or delete those tags.

Each of them holds secrets `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `FRONT_DOOR_ID` and `BUDGET_CONTACT_EMAIL`, and variables `AZURE_SUBSCRIPTION_ID` and `AZURE_RESOURCE_GROUP`.

The param files read `FRONT_DOOR_ID` and `BUDGET_CONTACT_EMAIL` with no fallback. A missing secret fails the Bicep build instead of blanking a live app setting. The workflow first runs `scripts/check-infra-inputs.sh`, which refuses a value with whitespace or a literal backslash-n, because the app settings take it verbatim.

Read `FRONT_DOOR_ID` from the environment's Front Door profile. Keep it out of the repo: it decides whether `X-Azure-SocketIP` is trusted, so a caller who knows it can choose its own client address.

```
az afd profile show -g c4b0a8-test-rg -n eagle-edge-test --query frontDoorId -o tsv
az afd profile show -g rg-eagle-public-prod -n eagle-edge-prod --query frontDoorId -o tsv
```

The two header values are not exported and are not deployment parameters. They live in the Key Vault `demi-kv-<env>` (`demi-kv-test` in `c4b0a8-test-rg`, `demi-kv-prod` in `rg-demi-prod`), which eagle-demi owns, under the names `analytics-shared-header` and `analytics-audit-header`. Set each value once by hand from the environment's devbox, the only place that reaches the vault:

```
az keyvault secret set --vault-name demi-kv-<env> --name analytics-shared-header  --value '<value>'
az keyvault secret set --vault-name demi-kv-<env> --name analytics-audit-header   --value '<value>'
```

Set both before the first infra deploy. A reference the app cannot read reaches it as literal text, and the API then refuses to start.

The deploy grants the analytics identity Key Vault Secrets User on that vault. It writes the app settings as versionless `@Microsoft.KeyVault(SecretUri=…)` references, so no value passes through Bicep, a param file or a deployment record. The grant can take up to 10 minutes to apply, so on a first deploy stop and start the Function App if the API refuses to start.

The vault has public network access disabled, and App Service resolves a reference over the app's own outbound path. So the Function App integrates with `snet-demi-func-fc1-<env>`, the `Microsoft.App/environments`-delegated subnet that `demi-api-fc-<env>` already uses. `vnetSubnetId` in the param files names it. It has no default, because without it both header settings resolve to nothing and every guarded route answers 401.

The same two values back the `analytics-shared-header` and `analytics-audit-header` named values on `demi-apim-<env>`. Both sides must read the same value, or APIM's forwarded requests are refused.

The guards also read each secret at run time from `APIM_SHARED_HEADER_SECRET_URI` and `AUDIT_SHARED_HEADER_SECRET_URI`, together with a `<name>-standby` secret beside it. A request passes when its header matches the latest version of either one. The app reads them again every 5 minutes, whether or not requests arrive. Once a read has succeeded, the app setting value is no longer accepted. The app accepts the values from its last two good reads, so that a read between the rotator's two promote writes does not drop the new value. A value stops working within 10 minutes after a new version replaces it in both secrets, as long as the vault answers. Disabling a secret does not retire its value: the read answers 403, which counts as a failed read. If a read fails, the app keeps the values it last read and logs a warning, but stops accepting the older of its two reads 10 minutes after the newer one. If no read has worked since the app started, it accepts the app setting value and tries the vault again every 30 seconds. `WEBSITE_DNS_SERVER` (param `dnsServer`) points at the landing zone resolver so that the vault's private name resolves.

Both values rotate on their own once the eagle-demi secret rotator Function, `demi-secret-rotator-<env>`, is deployed with them in its `rotationTargets`. Until then, and for break-glass use after that, rotate by hand. O is the old value and N the new one.

1. Set `<name>-standby` to N. The app accepts O and N.
2. After at least 30 minutes, set `<name>-standby` to O, then set `<name>` to N. Between the two writes both secrets hold O, so the app accepts O (and N once the second write lands). APIM then starts stamping N.
3. After at least 6 hours, which covers APIM's 4 hour named value refresh, set `<name>-standby` to N. The app now accepts only N.

No restart is needed.

The template does not grant the analytics identity read on `demi-audit-<env>` when that workspace is in another group. In production it lives in `rg-demi-prod`. Grant Log Analytics Reader on it to the analytics identity by hand, once:

```
az role assignment create --role "Log Analytics Reader" \
  --assignee-object-id "$(az identity show -g rg-eagle-public-prod -n analytics-identity-prod --query principalId -o tsv)" \
  --assignee-principal-type ServicePrincipal \
  --scope "$(az monitor log-analytics workspace show -g rg-demi-prod -n demi-audit-prod --query id -o tsv)"
```

Until then the audit viewer's union over the pre-cutover `DemiAudit_CL` rows returns 403.

### The application

CI authenticates as the user-assigned managed identity `analytics-cicd-<env>` through a federated credential, with no client secret anywhere.

| | |
|---|---|
| Federated credential | issuer `https://token.actions.githubusercontent.com`, subject `repo:digitalspace@59700526/eagle-analytics@1358723792:environment:<env>`, audience `api://AzureADTokenExchange` |
| RBAC | Website Contributor on `analytics-api-fc-<env>` **individually**, plus Storage Blob Data Contributor and Storage Account Contributor on the Function's storage account. Nothing at resource-group scope |
| Config | Secrets `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `MAXMIND_LICENSE_KEY`; variables `AZURE_SUBSCRIPTION_ID`, `AZURE_RESOURCE_GROUP`, `AZURE_STORAGE_ACCOUNT`. All on the GitHub environment, nothing at repository scope |

The template does not know the CI identity, so it cannot make those assignments. Grant them by hand after the first infra deploy to that environment, once the app and the account exist.

A Bicep-only change triggers no app deploy. Publish the first build by hand; every later push to `main` that touches the application publishes onto the settings the infra deploy wrote:

```
gh workflow run azure-deploy-staging-api.yaml -R digitalspace/eagle-analytics --ref main
```

Declaring `environment:` in a workflow changes the OIDC subject claim to `repo:digitalspace@59700526/eagle-analytics@1358723792:environment:<env>`, org and repo ids included. The subject is the whole contract: rename the environment and Azure Login fails with `AADSTS700213`. Create the credential for the new subject before renaming, prove a deploy green, and only then remove the old one.

`.github/workflows/refresh-geoip.yaml` authenticates as the same identity and uploads to the `geoip` container on that storage account, so the same two storage roles cover it. It needs `MAXMIND_LICENSE_KEY` and `AZURE_STORAGE_ACCOUNT` on the environment. The account is named rather than looked up by resource group, because the identity holds nothing at that scope and the name carries a uniqueString suffix.

The template grants the DEMI identity two things on this estate. One is publish on the analytics DCR, so eagle-demi writes audit rows into the same pipeline. The other is Log Analytics Reader on `analytics-logs-<env>`, so its `GET /admin/audit` can read the half of the union that lives here.
