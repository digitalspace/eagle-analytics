#!/usr/bin/env bash
set -euo pipefail

# One-time, by hand: the plan and deploy identities .github/workflows/infra.yaml logs in as. The
# c4b0a8 management group blocks assigning Contributor and RBAC Administrator, so the roles are custom.
usage() {
  cat <<'EOF'
Usage: scripts/bootstrap-infra.sh [--dry-run] --env test|prod <resource-group>
  --dry-run       print every Azure write instead of running it; makes no Azure call
  --env           environment; the identities trust GitHub environments <env>-infra-plan and
                  <env>-infra, and the subnet and linked groups come from azure/main.<env>.bicepparam
  resource-group  resource group of that environment (test c4b0a8-test-rg, prod rg-eagle-public-prod)
EOF
}

DRY_RUN=0
ENVIRONMENT=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --env) ENVIRONMENT="${2:-}"; shift "$(( $# > 1 ? 2 : 1 ))" ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
case "$ENVIRONMENT" in test|prod) ;; *) usage >&2; exit 2 ;; esac
if [ "$#" -ne 1 ]; then usage >&2; exit 2; fi
RESOURCE_GROUP="$1"

REPO='digitalspace/eagle-analytics'
# The digitalspace org's OIDC subject template carries org and repo ids; repo:org/name fails with
# AADSTS700213. Read the real claim off a failed azure/login step before changing it.
SUBJECT_PREFIX='repo:digitalspace@59700526/eagle-analytics@1358723792'
PLAN_IDENTITY="eagle-analytics-infra-plan-${ENVIRONMENT}"
INFRA_IDENTITY="eagle-analytics-infra-${ENVIRONMENT}"
PLAN_ENV="${ENVIRONMENT}-infra-plan"
INFRA_ENV="${ENVIRONMENT}-infra"
READER='acdd72a7-3385-48ef-bd42-f606fba81ae7'
LOCATION='canadacentral'
AZURE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../azure" && pwd)"

# Every role the templates grant. The deploy identity may grant or revoke only these.
mapfile -t GRANTABLE < <(grep -rhoE "RoleId = '[0-9a-f-]{36}'" "$AZURE_DIR" | grep -oE '[0-9a-f-]{36}' | sort -u)
[ "${#GRANTABLE[@]}" -gt 0 ] || { echo "no roleDefinitionId GUIDs found under ${AZURE_DIR}" >&2; exit 1; }
GUIDS="$(IFS=,; echo "${GRANTABLE[*]}")"
GUIDS="{${GUIDS//,/, }}"
CONDITION="((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals ${GUIDS})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals ${GUIDS}))"

# The subnet the Function App joins, and the other groups main.bicep reads or writes in (the vault,
# demi-audit and the alert action group sit in rg-demi-prod in prod). Dummy inputs only let it compile.
PARAMS_JSON=$(FRONT_DOOR_ID=bootstrap BUDGET_CONTACT_EMAIL=bootstrap \
  az bicep build-params --file "${AZURE_DIR}/main.${ENVIRONMENT}.bicepparam" --stdout)
read -r SUBSCRIPTION SUBNET OTHER_GROUPS < <(python3 -c '
import json, sys
p = {k: v.get("value") for k, v in json.loads(json.loads(sys.argv[1])["parametersJson"])["parameters"].items()}
subnet = p["vnetSubnetId"]
sub = subnet.split("/")[2]
ids = [p[k] for k in ("eagleLogsWorkspaceId", "demiAuditWorkspaceId", "alertActionGroupId") if p.get(k)]
if any(i.split("/")[2] != sub for i in ids):
    sys.exit("a linked resource is in another subscription than the subnet; this script covers one")
groups = {i.split("/")[4] for i in ids} | ({p["keyVaultResourceGroup"]} if p.get("keyVaultResourceGroup") else set())
other = sorted(g for g in groups if g.lower() != sys.argv[2].lower())
print(sub, subnet, ",".join(other) or "-")' "$PARAMS_JSON" "$RESOURCE_GROUP")
case "$SUBNET" in /subscriptions/*/subnets/*) ;; *) echo "vnetSubnetId is not a subnet id: ${SUBNET}" >&2; exit 1 ;; esac
RG_ID="/subscriptions/${SUBSCRIPTION}/resourceGroups/${RESOURCE_GROUP}"
NETWORK_RG_ID=$(cut -d/ -f1-5 <<<"$SUBNET")
OTHER_RG_IDS=()
if [ "$OTHER_GROUPS" != - ]; then
  IFS=, read -ra names <<<"$OTHER_GROUPS"
  for name in "${names[@]}"; do OTHER_RG_IDS+=("/subscriptions/${SUBSCRIPTION}/resourceGroups/${name}"); done
fi

run() {
  if [ "$DRY_RUN" = 1 ]; then printf '+'; printf ' %q' "$@"; echo; else "$@"; fi
}

uuid5() {
  python3 -c 'import sys,uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,sys.argv[1]))' "$1"
}

# identity <name> <github-environment>: creates both and sets PRINCIPAL_ID and CLIENT_ID.
identity() {
  local name=$1 env=$2
  echo "identity ${name} in ${RESOURCE_GROUP}, trusting environment ${env}"
  run az identity create --subscription "$SUBSCRIPTION" -g "$RESOURCE_GROUP" -n "$name" -l "$LOCATION" -o none
  run az identity federated-credential create --subscription "$SUBSCRIPTION" -g "$RESOURCE_GROUP" \
    --identity-name "$name" -n "github-${env}" \
    --issuer 'https://token.actions.githubusercontent.com' \
    --subject "${SUBJECT_PREFIX}:environment:${env}" --audiences 'api://AzureADTokenExchange' -o none
  if [ "$DRY_RUN" = 1 ]; then
    PRINCIPAL_ID="<${name} principal-id>" CLIENT_ID="<${name} client-id>"
  else
    read -r PRINCIPAL_ID CLIENT_ID < <(az identity show --subscription "$SUBSCRIPTION" -g "$RESOURCE_GROUP" \
      -n "$name" --query '[principalId, clientId]' -o tsv | paste -sd ' ')
  fi
}

# assign <scope-id> <role-guid> <principal-id> [condition]. ARM directly: `az role assignment create`
# calls Graph, which needs a separate consent scope.
assign() {
  local scope=$1 role=$2 principal=$3 condition=${4:-} body url out i
  body=$(python3 -c '
import json, sys
role, principal, condition = sys.argv[1:]
props = {"roleDefinitionId": role, "principalId": principal, "principalType": "ServicePrincipal"}
if condition:
    props |= {"condition": condition, "conditionVersion": "2.0"}
print(json.dumps({"properties": props}))' \
    "/subscriptions/${SUBSCRIPTION}/providers/Microsoft.Authorization/roleDefinitions/${role}" "$principal" "$condition")
  url="https://management.azure.com${scope}/providers/Microsoft.Authorization/roleAssignments/$(uuid5 "${scope}/${principal}/${role}")?api-version=2022-04-01"
  if [ "$DRY_RUN" = 1 ]; then
    run az rest --method put -o none --url "$url" --body "$body"
    return
  fi
  # A new identity or role takes a minute to become visible to ARM; retry.
  for i in 1 2 3 4 5 6; do
    out=$(az rest --method put -o none --url "$url" --body "$body" 2>&1) && return
    grep -q RoleAssignmentExists <<<"$out" && { echo "  already assigned"; return; }
    [ "$i" = 6 ] && { echo "role assignment failed after retries: $out" >&2; exit 1; }
    sleep 15
  done
}

# custom_role <key> <name> <description> <scope> <action>...: sets ROLE_GUID; a fixed id updates on rerun.
# Role names are unique across the tenant, so each carries its scope's resource group.
custom_role() {
  local key=$1 name=$2 description=$3 scope=$4 body
  shift 4
  ROLE_GUID=$(uuid5 "${scope}/${key}")
  body=$(python3 -c '
import json, sys
name, description, scope, *actions = sys.argv[1:]
print(json.dumps({"properties": {"roleName": name, "type": "CustomRole", "description": description,
    "permissions": [{"actions": actions, "notActions": []}], "assignableScopes": [scope]}}))' \
    "$name" "$description" "$scope" "$@")
  run az rest --method put -o none --body "$body" \
    --url "https://management.azure.com${scope}/providers/Microsoft.Authorization/roleDefinitions/${ROLE_GUID}?api-version=2022-04-01"
}

ROLE_ASSIGNMENTS=(
  'Microsoft.Authorization/roleAssignments/read'
  'Microsoft.Authorization/roleAssignments/write'
  'Microsoft.Authorization/roleAssignments/delete'
)

echo "grantable roles: ${GUIDS}"

echo "[1/4] plan identity: Reader and a what-if role on ${RESOURCE_GROUP}"
identity "$PLAN_IDENTITY" "$PLAN_ENV"
PLAN_CLIENT_ID=$CLIENT_ID
PLAN_PRINCIPAL_ID=$PRINCIPAL_ID
assign "$RG_ID" "$READER" "$PLAN_PRINCIPAL_ID"
# what-if with --validation-level ProviderNoRbac checks read access on each resource, so Reader plus
# the deployments actions is enough; a real deploy still needs write on every resource.
custom_role eagle-analytics-infra-whatif "eagle-analytics infra what-if (${RESOURCE_GROUP})" \
  'Run a what-if of azure/main.bicep. Cannot change a resource.' "$RG_ID" 'Microsoft.Resources/deployments/*'
assign "$RG_ID" "$ROLE_GUID" "$PLAN_PRINCIPAL_ID"
for other in "${OTHER_RG_IDS[@]}"; do
  echo "  Reader on ${other##*/}"
  assign "$other" "$READER" "$PLAN_PRINCIPAL_ID"
done

echo "[2/4] deploy identity: deploy role on ${RESOURCE_GROUP}, role grants limited to the list above"
identity "$INFRA_IDENTITY" "$INFRA_ENV"
INFRA_CLIENT_ID=$CLIENT_ID
INFRA_PRINCIPAL_ID=$PRINCIPAL_ID
# One provider per resource type azure/**/*.bicep deploys. No ManagedIdentity wildcard:
# federatedIdentityCredentials/write on the group's other CI identities would escape this role.
custom_role eagle-analytics-infra "eagle-analytics infra (${RESOURCE_GROUP})" \
  'Deploy azure/main.bicep from GitHub Actions.' "$RG_ID" \
  'Microsoft.Resources/deployments/*' \
  'Microsoft.Resources/subscriptions/resourceGroups/read' \
  'Microsoft.Web/*' \
  'Microsoft.Storage/*' \
  'Microsoft.Insights/*' \
  'Microsoft.OperationalInsights/*' \
  'Microsoft.Consumption/budgets/*' \
  'Microsoft.Security/defenderForStorageSettings/*' \
  'Microsoft.KeyVault/vaults/read' \
  'Microsoft.ManagedIdentity/userAssignedIdentities/read' \
  'Microsoft.ManagedIdentity/userAssignedIdentities/write' \
  'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action' \
  "${ROLE_ASSIGNMENTS[@]}"
assign "$RG_ID" "$ROLE_GUID" "$INFRA_PRINCIPAL_ID" "$CONDITION"

echo "[3/4] deploy identity: linked resource groups"
[ "${#OTHER_RG_IDS[@]}" -gt 0 ] || echo "  none: every linked resource is in ${RESOURCE_GROUP}"
# The vault grant deploys as a module into the vault's group; demi-audit and the action group are read.
for other in "${OTHER_RG_IDS[@]}"; do
  echo "  deploy role on ${other##*/}"
  custom_role eagle-analytics-infra-linked "eagle-analytics infra linked (${other##*/})" \
    'Deploy the cross-group parts of eagle-analytics azure/main.bicep from GitHub Actions.' "$other" \
    'Microsoft.Resources/deployments/*' \
    'Microsoft.Resources/subscriptions/resourceGroups/read' \
    'Microsoft.OperationalInsights/workspaces/read' \
    'Microsoft.Insights/actionGroups/read' \
    'Microsoft.KeyVault/vaults/read' \
    "${ROLE_ASSIGNMENTS[@]}"
  assign "$other" "$ROLE_GUID" "$INFRA_PRINCIPAL_ID" "$CONDITION"
done

echo "[4/4] deploy identity: join ${SUBNET##*/}"
# A custom role is defined no lower than a resource group, so it lives on the networking group and is
# assigned on the subnet only.
custom_role eagle-analytics-subnet-join "eagle-analytics subnet join (${NETWORK_RG_ID##*/})" \
  'Join the eagle-analytics Function App to a landing-zone subnet.' "$NETWORK_RG_ID" \
  'Microsoft.Network/virtualNetworks/read' 'Microsoft.Network/virtualNetworks/subnets/read' \
  'Microsoft.Network/virtualNetworks/subnets/join/action'
assign "$SUBNET" "$ROLE_GUID" "$INFRA_PRINCIPAL_ID"

if [ "$DRY_RUN" = 1 ]; then TENANT_ID='<tenant-id>'; else
  TENANT_ID=$(az account show --subscription "$SUBSCRIPTION" --query tenantId -o tsv)
fi

if [ "$ENVIRONMENT" = prod ]; then
  PLAN_POLICY='v* tags only' INFRA_POLICY='v* tags only'
else
  PLAN_POLICY='none' INFRA_POLICY='main branch only'
fi
cat <<OUT

plan identity    ${PLAN_IDENTITY}  client id ${PLAN_CLIENT_ID}
deploy identity  ${INFRA_IDENTITY}  client id ${INFRA_CLIENT_ID}
tenant ${TENANT_ID}, subscription ${SUBSCRIPTION}, resource group ${RESOURCE_GROUP}

Create on GitHub ${REPO} (not done here):
  environment ${PLAN_ENV}   deployment policy: ${PLAN_POLICY}
  environment ${INFRA_ENV}   deployment policy: ${INFRA_POLICY}
OUT
if [ "$ENVIRONMENT" = prod ]; then
  echo "  environment prod   add deployment policy: v* tags only (it has none)"
fi
cat <<OUT
  on both, secrets:   AZURE_CLIENT_ID (that environment's identity), AZURE_TENANT_ID, FRONT_DOOR_ID,
                      BUDGET_CONTACT_EMAIL
  on both, variables: AZURE_SUBSCRIPTION_ID, AZURE_RESOURCE_GROUP
OUT
