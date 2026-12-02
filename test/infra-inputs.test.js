'use strict';

const assert = require('node:assert');
const { test, after } = require('node:test');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SCRIPT = path.join(__dirname, '..', 'scripts', 'check-infra-inputs.sh');
const AZURE_DIR = path.join(__dirname, '..', 'azure');
const WORKFLOW = path.join(__dirname, '..', '.github', 'workflows', 'infra.yaml');
const SECRET = 'value-that-must-never-be-printed';

// Every variable the param files read from the environment; the script guards each one.
const REQUIRED = ['FRONT_DOOR_ID', 'BUDGET_CONTACT_EMAIL'];

const CLEAN = Object.freeze({
  PATH: process.env.PATH,
  FRONT_DOOR_ID: '11111111-2222-3333-4444-555555555555',
  BUDGET_CONTACT_EMAIL: 'someone@example.invalid'
});

const run = (env) => spawnSync('bash', [SCRIPT], { env: { ...CLEAN, ...env }, encoding: 'utf8' });

// Shapes a pasted secret picks up; bicep passes each to the deployment verbatim.
// Between them: every variable the script loops over, each branch of its `case`, and newline and CR.
const MANGLED = [
  ['FRONT_DOOR_ID', 'a literal backslash-n', `${SECRET}\\n`],
  ['FRONT_DOOR_ID', 'a trailing newline', `${SECRET}\n`],
  ['BUDGET_CONTACT_EMAIL', 'a carriage return', `${SECRET}\r`],
  ['BUDGET_CONTACT_EMAIL', 'an inner space', `${SECRET} more`]
];

for (const [variable, label, value] of MANGLED) {
  test(`${variable} carrying ${label} stops the deploy`, () => {
    const result = run({ [variable]: value });

    assert.strictEqual(result.status, 2, `stderr: ${result.stderr}`);
    assert.match(result.stderr, new RegExp(variable));
    // A secret in a job log is a secret leaked; the error names the variable only.
    assert.ok(!result.stderr.includes(SECRET), `stderr repeated the value: ${result.stderr}`);
  });
}

test('an unset variable is reported as unset, not as mangled', () => {
  const result = run({ FRONT_DOOR_ID: '' });

  assert.strictEqual(result.status, 2);
  assert.match(result.stderr, /FRONT_DOOR_ID is not set/);
});

// Header values are Key Vault references, not deploy inputs; the check must not ask for them.
test('clean values pass the check', () => {
  const result = run({});

  assert.strictEqual(result.status, 0, result.stderr);
});

// Unguarded, an unset variable fails build-params with an opaque BCP427 and a mangled one deploys
// verbatim, so the script must check every variable the param files read.
test('every environment read the param files make is guarded', () => {
  const sources = fs
    .readdirSync(AZURE_DIR)
    .filter((name) => name.endsWith('.bicepparam'))
    .map((name) => fs.readFileSync(path.join(AZURE_DIR, name), 'utf8'))
    .join('\n');
  const read = [...sources.matchAll(/readEnvironmentVariable\('([^']+)'/g)].map((match) => match[1]);

  assert.deepStrictEqual([...new Set(read)].sort(), [...REQUIRED].sort());
});

/** The `run:` script of the step with `id: <id>` in infra.yaml, dedented. */
const stepScript = (id) => {
  const lines = fs.readFileSync(WORKFLOW, 'utf8').split('\n');
  const start = lines.findIndex((line, i) => line.trim() === 'run: |' && lines.slice(0, i).some((l) => l.trim() === `id: ${id}`));
  const indent = lines[start + 1].match(/^ */)[0].length;
  const end = lines.findIndex((line, i) => i > start && line.trim() !== '' && line.match(/^ */)[0].length < indent);
  return lines.slice(start + 1, end).map((line) => line.slice(indent)).join('\n');
};

const outDir = fs.mkdtempSync(path.join(os.tmpdir(), 'infra-guard-'));
after(() => fs.rmSync(outDir, { recursive: true, force: true }));

/** Runs the guard for one event and ref; returns its exit status and the outputs it wrote. */
const guard = (event, refType, refName, whatIfOnly = '') => {
  const output = fs.mkdtempSync(path.join(outDir, 'run-')) + '/output';
  fs.writeFileSync(output, '');
  const env = { PATH: process.env.PATH, EVENT: event, REF_TYPE: refType, REF_NAME: refName, PR_NUMBER: '7', WHAT_IF_ONLY: whatIfOnly, GITHUB_OUTPUT: output };
  const result = spawnSync('bash', ['-c', stepScript('pick')], { env, encoding: 'utf8' });
  const outputs = Object.fromEntries(fs.readFileSync(output, 'utf8').split('\n').filter(Boolean).map((line) => line.split('=')));
  return { status: result.status, outputs };
};

// The environment decides which identity logs in: a wrong mapping deploys prod, or applies from a plan run.
const MAPPED = [
  ['a pull request', ['pull_request', 'branch', '7/merge'], { env: 'test', environment: 'test-infra-plan', apply: 'false', group: 'infra-pr-7' }],
  ['a push to main', ['push', 'branch', 'main'], { env: 'test', environment: 'test-infra', apply: 'true', group: 'infra-test' }],
  ['a run on main', ['workflow_dispatch', 'branch', 'main', 'false'], { env: 'test', environment: 'test-infra', apply: 'true', group: 'infra-test' }],
  ['a what-if-only run on main', ['workflow_dispatch', 'branch', 'main', 'true'], { env: 'test', environment: 'test-infra-plan', apply: 'false', group: 'infra-test' }],
  ['a run on a v tag', ['workflow_dispatch', 'tag', 'v1.2.3', 'false'], { env: 'prod', environment: 'prod-infra', apply: 'true', group: 'infra-prod' }],
  ['a what-if-only run on a v tag', ['workflow_dispatch', 'tag', 'v1.2.3', 'true'], { env: 'prod', environment: 'prod-infra-plan', apply: 'false', group: 'infra-prod' }]
];

for (const [label, args, expected] of MAPPED) {
  test(`the guard maps ${label}`, () => {
    const { status, outputs } = guard(...args);

    assert.strictEqual(status, 0);
    assert.deepStrictEqual(outputs, expected);
  });
}

const REFUSED = [
  ['a tag without the v prefix', ['workflow_dispatch', 'tag', 'release-1', 'false']],
  ['a branch other than main', ['workflow_dispatch', 'branch', 'feature', 'false']],
  ['a tag named main', ['workflow_dispatch', 'tag', 'main', 'false']]
];

for (const [label, args] of REFUSED) {
  test(`the guard refuses a run on ${label}`, () => {
    const { status, outputs } = guard(...args);

    assert.strictEqual(status, 1);
    assert.deepStrictEqual(outputs, {});
  });
}

// A variable missing from the job env reaches the check as unset, so every run fails on it.
test('the infra workflow passes each input from the secret of the same name', () => {
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  const passed = [...workflow.matchAll(/^\s+([A-Z_]+): \$\{\{ secrets\.([A-Z_]+) \}\}$/gm)]
    .filter(([, name, secret]) => name === secret && REQUIRED.includes(name))
    .map(([, name]) => name);

  assert.deepStrictEqual([...new Set(passed)].sort(), [...REQUIRED].sort());
});
