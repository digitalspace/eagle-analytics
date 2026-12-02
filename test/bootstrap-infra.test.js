'use strict';

const assert = require('node:assert');
const { test, after } = require('node:test');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SCRIPT = path.join(__dirname, '..', 'scripts', 'bootstrap-infra.sh');
const AZURE_DIR = path.join(__dirname, '..', 'azure');
const RESOURCE_GROUP = 'rg-eagle-public-prod';

const params = Object.fromEntries(
  [...fs.readFileSync(path.join(AZURE_DIR, 'main.prod.bicepparam'), 'utf8').matchAll(/^param (\w+) = '([^']*)'$/gm)].map(([, name, value]) => [name, value])
);
const subscription = params.vnetSubnetId.split('/')[2];

const binDir = fs.mkdtempSync(path.join(os.tmpdir(), 'bootstrap-infra-'));
after(() => fs.rmSync(binDir, { recursive: true, force: true }));
const built = { parametersJson: JSON.stringify({ parameters: Object.fromEntries(Object.entries(params).map(([name, value]) => [name, { value }])) }) };
fs.writeFileSync(path.join(binDir, 'params.json'), JSON.stringify(built));
// The dry run calls az only for build-params; any other call would reach Azure.
fs.writeFileSync(path.join(binDir, 'az'), `#!/bin/sh\n[ "$1 $2" = 'bicep build-params' ] || exit 1\ncat '${binDir}/params.json'\n`, { mode: 0o755 });

const result = spawnSync('bash', [SCRIPT, '--dry-run', '--env', 'prod', RESOURCE_GROUP], {
  env: { PATH: `${binDir}:${process.env.PATH}` },
  encoding: 'utf8'
});
assert.strictEqual(result.status, 0, result.stderr);

const unquote = (word) => word.replace(/\\(.)/g, '$1');

/** Each `az rest` PUT the dry run prints: the scope its URL names and the body's properties. */
const puts = result.stdout
  .split('\n')
  .filter((line) => line.startsWith('+ az rest '))
  .map((line) => ({
    scope: unquote(line.match(/ --url (\S+)/)[1]).match(/^https:\/\/management\.azure\.com(.+?)\/providers\/Microsoft\.Authorization\//)[1],
    properties: JSON.parse(unquote(line.match(/ --body (.+?)(?: --url \S+)?$/)[1])).properties
  }));
const grants = puts.filter((put) => put.properties.condition);

const ASSIGNMENTS = 'Microsoft.Authorization/roleAssignments';
const clause = (action) => `\\(\\(!\\(ActionMatches\\{'${ASSIGNMENTS}/${action}'\\}\\)\\) OR \\(([^()]*)\\)\\)`;
const guids = (set) => set.split(', ').sort();

/** The role and principal sets the condition allows for `action`, read off attribute source `source`. */
const allowed = (action, source) => {
  const [, write, remove] = grants[0].properties.condition.match(new RegExp(`^${clause('write')} AND ${clause('delete')}$`)) ?? [];
  const requirement = { write, delete: remove }[action] ?? '';
  const attribute = (name) => `${source}\\[${ASSIGNMENTS}:${name}\\] ForAnyOfAnyValues:GuidEquals \\{([^}]*)\\}`;
  const [, roles, principals] = requirement.match(new RegExp(`^${attribute('RoleDefinitionId')} AND ${attribute('PrincipalId')}$`)) ?? [];
  return { roles: roles && guids(roles), principals: principals && guids(principals) };
};

// The deploy identity may grant only what azure/ grants, and only to the two identities it grants to.
const TEMPLATE_ROLES = [
  ...new Set(
    fs
      .readdirSync(AZURE_DIR, { recursive: true })
      .filter((name) => name.endsWith('.bicep'))
      .flatMap((name) => [...fs.readFileSync(path.join(AZURE_DIR, name), 'utf8').matchAll(/RoleId = '([0-9a-f-]{36})'/g)].map((match) => match[1]))
  )
].sort();
const TEMPLATE_PRINCIPALS = ['<analytics-identity-prod principal-id>', params.demiIdentityPrincipalId].sort();

for (const [action, source] of [['write', '@Request'], ['delete', '@Resource']]) {
  test(`role assignment ${action} is limited to the template's roles and principals`, () => {
    assert.deepStrictEqual(allowed(action, source), { roles: TEMPLATE_ROLES, principals: TEMPLATE_PRINCIPALS });
  });
}

// rg-demi-prod holds more than the vault, so a group-wide grant there would reach other DEMI resources.
test('prod role grants land on the target group and the vault only', () => {
  const vault = `/subscriptions/${subscription}/resourceGroups/${params.keyVaultResourceGroup}/providers/Microsoft.KeyVault/vaults/${params.keyVaultName}`;

  assert.deepStrictEqual(grants.map((grant) => grant.scope), [`/subscriptions/${subscription}/resourceGroups/${RESOURCE_GROUP}`, vault]);
});

test('the deploy role cannot read or mint storage keys or SAS tokens', () => {
  const role = puts.find((put) => put.properties.roleName === `eagle-analytics infra (${RESOURCE_GROUP})`);

  assert.deepStrictEqual(role.properties.permissions[0].notActions.sort(), [
    'Microsoft.Storage/storageAccounts/listAccountSas/action',
    'Microsoft.Storage/storageAccounts/listServiceSas/action',
    'Microsoft.Storage/storageAccounts/listkeys/action',
    'Microsoft.Storage/storageAccounts/regeneratekey/action'
  ]);
});
