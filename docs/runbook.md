# Runbook: adoption and operation of `lego-aws-cicd`, `lego-aws-environment-deploy`, `lego-aws-package-publish` (section 6), `lego-node-ci` and `lego-package-release` (section 9), `lego-aws-image-publish` (section 10) and the packages evidence (section 11)

> Status: **written, not exercised against a real account.** Everything marked NOT VERIFIED is an open question.

## 1. Adoption checklist (what a project must have before calling the workflows)

| Requirement | Detail |
|---|---|
| Repository variables | `AWS_ROLE_ARN_DEV`, `AWS_ROLE_ARN_STG`, `AWS_ROLE_ARN_PROD`. Variable names are case-insensitive. Never a literal ARN in a workflow |
| Caller permissions | `permissions: { id-token: write, contents: read, pull-requests: write }` on the caller job. Without `id-token` the OIDC step fails |
| Callers | See `test/sandbox/callers/`. The job id of the caller is part of the required check name: `<job-id> / quality-and-security-gate` |
| When it runs | The **caller** decides (`on.push.paths-ignore` etc.). A reusable workflow cannot filter by path or branch. `environment-deploy` must be `workflow_dispatch` only; the gate refuses any other event |
| Do not put `paths-ignore` on a pull-request workflow that is a required check | A skipped required check stays *pending* and blocks the merge of docs-only PRs |
| Branch protection | Rulesets on the deploy branches (PR + review), `CODEOWNERS` on `.github/workflows/`. There are **no GitHub Environments**, so there is no manual approval per environment: the barriers are `branch-map`, the manual-only trigger, the branch ruleset and the trust policy |
| Trust policy | One role per (project, environment). `prod` assumable only from `refs/heads/main`. Conditioning on `job_workflow_ref` is **NOT VERIFIED** (ADR 0001); see `docs/iam/` |
| Database access | A bastion reachable through SSM, the SSM parameters for its id and the DB endpoint, a secret with `username` and `password`. Policy: `docs/iam/deploy-role-ssm-tunnel-policy.example.json` |
| Project commands | Lint, test, migrate, migrate-status (and seed) as commands the caller passes as inputs; they receive `PROJECT`, `APP_ENV`, `APP_STAGE`, `STACK_SUFFIX`, `AWS_REGION` and, in database steps only, `DATABASE_URL` |

### 1.1 A Python project (`python-version` + `python-requirements`, since v1.3.0)

| Rule | Detail |
|---|---|
| Both or none | `python-version` (`3.12` or `3.12.7`) and `python-requirements` (comma separated relative paths, installed in order) go together. One without the other fails the gate naming the input |
| Pins are mandatory | Every requirement is `name==version` (extras and environment markers are fine) or carries `--hash=`. Ranges (`>=`, `~=`, `<`, `!=`, `==1.*`), unversioned names, `-e`, URLs/VCS and the source options `--index-url`, `--extra-index-url`, `--find-links`, `--trusted-host` are rejected **naming file and line, before anything is installed**. This is the `--frozen-lockfile` of pip: two runs of one commit install the same thing, and an extra index is the classic dependency-confusion vector |
| Prefer one compiled file | A `pin ==` of the direct dependencies only is **not** a lockfile: the transitive tree can still move. Compile the whole tree with hashes (for example `pip-compile --generate-hashes`) and pass that file; pip then enforces the hashes by itself |
| Nested files | `-r` / `-c` are followed (relative to the file that names them, inside the repository, at most 3 levels, no cycles) and validated like the top-level files |
| Node stays | Node and the package-manager install still run (a project whose infrastructure is a CDK app needs them). Python is added, never swapped in |
| No `venv` | The runner is ephemeral: `python`, `pytest` or `alembic` are on the `PATH` of your commands |
| Database URL | `test-database-image` and the migration hand your commands a `postgresql://` URL. A driver dialect (`postgresql+asyncpg://`) is adapted by the command itself (for example `${TEST_DATABASE_URL/postgresql:\/\//postgresql+asyncpg:\/\/}`) |

Example: `test/sandbox/callers/cicd-python.yml`.

### 1.2 A service with no database (`migrate: false`, since v1.3.0)

`lego-aws-environment-deploy` runs the database stage by default, and for `compute: ecs` or `lambda` it then requires the bastion, endpoint, secret and name.
A service with no database says so explicitly with `migrate: false`:

- No tunnel, no `database-migration` job, no separate `post-deploy` job. `post-deploy-command` runs as the last step of `infra-deploy`, as it does for `compute: static`. A run is two runners.
- Every database input that carries a value is **rejected** (`bastion-id-ssm-param`, `db-endpoint-ssm-param`, `db-secret-id`, `db-name`, `db-schema`, `migration-pre-command`, `post-migrate-command`, `db-access: iam-direct`, `migrate-before-deploy: true`, and the two migration commands when they differ from their default). The caller carries no configuration that looks like it does something, and a service that *has* a database cannot switch the stage off without deleting that configuration in plain sight of the review.
- It is **not inferred** from empty `db-*` inputs: today that omission is a useful error ("input 'db-name' is required to migrate").
- Rollback by `image-tag` is unchanged. `compute: static` ignores `migrate` (it has no stage).
- Telemetry reports the migration stage as `skipped`, like `compute: static` and a rollback. Example: `test/sandbox/callers/environment-deploy-ecs-no-db.yml`.

## 2. Deviations from the reference pipelines that are actually applied

| Reference behaviour | Here | Why |
|---|---|---|
| A rollback also ran the infra deploy and migrated | A rollback runs the infra deploy with the tag pinned and **never migrates** | The rollback does not migrate the database |
| Fast-flow concurrency cancelled in-progress runs, deploy included | `cancel-in-progress: false` on migration/deploy | Cutting a deploy in half leaves stacks half-done |
| The tunnel was opened 2-3 times per run | One tunnel session per job | Same guarantee, fewer minutes |
| Seed after the deploy | Seed right after the migration (idempotent by contract) | Avoids a second tunnel |
| The fast ECS flow migrated from the deploy job | Migration is its own job before the deploy | Separates responsibilities and permissions |
| `latest` pushed to every environment | `latest` only in `dev`; stg/prod get the immutable commit tag | Immutable tags for the pinned deploy |
| TLS verification disabled in the tunnel; `sleep` waiting for it; unpinned plugin; credentials in the runner env file | `verify-full` with a pinned CA bundle, port polling with timeout, pinned plugin with sha256, credentials only in the env of the step that uses them | Hard rules of this repository |

## 3. When something fails

| Symptom | Meaning | Action |
|---|---|---|
| `bastion ... is not Online ... switched off or outside its window` | The dev/stg bastion is stopped off-hours | Start it or retry inside its window. The job never waits |
| `the tunnel process ... died` + tunnel log | The SSM session could not be established | Read the printed log; check the role permissions and the bastion |
| `stage 'migration' failed` | The migration command exited non-zero | The deploy does not run. Fix forward; migrations are never reverted automatically |
| `database is NOT aligned after migrating` | The verify command still fails after the migration | The job is red on purpose. Do not deploy; investigate the pending state |
| `image '...' does not exist in ECR` | The rollback tag is wrong | Nothing was changed. Pick an existing tag |
| `N required runtime item(s) are missing` | Missing SSM parameters or secrets | The message lists all of them |
| `Telemetry not sent: ... HTTP 403 (workflow_not_allowed)` | The caller does not pin the workflow by tag: the collector only accepts `lego-*.yml@refs/tags/v…` in the token's `job_workflow_ref` | Call `@v1` (or `@vX.Y.Z`), never `@main`, a sha or a branch. The deploy was not affected |
| `Telemetry not sent: ... (claim_mismatch \| repo_not_registered \| not_allowlisted \| unknown_environment)` | The collector does not know this repository, project or environment label | Register it in the collector's registry (a change in the collector's repository, not here) |
| `Telemetry not sent: ... (schema_invalid)` | The payload does not match the collector's schema version | Compare `contracts/telemetry.schema.json` with the collector's; both repositories change together |
| `python-install: <file>:<line>: range specifier is not allowed` (or `has no version`, `URL or VCS requirement`, `package source option`, `editable install`) | A requirements file has something that is not pinned or that changes where packages come from | Pin it with `==` (or compile the file with hashes); remove the source option and configure the index on the runner's side. All problems of all files are listed at once; nothing was installed |
| `input 'python-version' needs 'python-requirements'` (or the reverse) | Only one of the two Python inputs was set | Pass both |
| `input '<name>' is not allowed with migrate=false` | A database input was left in a caller that switched the database stage off | Delete the input, or drop `migrate: false` if the service does have a database |
| Gate refuses the event or the branch | `environment-deploy` ran from a branch outside `branch-map` or from a non-manual trigger | Run it manually from an authorised branch |
| `this workflow publishes from a version tag only (got ref type 'branch' ...)` | `lego-aws-package-publish` was triggered by something other than the push of a tag | Fix the caller: `on.push.tags` only (section 6) |
| `tag '<tag>' does not match the package.json version '<v>': the tag for this version is '<prefix><v>'` | The tag and the manifest disagree (GR12). Nothing was installed or published | Fix the version, delete nothing: push a new tag that matches. A wrong tag that already exists stays wrong (never move or delete a tag by hand) |
| `package.json version '<v>' must be X.Y.Z or X.Y.Z-dev.N` | A suffix other than `-dev.N` (`-rc.1`, `-beta`, `-dev` with no number, `+build`) | Use `X.Y.Z` or `X.Y.Z-dev.N` (section 6.3) |
| `package name '<name>' must be '<scope>/<name>'` or `<file> sets publishConfig.registry` | The package is outside `package-scope`, or tries to choose its own registry | Rename it, or remove `publishConfig.registry` |
| `tarball file '<file>' line <n> holds a CodeArtifact URL` (or `a 12-digit number that may be a cloud account id`) | What `npm pack` would ship contains a registry URL or something that looks like an account id. The value is never printed | Remove it from the shipped file, or from `files` in `package.json` |
| `npm pack lists no files ...` | The package would be empty: the build did not produce what `files` or `main` point to (section 6.5) | Make `build-command` produce the files |
| `could not get a CodeArtifact authorization token` (publishing, and the registry login of section 7) | The role cannot mint the token, or the trust policy did not match the run | Check the permissions of the role and its trust policy (`job_workflow_ref`, `sub`; section 6.2) |
| `<package>@<version> already exists in repository '<repo>'` | That version is published and a published version is immutable. Also what a re-run of a run that did publish shows | Nothing to fix if it was a re-run. Otherwise bump the version and push a new tag |
| `describe-package-version failed ... nothing was published` | An error other than "not found" while checking the version (permissions or an outage). It fails closed | Fix the permission or retry later; nothing was published |
| `npm publish failed for <package>@<version>` | The registry refused the publish | Read the npm error above it. The version may be half-published: check it in the registry before re-running |
| A `publish` run shown as **cancelled** | A newer run of the same package was queued behind a running one (concurrency, section 6.4) | Re-run it once the other one finishes |
| `the job has no id-token: write permission, so the registry role cannot be assumed` | `registry-role-arn` is set but the job has no OIDC token: the caller did not grant `id-token: write`, or it is a pull request from a fork (forks never get it) | Grant `id-token: write` in the caller. For a fork there is no fix: a maintainer re-runs it from a branch of the repository |
| `input '<name>' is required when any registry input is set` (or `... is not an IAM role ARN`, `... is not a 12-digit account id`) | The five registry inputs go together, or none: a half-configured registry is never a silent skip | Set all five from repository variables, or none (section 7.2) |
| `could not assume the registry role (does its trust policy allow this repository and this workflow? ...)` | STS refused the OIDC token: the trust policy of the registry role does not match the repository (`sub`) or the workflow the job runs in (`job_workflow_ref`, called by tag) | Check the trust policy against `docs/iam/registry-read-trust-policy.example.json`; the caller must call the workflow by tag |
| `E401` / `ERR_PNPM_FETCH_401` while installing a private package | The registry rejected the token: the role lacks `ReadFromRepository` on that repository, the scope is served by another repository, or a project `.npmrc` sets its own `@scope:registry` (it wins over the temporary user config, section 7.4) | Fix the role or the inputs; remove the scope registry from the project `.npmrc` |

Rollback (compute `ecs`): run `environment-deploy` with `image-tag` set to a previous tag. Nothing is built, the image must exist,
the database is not migrated.

## 4. Telemetry (opt-in)

Design and guards: `docs/specs/telemetria-dora/SPEC.md`. To report a project:

1. Repository variables (never literals): `TELEMETRY_URL` (https base URL of the collector) and `TELEMETRY_AUDIENCE` (a plain slug, no dots; the collector's token audience).
2. In the caller: `telemetry-url: ${{ vars.TELEMETRY_URL }}`, `telemetry-audience: ${{ vars.TELEMETRY_AUDIENCE }}`, the workflow pinned by tag (`@v1`) and the permissions the caller already needs (`id-token: write`, `contents: read`). See `test/sandbox/callers/cicd-telemetry.yml`.
3. The collector must know the repository (its own registry). Until it does, the step shows `repo_not_registered` and nothing else is affected.

**Reading a run.** The job `telemetry-phone-home` writes a summary: HTTP status, the collector's error code if any, the `idempotency_key`, the token's `job_workflow_ref` / `job_workflow_sha` (the only claims printed) and the payload.
The token is never printed.

**Resending.** The collector ties an event to the run that minted the token (run id, attempt and key must match the claims), so a saved JSON cannot be posted later from elsewhere.
Resend with *Re-run job* `telemetry-phone-home` in the run: the job rebuilds the event with the new attempt and the stored stamps (`finished_at` does not move). Do it **only if the summary says the event was not accepted**:
if the first one did arrive, attempt 2 counts again. `telemetry-unsent.json` (in `$RUNNER_TEMP/telemetry`) and the summary are the record of what did not arrive.

**Never pin the caller to a sha or a branch if you want telemetry**; and never create `vX.Y` tags: the collector accepts `vX` and `vX.Y.Z` only.

## 5. Pending

Spikes S1, S3 and S4 and the dev integration runs (see `docs/adr/README.md` and `test/sandbox/README.md`), the rulesets of `main` and of
the `v*` tags, the `INTERNAL_DENYLIST` organization secret, and the real maintainers team in `CODEOWNERS`. The `vX.Y.Z` tags and the `v1` alias
already exist: only the release workflow creates or moves them, never by hand.

Package publishing (section 6): the first run of `lego-aws-package-publish` against a real CodeArtifact repository, the exact set of CodeArtifact
actions of the publishing role, and `job_workflow_ref` in the role's trust policy are NOT VERIFIED (list at the end of section 6). The workflow is
in `main` and is released with `release.yml`; until a tag carries it, no caller can pin it.

Registry login in the gates and the deploys (section 7): a real registry with a published private package, the exact set of read actions of the role, `job_workflow_ref` in its trust
policy and the first run in `dev` are NOT VERIFIED (list at the end of section 7). It is prepared for v1.5.0 and not released.

## 6. Publishing packages (`lego-aws-package-publish`, since v1.4.0)

An npm package is published to AWS CodeArtifact when a **version tag** is pushed. The role is assumed through OIDC, the registry token is minted per run
(15 minutes, masked, never stored) and there is no secret and no token input anywhere (gate GR15).

### 6.1 What it does

Two jobs. Their names are in the trust policy of every publishing role and never change (`SPEC.md` section 12).

| Job | Holds cloud credentials | Does |
|---|---|---|
| `quality-and-security-gate` | no | Validates the inputs and that the trigger is a tag; checks `package.json` against the tag (scope, version, `tag == tag-prefix + version`, no `publishConfig.registry`, not `private`); installs; runs `test-command` then `build-command`; scans what `npm pack` would ship |
| `publish` (needs the gate) | only after the role is assumed | Repeats the validation and the manifest check (it is the job with `id-token`, it does not trust the previous runner); installs and **builds again** (the build output does not travel between jobs); scans the tarball; **then** assumes the role, mints the token, checks that the version does not exist yet, runs `npm publish --ignore-scripts`, and verifies the registry reports the version as `Published` |

The caller's `test-command` and `build-command` run before any role is assumed: caller code never sees cloud credentials. The token reaches exactly one step, the one that runs
`npm publish`, and only in its environment; the `.npmrc` it uses is a temporary file that holds a reference to the variable, never the value (gate GR15).

Inputs (contract: `contracts/lego-aws-package-publish.contract.yml`): `project`, `package-scope`, `tag-prefix`, `role-arn`, `codeartifact-domain`, `codeartifact-domain-owner` and
`codeartifact-repository` are required; `package-dir` (`.`), `aws-region` (`us-east-2`), `package-manager` (`pnpm`), `node-version` (`22`), `install-dirs` (`.`), `build-command` (empty) and `test-command` (`make test-ci`, never empty) are optional.

### 6.2 The caller and the barrier

The caller is [`test/sandbox/callers/package-publish.yml`](../test/sandbox/callers/package-publish.yml): a few lines that fire **only** on `push.tags` (a branch, a pull request or a manual run is not a release; gate GR-F4),
grant exactly `{ id-token: write, contents: read }`, take the role and the CodeArtifact coordinates from repository `vars` (this repository is public; so is the caller's YAML if the project is), and call the workflow **by tag**
(`@v1` or `@vX.Y.Z`), **never `@main`**: the trust policy of the role names the workflow at a tag.

The workflow cannot decide who is allowed to publish. The barrier is two things together, and neither is enough alone:

1. **A tag ruleset in the consuming repository**: only maintainers can create tags with the `tag-prefix`, and nobody can move or delete them. Whoever can push `<tag-prefix>*` can start a publication.
2. **The trust policy of the role** ([`docs/iam/package-publish-trust-policy.example.json`](iam/package-publish-trust-policy.example.json)): `aud` is `sts.amazonaws.com`, `job_workflow_ref` is this workflow's file at a release tag (list `@refs/tags/v1` if callers pin the alias, or each exact `@refs/tags/vX.Y.Z` they pin),
   and `sub` is the repository at the version tags (`repo:<org>/<repo>:ref:refs/tags/<tag-prefix>*`), never a branch and never a bare `repo:<org>/<repo>:*`. The permissions of the role are in [`package-publish-policy.example.json`](iam/package-publish-policy.example.json): no delete, copy or dispose.

One role per (project, package scope), separate from the deploy roles.

### 6.3 Versions and the pre-release flow

The only versions accepted are `X.Y.Z` and `X.Y.Z-dev.N` (`N` a number with no leading zeros). Any other suffix (`-rc.1`, `-beta.2`, `-dev`, `+build`) is refused with a message that names the version. The tag is always `<tag-prefix><version>`, suffix included
(`shop-lib-v1.4.0-dev.2`), and that equality (GR12) is checked before anything is installed.

- A stable version is published with the default dist-tag. A `-dev.N` is published with `--tag dev` (npm demands a tag for a pre-release, and `latest` must never point at one), so `npm install @scope/pkg` never picks it up; whoever wants it asks for `@scope/pkg@dev`.
- The flow: **pre-release → dev repository → stable.** Push `shop-lib-v1.4.0-dev.1` and publish to a **dev CodeArtifact repository** (the caller passes that repository from its own variable); the consumers try `@dev`; when it is good, bump to `1.4.0`, push `shop-lib-v1.4.0` and publish to the stable repository. A published version is immutable: a fix is a new version.
- Two callers do this cleanly: one for the dev tags with the dev role and repository, one for the stable tags with the stable ones. A tag filter can exclude the dev tags from the stable caller (`'!shop-lib-v*-dev.*'`). **Mind the glob:** `shop-lib-v*` also matches `shop-lib-v1.4.0-dev.1`, in the tag filter and in the trust policy's `sub`.
  Keep the stable role's `sub` from matching dev tags (for example with a `StringNotLike` on `*-dev.*`) if you do not want a dev tag able to assume it. Neither is verified (list below).

### 6.4 Re-running a run that shows "cancelled"

`publish` has a concurrency group per package (`package-publish-<project>-<package-dir>`) with `cancel-in-progress: false`: one publication at a time, and a running one is never interrupted. If a second tag of the same package is pushed while the first one runs, GitHub keeps one pending run per group,
so a third replaces the second, and the replaced run is shown as **cancelled** (it never ran). To publish it: open the run and *Re-run all jobs* when the running one has finished. Re-running a run that already published is harmless: it stops at the precheck with `already exists` and publishes nothing.

### 6.5 `--ignore-scripts` and what the build must produce

`npm pack` (the scan) and `npm publish` run with `--ignore-scripts`: **`prepack`, `prepare`, `prepublish`, `prepublishOnly` and `postpack` do not run**, because they would run with the registry token in their environment. So a package that builds in `prepack` ships nothing, and the scan fails with `npm pack lists no files`.
The caller's **`build-command` must produce every file that is published** (`dist/`, the compiled output), and `files` in `package.json` must list them.
### 6.6 Lint

There is no lint step and no lint input, on purpose: the gate runs `test-command`, and lint goes **inside it** (for example `pnpm run lint && pnpm run test`). `test-command` cannot be empty; a package with no tests passes `true` explicitly, in plain sight of the review.

### 6.7 NOT VERIFIED

Written from the documentation and verified only with `aws` and `npm` fakes. Nothing below has run against a real account or registry:

- **The exact set of CodeArtifact actions** the role needs: `GetAuthorizationToken` on the domain, `sts:GetServiceBearerToken` (with the `sts:AWSServiceName` condition), `GetRepositoryEndpoint` on the repository, and `PublishPackageVersion`, `PutPackageMetadata`, `DescribePackageVersion` on the packages of the scope. It may be one short or one too many; the first run in `dev` settles it.
- **`job_workflow_ref` as an IAM condition** of the trust policy (ADR 0001, [`docs/adr/0001-s1-job-workflow-ref-in-iam.md`](adr/0001-s1-job-workflow-ref-in-iam.md)). The `sub` condition is the documented one; if the claim cannot be conditioned, the tag ruleset and the `sub` are the whole barrier.
- **The integration against a real registry**: that `npm publish` honours `--userconfig` with the token reference and the forced `--@scope:registry=` over a project `.npmrc`, that `--tag dev` is accepted, that `describe-package-version` reports `Published` right after the publish, and that the endpoint check matches a real CodeArtifact endpoint.
- The tag filter with `!` and the `StringNotLike` on `sub` of section 6.3, and that a workflow called by an alias tag (`@v1`) reports that tag in `job_workflow_ref`.

## 7. Private packages in the gates and the deploys (`registry-role-arn`, prepared for v1.5.0)

`lego-aws-cicd` and `lego-aws-environment-deploy` can install private `@scope/*` packages from CodeArtifact through OIDC, with no static token. It is **opt-in**: with `registry-role-arn` empty
no role is assumed and every job behaves exactly as before.

### 7.1 What it does

Every job that installs dependencies (`setup-project`: the gate and the deploy jobs) runs, just before the immutable install, one extra step, `Get the registry token`, when `registry-role-arn` is set. The step:

1. asks the runner for the OIDC token of the job (audience `sts.amazonaws.com`) and masks it;
2. assumes the **read-only** registry role with it (`sts assume-role-with-web-identity`, 15 minutes) **inside the script**: the role credentials exist only in that process and in the two CodeArtifact calls, never in the runner env file nor in a later step
   (this is also why it does not use `aws-actions/configure-aws-credentials`, which exports them to every later step, and does not clash with the environment role that the deploy jobs assume afterwards);
3. asks CodeArtifact for an authorization token (15 minutes) and the npm endpoint, and masks the token **before** it is written to the step output.

The token reaches **one** step, the install, in its `env:` (`CODEARTIFACT_AUTH_TOKEN`). `install-dirs.sh` writes a **temporary** npm user config with `@scope:registry=<endpoint>` and
`//host/path/:_authToken=${CODEARTIFACT_AUTH_TOKEN}` (a reference: npm and pnpm expand it themselves), hands it over with `NPM_CONFIG_USERCONFIG` in that process only, and deletes it when the install ends, also if it fails.

### 7.2 Configuring a caller

Five repository variables, never literals (this repository is public, and so is the caller's YAML if the project is), passed together: `registry-role-arn`, `codeartifact-domain`, `codeartifact-domain-owner`,
`codeartifact-repository` and `registry-scope` (for example `@example`). The region is the existing `aws-region` input. Example: [`test/sandbox/callers/cicd-registry-login.yml`](../test/sandbox/callers/cicd-registry-login.yml).

The permissions the caller already grants (`id-token: write`, `contents: read`, `pull-requests: write`) are enough; the gate job now holds `id-token: write` too (amendment of G2, `SPEC.md` section 0), only to log in.
`validate-inputs` refuses a partial set naming what is missing. The role and its policies: [`docs/iam/`](iam/README.md) (`registry-read-*.example.json`).

### 7.3 What stays true

- No secret, no token input, no `.npmrc` in the project, no `~/.npmrc`, no `aws codeartifact login`, nothing in the runner env file; the token is masked before it is written and lives in one step's `env:` (gates GR15 and GL1-GL3).
- Every `setup-project` call of the two workflows passes the registry inputs (gate GL4), so a job that installs without the login cannot appear by omission.
- `lego-aws-package-publish` does not use this login and does not change.

### 7.4 Limits you should know

- **The role is the whole defence, and it is read-only.** The gate runs the code of the pull request with `id-token: write`; that permission belongs to the job, so that code can ask for the same OIDC token and assume the same role. It can read one repository and nothing else.
  A pull request from a fork gets no `id-token`, so the login fails there with a message saying so; install nothing private for forks.
- **A project `.npmrc` that sets `@scope:registry` wins** over the temporary user config (project config has precedence over user config in npm and pnpm). Do not set it in the project: the workflow points the scope at the registry.
- The token lasts 15 minutes; an install that takes longer needs a role with a longer session (not configurable here).
- Each job logs in on its own (a run with a gate, a migration and a deploy mints three tokens).

### 7.5 Reading a failure

See the rows of section 3 (`no id-token`, `is required when any registry input is set`, `could not assume the registry role`, `could not get a CodeArtifact authorization token`, `E401`). Every message names the input or the permission to check and never prints the role, the account or a token.

### 7.6 Verified and NOT VERIFIED

**Verified** (locally, with `aws`, `curl`, `npm` and `pnpm` fakes in the suite, and a fake registry for the package managers):
the order of the calls, the masking, that nothing reaches the runner env file or the step outputs but the token and the endpoint, the shape and the removal of the temporary user config, the all-or-none rule, and gates GL1-GL4 and G2 in red.
Against a **local fake registry** that demands a bearer token on every request ([`test/sandbox/pm-userconfig/run.sh`](../test/sandbox/pm-userconfig/run.sh), manual, needs the network to fetch pnpm): `pnpm install --frozen-lockfile` with pnpm 9.15.9 and 10.34.9, and `npm ci` with npm 9.2.0, install the
private package using that temporary user config and the token in the environment, send the bearer token, and without the config the package is not reachable (pnpm asks the public registry and gets a 404); with the config but no token in the environment pnpm warns `Failed to replace env in config` and the install fails.
This is a check of the package managers, **not** of CodeArtifact.

**NOT VERIFIED** until a registry with a published package exists (`test/sandbox/callers/cicd-registry-login.yml` is the caller to run in `dev`):
- the real integration: `sts assume-role-with-web-identity` with the OIDC token of a job, `get-authorization-token` and `get-repository-endpoint` against a real domain, and the install of a published package through the real endpoint;
- that the AWS CLI on `ubuntu-latest` calls `assume-role-with-web-identity` unsigned, as it does on a developer machine, and the 900-second session;
- the exact set of read actions of the role (`GetAuthorizationToken`, `sts:GetServiceBearerToken`, `GetRepositoryEndpoint`, `ReadFromRepository`) and `job_workflow_ref` as an IAM condition (ADR 0001);
- a lockfile that stores the CodeArtifact tarball URL (it matches the standard pattern of the endpoint, so the install should resolve it through the scope registry).

## 8. Releasing this repository (`release.yml`)

A release is **one manual workflow**, not a recipe of commands. `release.yml` is the only thing that creates the tags `vX.Y.Z` and moves the alias `vX` (the tag ruleset is configured in GitHub, not in this repository).
It works out **whether** there is something to release and **which version** it gets, checks that the CI is green, runs the suite, publishes the release and verifies the result on the remote. Anyone with permission to run workflows can do it by reading this section.

### 8.1 How to release

1. Merge what you want to release into `main` and let `self-ci` finish. The workflow refuses to run from any other branch.
2. **Always start with a dry run.** *Actions* → *release* → *Run workflow* → branch `main`, `dry_run` ticked. Or, from PowerShell:

   ```powershell
   gh workflow run release.yml --ref main -f dry_run=true
   # wait a few seconds so the new run shows up, then take it:
   $id = (gh run list --workflow release.yml --limit 1 --json databaseId | ConvertFrom-Json)[0].databaseId
   gh run watch $id --exit-status
   gh run view $id --log | Select-String 'next=|level=|release='
   ```

3. Read the plan (section 8.4). If it is what you expect, run it for real, with the same inputs and `dry_run` off:

   ```powershell
   gh workflow run release.yml --ref main
   ```

   To skip versions or to cut a major, pass the version explicitly (section 8.3): `gh workflow run release.yml --ref main -f version=1.5.0`.
4. The job ends green only after the final verification passed. Nothing else to do: no `git tag`, no `git push`, no manual checks.

### 8.2 Inputs

| Input | Values | Effect |
|---|---|---|
| `bump` | `auto` (default), `patch`, `minor` | `auto` computes the level from the changes. `patch` / `minor` force the level but **never below what the contracts require** (a forced `patch` over an additive contract change is refused). There is no `major` here |
| `version` | empty (default) or `X.Y.Z` | An explicit version. **The only way to a major**, and the way to skip versions. Needs `bump=auto`. It must be greater than the last release and must not exist |
| `dry_run` | `false` (default) / `true` | Computes the plan and checks the CI, then stops: it does not run the suite, build the tree, commit, tag or push. Nothing changes |

### 8.3 What it decides

- **Is there anything to release?** Everything versioned counts **except** the paths listed in [`docs/release-surface.yml`](release-surface.yml) (docs, tests, root markdown, the CI of this repository, the release machinery itself). A new file outside that list triggers a release by default: a release too many is cheap, a change that never ships is not.
  If nothing on the surface changed since the last release, the run ends **green with no tag** and says so in the summary. That is also what a second dispatch queued behind a release does.
- **Which level?** The highest of three, computed against the last release:

  | Source | patch | minor | major |
  |---|---|---|---|
  | **Contracts** (`contracts/*.contract.yml`, a floor that does not depend on how a commit was written) | none of the below | a new optional input, secret, output or job; a new contract; a changed `default` | a removed or renamed input, secret, output or job; a changed `type`; an input that becomes `required`; a new `required` input without a default or a new required secret; a deleted contract or workflow |
  | **Commits that touch the surface** (`type(scope)!: subject`) | `fix`, `ref`, `infra`, `chore`, `docs` (and an unrecognised prefix, with a warning) | `feat` | a `!` after the type, or a `BREAKING CHANGE:` footer |
  | `bump` | `patch` | `minor` | never |

- **A major is never automatic.** If the changes are incompatible, `auto` fails and lists each one. To proceed, update the trust policies of **every** account first (they list `@refs/tags/v1`; a `v2` is a new reference) and then pass `version=2.0.0`. Skipping the trust policies means the first deploy that pins `v2` is denied.
- **The base of the comparison** is the parent of the last release commit, not the tag itself: the release commit is built on top of the source commit and is not in the history of `main`.

### 8.4 Reading the summary

The summary of the run is the plan. It lists the last release, the surface files changed, **each contract change with its level**, each commit that touches the surface with its level, the warnings, the final level and the next version. The same values are in the log as `release=`, `last=`, `base=`, `next=`, `level=`.
Commit subjects shown there are neutralised (workflow commands and markup are escaped): they are data, never executed. After a real release the summary also has a table with the commit that `vX.Y.Z` and `vX` point to, the parent of the release commit and the released source.

### 8.5 When something fails

| Message | Cause | What to do |
|---|---|---|
| `releases are cut from main only` | Run started from another branch | Re-run from `main` |
| `an explicit version needs bump=auto` | `version` and `bump=patch/minor` together | Choose one |
| `there is no release tag yet: the first release needs an explicit --version` | No `vX.Y.Z` tag in the clone | Pass `version` (and check the checkout fetched the tags) |
| `... include an incompatible one and auto never produces a major` | A contract or a commit breaks compatibility | See the list in the message; if it is intended, update the trust policies and pass `version`; if not, fix the change |
| `--bump patch is below the mechanical floor minor` | The contracts add something and you forced a lower level | Use `auto` or the level the message says |
| `version X is not greater than the last release` / `vX already exists` | The explicit version is behind or taken | Pick a greater version. A published tag is never moved or deleted |
| `vX.Y.Z is anomalous: its commit must have exactly one parent` / `...is not the canonical 'release: ...'` | A tag that was **not** created by `release.yml` (a manual or lightweight tag) | Stop. The comparison base would be false. Find out who created it; do not delete it by hand without a decision of the maintainers |
| `the base ... is not an ancestor of HEAD` | `main` was rewritten after the last release | Stop and investigate; releases assume a linear history from the released source |
| `the CI of <sha> is not green` / `did not finish within 600s` | A job declared in `self-ci.yml` failed, or never finished | Fix `main` (or re-run the failed job) and dispatch again. The required jobs are read from `self-ci.yml`; do not list them anywhere else |
| `0 surface files discovered` / `0 contracts discovered` | The tree has no surface or no contracts: the decision would be over nothing | The checkout or the tree is broken. Do not release |
| `the release plan could not be computed` | Any of the above in `next-version.sh` (the reason is in the log and in the summary) | Read the line before it |
| `verify-release-tags: ... do not point to the same commit` / `not the released source` | **The tags are already published.** The check ran after the push | Do not retry and do not move anything. Compare what the summary lists and ask the maintainers |
| The `Mint the release token` step or the checkout fails with an authentication error | The release GitHub App is not installed on this repository, its key was rotated or deleted, or `RELEASE_APP_ID` is wrong | Section 8.7 lists each message and the rotation; there is no personal token to renew |

### 8.6 Rules that do not change

- **Never create, move or delete a tag by hand**, not even to test. Only `release.yml` does, and only `vX.Y.Z` (immutable) and `vX` (the alias, which moves forward on each release).
- **A published release is not undone.** A defect is fixed with the next patch. What can be reverted is the code, with a normal commit.
- The tags are `vX.Y.Z` and `vX` only: the telemetry collector rejects anything else (`vX.Y`, a pre-release, a sha). Pre-releases (`-dev.N`) of the *packages* (section 6) are a different thing and live in the consumers' repositories.
- Every step that runs the suite, builds the tree or changes git is gated by `dry_run`, and the job holds only `contents: write` and `checks: read`; the release token is used for the checkout and nowhere else (gates RA5 and RA10).

### 8.7 The push credential: the release GitHub App

`release.yml` pushes commits that touch `.github/workflows`, which `GITHUB_TOKEN` cannot do. The credential is a token of the **release GitHub App**
(`actions/create-github-app-token`): one hour, this repository only, `contents: write` + `workflows: write`, revoked when the job ends.
No person owns it: a suspended or departed account does not stop a release. A personal token (`RELEASE_TOKEN`) must **not** come back (gate RA10).

| Piece | Where | Note |
|---|---|---|
| The App (`Nextep-xyz` → Settings → Developer settings → GitHub Apps) | Organization | Installed **only** on this repository. Permissions: Contents RW, Workflows RW, Metadata R. Webhook off. Keep at least two organization owners |
| `RELEASE_APP_ID` | Repository **variable** | Not a secret |
| `RELEASE_APP_PRIVATE_KEY` | Repository **secret** | The only long-lived secret of the release. Rotate it: *App → Credentials → Key pairs → Generate*, then `Get-Content <key>.pem -Raw \| gh secret set RELEASE_APP_PRIVATE_KEY`, run a `dry_run`, delete the old key in the App and the `.pem` from disk. Rotation date: write it here when you do it |

Errors of the first step (`Mint the release token`): `Not Found` = the App is not installed on this repository; `A JSON web token could not be decoded` = the key is
malformed or from another App; `Resource not accessible by integration` = the App lacks `workflows: write`.


## 9. Packages without a registry (`lego-node-ci` and `lego-package-release`)

A public repository of npm packages can distribute them as the **tarball of a GitHub Release**: no registry, no cloud, no OIDC role, no stored token. Two workflows, both named `lego-*` and neither `lego-aws-*` (they hold no cloud credentials; the gates treat that name
as the *cloud-free family*, `test/gates/cloud-free.bats`). Pin them by tag (`@v1` or `@vX.Y.Z`), never `@main`. Their file names and job names are irreversible, like the others.

### 9.1 `lego-node-ci`: the CI of the repository

Contract: [`contracts/lego-node-ci.contract.yml`](../contracts/lego-node-ci.contract.yml). Caller: [`test/sandbox/callers/node-ci.yml`](../test/sandbox/callers/node-ci.yml).

One job, **`ci`** (permissions `contents: read`): immutable install (`setup-project`, pnpm, no registry login), `pnpm test`, `pnpm typecheck`. Optional input `node-version` (default `22`). The repository must declare its pnpm version in `packageManager`.

- The caller fires it on `pull_request` and on `push` to `main`. **Never `pull_request_target`**: it would run the code of a pull request with the permissions of the base (gate CF-CALLER).
- **Optional secret `INTERNAL_DENYLIST`** (the list of internal names for the public-names gate of a public repository). It reaches **only** the `env:` of the test step, and every name in it is masked before the tests run. Pass it **by name** (`secrets: { INTERNAL_DENYLIST: ${{ secrets.INTERNAL_DENYLIST }} }`), never with `secrets: inherit` (gate CF-CALLER).
  It is the only secret of the family, taken by `lego-node-ci` and `lego-package-release` and by no other workflow (gate CF-SEC; an amendment of G17, see `SPEC.md` section 0).
- `GATE_FORK_PR` is derived from the event (`'true'` for a pull request from a fork, `'false'` otherwise), so a gate that demands the denylist can skip that demand for a fork: a fork pull request never receives secrets. Without the secret **and** not a fork, the public-names gate of the consumer is expected to fail: that is the point.
- **What the caller decides:** the job id of the caller is part of the required check (`<job-id> / ci`, for example `checks / ci`). Until that check is **required** in the ruleset of `main`, the tests run and block nothing.

### 9.2 `lego-package-release`: a Release per version tag

Contract: [`contracts/lego-package-release.contract.yml`](../contracts/lego-package-release.contract.yml). Caller: [`test/sandbox/callers/package-release.yml`](../test/sandbox/callers/package-release.yml).
Inputs: `tag-prefix` (required, for example `shop-lib-v`), `package-dir` (default `.`), `node-version` (default `22`). No token input (gate CF-SEC). One optional secret, `INTERNAL_DENYLIST`, below.

Two jobs, names irreversible:

| Job | Permissions | Does |
|---|---|---|
| `gate` | `contents: read` | Checks the inputs and that the tag is `<tag-prefix>X.Y.Z` **and equals** the `version` of `package.json` (it names both values and the tag it expected); installs; runs `pnpm test`; runs **one** `npm pack`; reviews **that tarball** (no `publishConfig`, no 12-digit account id, no ARN with an account; findings name file and line, never the value); computes its `.sha256`; uploads both as an artifact |
| `release` | `contents: write` (the only write of the run) | Does **not** check out and runs **no** code of the repository: downloads the artifact, checks that its digest is the one the gate computed (it travels apart, as a job output), **refuses if the Release already exists** (no `--clobber`, ever), creates the Release with the `.tgz` and the `.sha256`, then downloads both assets again and compares the digest |

- **The bytes published are the bytes reviewed.** The tarball is built once, in the gate, and never rebuilt. Because the `release` job runs nothing of the repository, **`prepack` and every lifecycle script run in the gate**, which holds no write permission and no token: a package that builds in `prepack` works (unlike section 6.5, where a registry token is in play).
  `npm pack` is used, not `pnpm pack`: a `workspace:` dependency is not rewritten.
- Only a stable version (`X.Y.Z`) is released; any suffix is refused.
- **The token** is the `GITHUB_TOKEN` of the run. It is read in one place: the `env:` of the step of the `package-release-publish` composite, which only the `release` job uses (gate CF-TOKEN). The script masks it first, hands it to `gh` through the environment only, and never prints or traces it (gate CF-NOREWRITE).
- **Optional secret `INTERNAL_DENYLIST`**, the same one `lego-node-ci` takes. The `gate` job runs `pnpm test`, and the tests of a public repository include its public-names gate, which in CI **fails closed** without the list. A caller of a public repository passes it **by name** to the release caller too, exactly as in its CI caller. It reaches only the `env:` of the test step of the `gate` job (masked name by name); the `release` job never sees it. `GATE_FORK_PR` is not set: a tag push has no fork to excuse. *Added after `v1.5.1`: with `v1.5.1` the first real release of a repository whose tests need the list failed in the `gate` job, before anything was created.*
- **One release per tag at a time**: `concurrency` group `package-release-<tag>`, `cancel-in-progress: false`.
- A Release created with `GITHUB_TOKEN` does not trigger other workflows (a `release:` event); do not hang automation on it.

**Consuming a release:** download both assets, `sha256sum --check <file>.tgz.sha256`, then `npm install ./<file>.tgz` (or the pnpm equivalent).

### 9.3 What the caller decides (the workflows cannot)

1. **A ruleset of tags**: only maintainers can create `<tag-prefix>*`; nobody can update or delete one. Whoever can push the tag starts a release, and a tag that moves would point a Release at other code.
2. **The permissions of the caller's job**: `contents: write` for `lego-package-release` (the callee's `release` job cannot hold more than the caller grants) and `contents: read` for `lego-node-ci`. No `id-token` anywhere (gate CF-CALLER).
3. **The triggers**: the release caller fires **only** on `push.tags`. The CI caller on `pull_request` and `push`.
4. **`checks / ci` as a required status check** of `main`, and a ruleset of `main` that requires the pull request. Without them the CI is advice.
5. The secret `INTERNAL_DENYLIST`, if the public-names gate is used, **passed by name to both callers** (CI and release): a release caller that omits it fails in the `gate` job.

### 9.4 Reading a failure

| Message (fragment) | Meaning | Action |
|---|---|---|
| `tag '…' does not match the package.json version '…'` | The tag and the version differ; the message names the tag it expected | Fix the version or the tag. **A tag that already exists is not moved**: delete it as a maintainer and push the right one, or bump the version |
| `sets publishConfig` | The tarball's `package.json` carries `publishConfig` | Remove it: where a package is published is decided by the workflow |
| `holds a 12-digit number that may be a cloud account id` / `holds an ARN with an account id` | The tarball holds something that looks like an account | Remove it from what the package ships (`files`); the message names file and line, never the value |
| `the Release '…' already exists` | A published Release is never rewritten | Bump the version. A re-run after a successful release always ends here, harmlessly |
| `could not tell whether the Release '…' exists` | The API answered something other than "release not found" (permissions, outage) | Re-run the `release` job; nothing was created |
| `is not the one the gate computed` | The artifact changed between the jobs | Re-run the whole workflow; nothing was released |
| `does not hold the reviewed bytes` | After creating it, the Release's assets differ from the reviewed ones | **Do not use that Release.** Delete it by hand as a maintainer and release a new version |
| The package's public-names gate says its denylist is not configured, in the `gate` job (`INTERNAL_DENYLIST` is not set) | The release caller does not pass `INTERNAL_DENYLIST`, or the secret does not exist | Add `secrets: { INTERNAL_DENYLIST: ${{ secrets.INTERNAL_DENYLIST }} }` to the release caller. Nothing was released; the tag still points at the old caller, so delete it as a maintainer and push it again on the fixed commit |
| `pack: expected exactly one .tgz` / `holds no file besides package.json` | The pack produced none or several, or an empty package | Check `files` and the `prepack` of the package |

### 9.5 NOT VERIFIED

Written from the documentation and verified with `gh`, `npm` and `pnpm` fakes and the gates.

**Verified on GitHub:** the `env:` of a step that uses a composite (`INTERNAL_DENYLIST` and `GATE_FORK_PR` in `lego-node-ci`) reaches the steps inside it (a pull request run of a public consumer: the test step received the masked, non-empty list and the public-names gate, which fails closed without it, passed). The first real release attempt (`v1.5.1`) failed in the `gate` job because that version took no `INTERNAL_DENYLIST`; the `release` job never ran, so what follows is still untested on GitHub:

- The behaviour of `actions/upload-artifact` and `actions/download-artifact` at the pinned versions with a directory artifact, and that the files land at the root of the download path.
- The wording `release not found` of `gh release view` across `gh` versions (the script refuses to continue on anything else), and `gh release create --verify-tag` with `GITHUB_TOKEN`.
- That `contents: write` alone is enough for `gh release view/create/download` on the repository.
- A caller that passes `INTERNAL_DENYLIST` empty (the secret does not exist) and a fork pull request end to end.

## 10. Publishing an image by tag (`lego-aws-image-publish`, since v1.6.0)

For a repository that **distributes an image**: the consumer pins the exact version and the digest. `docs/specs/imagen-por-tag/SPEC.md` is the design.

### 10.1 What it does

One job, `publish`, on the push of a tag `<tag-prefix>X.Y.Z` (default prefix `v`):

1. checks out the repository and **validates** the inputs and the tag (no credentials yet): event `push` of a tag, tag `<prefix>X.Y.Z`, relative `dockerfile`/`docker-context` that exist, a `platform` of `linux/amd64` or `linux/arm64`, a role ARN that looks like one;
2. assumes the publishing role through OIDC and logs in to ECR;
3. builds with `scripts/build-push-image.sh` and pushes `<registry>/<ecr-repository>:X.Y.Z`. **Never `latest`.** If that tag already exists in ECR nothing is rebuilt (tags are immutable): the run goes on with the existing image, so a re-run after a partial failure is safe;
4. reads the **digest** with `aws ecr describe-images --output json`, validates it (`sha256:` + 64 hex) and writes `version`, `image` and `digest` to the job outputs and to the run summary, ready to paste into the consumer.

### 10.2 The caller and the barrier

The caller is a few lines (`test/sandbox/callers/image-publish.yml`): `on.push.tags`, `permissions: { id-token: write, contents: read }`, the reusable **pinned by an exact tag** (`@v1.6.0`: the role's `job_workflow_ref` names it) and `role-arn: ${{ vars.<NAME> }}`. What the workflow cannot decide:

1. **A ruleset of tags** in the consuming repository: only maintainers create `<tag-prefix>*`; nobody moves or deletes one.
2. **The role** (`docs/iam/image-publish-*.example.json`), created by hand **once**, outside this pipeline. Its trust policy pins the workflow file at the exact tag and the repository's version tags.
3. **The ECR repository** with `IMMUTABLE` tags and scan on push. This workflow does not create it and cannot change it.

### 10.3 What the consumer does with the result

It pins `version` and `digest` in a versioned file of its own repository (a pull request that changes it is how it upgrades) and deploys through its own pipeline. This workflow deploys nothing and does not trigger anyone.

### 10.4 Reading a failure

| Message (fragment) | Meaning | Action |
|---|---|---|
| `runs only on the push of a version tag` | The run was not a tag push | Push the tag; a branch, a pull request or a manual run is not a release |
| `tag '…' is not <tag-prefix><X.Y.Z>` / `does not start with the tag-prefix` | The tag does not have the shape or the prefix | Use `vX.Y.Z` (or the configured prefix); a leading zero or a suffix is refused |
| `input 'role-arn' is not the ARN of an IAM role` | The role ARN is a literal or the variable is empty | Pass `${{ vars.<NAME> }}`; the value is never printed |
| `dockerfile '…' does not exist in the checkout` | A typo in the path | Fix the input; nothing was assumed yet |
| `cannot check whether '…' exists in ECR` | ECR answered something other than "not found" (permissions, outage) | Check the role policy; nothing was built |
| `ECR returned no valid digest` | `describe-images` returned no digest for the tag | Re-run; if it persists, the push did not complete |
| `AccessDenied` on the role | The trust policy does not match the workflow tag, the repository or the tag | Compare `job_workflow_ref` and `sub` with the example |

### 10.5 NOT VERIFIED

Written from the documentation and verified with `aws` and `docker` fakes and the gates. **Not run against a real account:** the exact ECR action set of the role, `job_workflow_ref` as an IAM condition (ADR 0001), `aws-actions/amazon-ecr-login` followed by `docker build`/`push` on `ubuntu-latest` with this workflow, `--platform` with the classic builder, and the content of the run summary.

## 11. Evidence of the `@nextep/*` packages in the run summary (`packages-evidence`, since v1.7.0)

Teams keep compliance evidence as a **screenshot of the run summary**. `lego-node-ci` (job `ci`) and `lego-aws-cicd` (job `quality-and-security-gate`) end with a step, **Packages evidence**, that writes one block to `GITHUB_STEP_SUMMARY`: which `@nextep/*` packages the repository uses, where they come from, and whether the validations that ran against them passed. It is built by the composite `nextep-packages-evidence` and `scripts/packages-evidence.sh`; the gates are `PE-*` in `test/gates/packages-evidence.bats`.

### 11.1 The rule: it is honest or it is nothing

There is **no fixed "all OK" text anywhere**. The step runs with `always()` right after the validation, so it is written when the validation **failed or was skipped**; the result it prints is `steps.<id>.outcome` of the real validation steps (`Tests`, `Typecheck` in `lego-node-ci`; `Quality gate` in `lego-aws-cicd`), passed in as `<label>=<outcome>` lines. Gate `PE-OUTCOME` fails the build if a line is a literal, names a step that does not exist or runs later, or if a validation step of the job is left out of the list.

The headline is **✅ VERIFIED** only when at least one package is evidenced, every row is green, the guardrails binary listed rules and every validation passed. Otherwise:

| Headline | When |
|---|---|
| `❌ FAILED` | any package row, guardrails row or validation is red (failure, cancelled, an unknown outcome, **or no validation reported to the block**) |
| `⏭️ INCOMPLETE` | everything checked is green but a validation did not run (`skipped`) |
| `n/a` | the repository declares no `@nextep/*` dependency, or only in-repo `workspace:` ones. **Nothing green is printed**: a passing validation is shown as `➖ passed (no packages to evidence)`, a failing one is still `❌` |
| `❌ COULD NOT BE GENERATED` | the script itself broke (for example `yq` missing); the block says to treat the run as having **no** package evidence |

The step **never fails the job** (`continue-on-error` is forbidden outside reporting by gate G-COE; the script simply exits 0 and writes the red block plus a `::warning::`). A report must not turn a good CI red nor hide a red one. A red evidence block on a green job is intentional: it is what the screenshot must show.

### 11.2 What the block contains

1. **Header**: repository, short commit, ref, UTC time, a link to the run **and attempt**, and the platform code that ran, as `<repository>@<ref>` of the composite itself (`github.action_repository` and `github.action_ref`, for example `example-org/platform@<sha>`: a release pins the composite by commit, so this is the exact commit of the platform). When the runner does not give either value the row says `not available`; it never prints `unknown`.
2. **Packages**: one row per `@nextep/*` entry in `dependencies`, `devDependencies` and `optionalDependencies` of **every `package.json` found on disk** under each `install-dirs` root (`node_modules`, `.git` and `cdk.out` are skipped; there is no list of packages anywhere), resolved in the lockfile of that root (`pnpm-lock.yaml` or `package-lock.json`, as `package-manager` says). Columns: package, where it is declared, resolved version, origin (the tarball URL), integrity, whether the declared spec is exact, status. Peer dependencies are not listed (a range there is the point of a peer).
   A row is `❌` when: the spec is a range, tag, git or `file:` spec (only `X.Y.Z` or a GitHub Release URL is exact); the root has **no lockfile** (or it cannot be read); the package is not in it; its origin is not `https://github.com/<owner>/<repo>/releases/download/<tag>/<file>.tgz`; or the lockfile holds no integrity. A `workspace:` dependency is `➖` (in-repo, not a Release). The integrity is abbreviated for the screenshot; the full value is in the lockfile of the commit shown.
3. **Guardrails rules**: for `@nextep/cdk-guardrails` the script runs `nextep-guardrails --list-rules` **from the installed package** (`<dir>/node_modules/.bin/…`, offline, with an empty environment, 60 s timeout, never through `npx`/`pnpm exec`) and prints how many rules there are and their ids. Only strings shaped like a rule id reach the summary. Not installed, non-zero exit or no rules is `❌`.
4. **Validations**: the real outcome per check: `✅ passed`, `❌ FAILED`, `❌ cancelled`, `⏭️ did not run`.

### 11.3 Configuring it

On by default; nothing to change in a caller. Switch it off with `packages-evidence: false` (a boolean, in the workflow and in the contract). It needs no permission, no secret and no network beyond what the CI already does; the job's `permissions` are unchanged. `lego-aws-cicd` writes it in the gate job right before the end stamp (gate T9 keeps that stamp as the last step), so the few seconds of the block count in the gate's duration sent to telemetry.

Everything printed that comes from the repository (names, specs, URLs) goes inside a code span with backticks and pipes neutralised, so a crafted `package.json` cannot reshape the table.

### 11.4 Reading a red block

| You see | Meaning | Action |
|---|---|---|
| `not an exact version` | the spec in `package.json` is `^`, `~`, `latest`, a git ref… | Pin the Release URL or `X.Y.Z` |
| `no lockfile (<root>/pnpm-lock.yaml)` | the root has no lockfile for the configured package manager | Commit it; an immutable install needs it anyway |
| `not found in the lockfile` | the lockfile does not resolve the dependency for that `package.json` | Reinstall and commit the lockfile |
| `origin is not a GitHub Release URL` | the tarball comes from somewhere else (a mirror, a registry, a branch archive) | Point the dependency at the Release asset, or accept that this package is not Release-distributed (see 11.5) |
| `not installed: ./node_modules/.bin/nextep-guardrails does not exist` | the install did not run or failed before this step | Fix the install; the validations row will say the same |
| `❌ No validation outcome was reported` | a caller of the composite wired no validation (a defect of the workflow, gate `PE-OUTCOME`) | Fix the workflow |

### 11.5 Limits and NOT VERIFIED

- **A package installed from a registry** (for example CodeArtifact, `registry-scope`) has no Release URL: its row is `❌ origin is not a GitHub Release URL`. That is the strict reading of "distributed as a Release"; relaxing it for registry-served packages is a decision for the maintainers, not a default.
- The gate job of `lego-aws-cicd` and the gate job of `lego-aws-environment-deploy` (since `v2.0.0`, section 12) carry it; the deploy jobs do not.
- A screenshot of a summary is evidence of what the run printed, not a signed attestation of the packages.
- **Not exercised on GitHub.** Verified with fixtures that are the real output of `pnpm` 10 (lockfile v9) and `npm` 9 for a tarball dependency, a fake `nextep-guardrails`, and the gates in red. The Platform row: `github.job_workflow_ref` was read first and came out **empty in a real run** (it is a claim of the OIDC token, not a property of the `github` context): **verified in negative**, so it is no longer a source (gate `PE-PLATFORM`). The new source, `github.action_repository` + `github.action_ref` of the composite, is **not verified until a real run**; if the ref arrives empty the row says `not available` (honest, not wrong) and exposing the tag from the reusable becomes its own spec. Open: that `yq` (mikefarah v4) is on `ubuntu-latest` as the script assumes; the rendering of the block in the run summary; and the real output format of `nextep-guardrails --list-rules` (the parser takes the first token of each line as the rule id and ignores lines that are not shaped like one).

### 11.6 Declaring the kind of each root (`root-kinds`, not released yet: additive, a minor version)

Without it the block only **discovers** what the repository declares, so it cannot tell "this kind of repository needs no package" from "someone forgot the one the standard asks for", and a repository that is an app **and** a CDK app (`install-dirs: ".,infra"`) is treated as one thing. `root-kinds` is an optional input of `lego-node-ci` and `lego-aws-cicd`: a JSON object in a string, as `branch-map`, that gives each root its kind.

```yaml
jobs:
  cicd:
    uses: example-org/nextep-platform-workflows/.github/workflows/lego-aws-cicd.yml@v2
    with:
      install-dirs: ".,infra"
      root-kinds: '{".":"backend","infra":"iac"}'
```

- **Keys** are relative paths with the rules of `install-dirs` (no `..`, no absolute path, no backslash, no glob, no trailing `/`); `.` is always valid (a Python repository does not list it in `install-dirs`). **Values** are a closed vocabulary: `iac`, `backend`, `frontend`, `platform` (internal tooling). Anything else, or a value that is not a JSON object, **fails the job** naming the input: it is a defect of the configuration, not something to report. Convention: a backend or a frontend declares **two** roots, its own and `infra` as `iac`.
- **Policy**: `contracts/package-profiles.yml` lists, per kind, the `@nextep/*` packages that are required. It travels with the tag of the platform (no network). Today only `iac` requires one, `@nextep/cdk-guardrails`; `backend`, `frontend` and `platform` say `required: []` **on purpose** (no package is defined for them yet, and the block says so). Adding a package to a list changes the verdict of **every** consumer of that kind: a reviewed change, with evidence of adoption.
- **What changes in the block**: it is organised **by kind**. Each declared root is a section `### <kind> · <root>` with, first, **what the kind requires** (one row per required package: `✅ declared and resolved in the lockfile` or the reason it is red), then the **packages that root declares** (version, origin, integrity, status, with its own count of problems) and the **guardrails rules** of its installed package. A kind the repository does not declare has no section (a backend repository never shows `frontend`); a declared kind that requires nothing shows one line, `➖ no packages are defined for this kind`, and no empty table. Each `package.json` belongs to the **most specific declared root** (`infra/package.json` is `infra`, not `.`, so nothing is counted twice) and one outside every declared root is not counted (the header says how many). A directory with `cdk.json` or `aws-cdk-lib` that is not declared `iac` is red as an **undeclared iac root**: declaring `frontend` does not dodge the IaC standard.
- **Verdict**: `❌ FAILED` if a required package is missing, declared with a problem, only an in-repo package or not installed, or if an IaC root is undeclared, plus every red of section 11.1. `✅ VERIFIED` only with every required package evidenced and everything else green. When **every** declared kind requires nothing, the headline is `n/a` with the reason (`kind(s) frontend define no required packages`), never a tick, even if the repository declares a `@nextep/*` package nobody asked for. A missing required package **marks the block red; the job still goes on** (the mode that fails the build is a separate decision).
- **Empty (the default)** is the evidence of v1.7.0 byte for byte: a caller that does not use it changes nothing.

| You see | Meaning | Action |
|---|---|---|
| `input 'root-kinds' ...` as an error of the job | the value is not a JSON object, a root is not a valid path or a kind is not in the vocabulary | Fix the caller |
| `required by kind iac and not declared` | the root has no `@nextep/cdk-guardrails` in any of its manifests | Add the dependency (Release URL) and reinstall |
| `undeclared iac root` | a directory has CDK files and is not declared `iac` | Declare it `iac` (or the root that contains it) in `root-kinds` |
| `not installed: <root>/node_modules does not exist` | the package is declared but the root was not installed | Add the root to `install-dirs` |


## 12. The packages policy by environment (`v2.0.0`)

Until `v1` the packages evidence (section 11) only **reported**: a repository with no `@nextep/*` package and no `root-kinds` got an `n/a` and was deployed in green. From `v2.0.0`
`lego-aws-cicd` and `lego-aws-environment-deploy` **demand** it, according to the environment they deploy to. There is no input that switches it off or lowers it (the gates
`EN-NOKNOB` and `EN-WIRE` keep it that way): the mode comes from the `environment` input and from nothing else.

### 12.1 The rule

The **target environment** is the input `environment` (`dev`, `stg` or `prod`), independent of `run-deploy`: a pull request of `lego-aws-cicd` with `environment: dev` is judged in dev
mode, so the required check blocks the merge before the push to `develop`. The mode is decided in ONE place, `scripts/lib/enforcement.sh`: `dev` and `stg` are `enforce`, `prod` is `warn`,
and **anything else (an empty value, `Prod`, `production`) is `enforce`**: what is unknown never relaxes the policy.

| Finding | `dev` | `stg` | `prod` |
|---|---|---|---|
| **PF-1** no `root-kinds` (the repository has not opted in) | blocks | blocks | warns |
| **PF-2** an `install-dirs` root with no declared kind | blocks | blocks | warns |
| **PF-3** a package required by the kind is missing | blocks | blocks | warns |
| **PF-4** a root with CDK files that is not declared `iac` | blocks | blocks | warns |
| **PF-5** the package guard is red (plugin, Jest, CLI, or the package cannot list its rules) | blocks | blocks | warns |
| **PF-6** an `iac` root that is not installed (no lockfile or no `node_modules`) | blocks | blocks | warns |
| **PF-7** `guardrails-command` missing or that did not run, in a repository with an IaC root | blocks | blocks | warns |
| **PF-8** a `@nextep/*` package in use below its `min_version` (section 12.5) | blocks | blocks | warns |
| **PF-9** a `@nextep/*` package in use below its `recommended_version` (and at or above the minimum) | warns | warns | warns |

- **Blocks** means the `quality-and-security-gate` job fails, so `database-migration` and `deploy`/`infra-deploy` do not start (the behaviour of a red gate). **Warns** means a `::warning::`,
  a section `### Package policy ⚠️ not blocking in prod` in the summary, and exit 0: the delivery, a hotfix and a **rollback by `image-tag`** included, is never held back by it.
  PF-9 never blocks in any environment.
- PF-8 and PF-9 apply to **every** `@nextep/*` package the repository uses, required by its kind or not. A package that is not in the catalog is informational.
- What is **not** relaxed in prod: lint, tests, build, scans, the migration and the security guards of the platform. This is only the packages policy.
- The error in dev and stg names the **kind** and the **package** that is missing, and which root caused it (PF-1 lists what every kind requires, generated from `contracts/package-profiles.yml`).

### 12.2 What runs (and where)

In the gate job of both workflows. The **early opt-in check** runs first, right after `validate-inputs` and **before the install, the lint and the tests** (gate `EN-OPTIN`); the rest runs
after the quality gate and before the evidence and the end stamp (the order is a gate, `EN-WIRE`; every step runs with `if: ${{ !cancelled() }}`):

0. **`nextep-packages-optin`** (composite, `scripts/packages-policy.sh` with `POLICY_PHASE=optin`, `v2.1.0`): evaluates **PF-1 and nothing else**, because PF-1 needs only the input `root-kinds`
   and the files on disk. A repository that has not opted in fails in dev and stg **in seconds**, instead of paying for the install, the lint and the tests (about 19 minutes in a real run) to
   learn it; in prod it warns and the run goes on. It is always on (no `if`, no input switches it) and takes its mode from the same function of the environment. The cost is accepted: whoever forgets
   the opt-in does not see the red of their own tests in that run (the fix takes seconds and the next run shows them). The summary section is `### Package opt-in`. The rest of the findings
   (PF-2..PF-9) and the guard stay in the later steps, because they depend on the install and on results. The full policy still reports PF-1 too, so in prod (where the check only warns)
   the final section is complete.
1. **`package-guardrails`** (composite, `scripts/package-guardrails.sh`): runs `guardrails-command` (input, default `make guardrails`: the CLI of `@nextep/cdk-guardrails`) **only when the
   repository has an IaC root** (declared `iac` or detected by CDK files). It maps the result by mode **inside the script**, never with `continue-on-error`: `rc 0` is `pass`; a red guard
   is `fail` (the step fails in dev and stg) or `warn` (exit 0 with a `::warning::` in prod); a command that does not exist is `missing`. The real result is the output `result`
   (`pass | fail | warn | missing | skipped`): the `outcome` of a step that only warns would be `success`.
2. **`nextep-packages-policy`** (composite, `scripts/packages-policy.sh`): reads the verdict of the evidence (`scripts/packages-evidence.sh findings`, the **same** reading of the disk that
   renders the block, so the block and the verdict cannot disagree) plus the result of the guard, and applies the table of 12.1.
3. **`nextep-packages-evidence`** (section 11): now also names the **mode** in a `Mode` row, shows the real result of the guard, and shows a red policy axis as `❌ FAILED` in enforce mode
   and as `⚠️ NOT GREEN (not blocking in prod)` in warn mode. A validation that really failed (lint, tests) is `❌` in every environment.

The mode also reaches **every command of the caller** (lint, test, build, infra, post-deploy) as the variable `NEXTEP_GUARDRAILS_MODE` (`enforce` | `warn`), set by `scripts/run-command.sh`
from `APP_ENV`. `@nextep/cdk-guardrails` `0.3.0` honors it: with `warn` the plugin inside `cdk deploy` and the Jest helper report their `error` rules as warnings and do not break the command, so a
hotfix to prod is not stopped from inside. Exceptions broken on purpose (`NX-EXC-00x`) fail in both modes. A caller cannot pre-set the variable: the platform overrides it.

`lego-aws-environment-deploy` did not have the evidence before: its gate installs the project when there is a `lint-command`, a `test-command` **or** a `root-kinds`, so the policy has
`node_modules` and lockfiles to read.

### 12.3 Reading a ❌ or a ⚠️

| You see | Meaning | Action |
|---|---|---|
| `PF-1 ... has not opted in` (section `Package opt-in`, first step of the gate) | no `root-kinds` | Declare the kind of every root: a back or a front declares two (`{".":"backend","infra":"iac"}`) |
| `PF-2 ... is an install root with no declared kind` | a root of `install-dirs` is not inside any declared root | Declare it in `root-kinds` |
| `PF-3 ... does not declare @nextep/<pkg>` | the root of that kind lacks the package | Add the dependency (Release URL) and reinstall |
| `PF-4 ... has CDK files but is not declared iac` | a CDK app hides under another kind | Declare it `iac` |
| `PF-5 the guardrails check is red` | the guard found a violation, or crashed | Run `make guardrails` locally; fix the rule or declare a dated exception in the package's way |
| `PF-6 ... is not installed` | the root has no lockfile or `node_modules` | Add the root to `install-dirs` |
| `PF-7 ... guard did not run` | `guardrails-command` is empty or the target does not exist | Add the `guardrails` target (or pass the command) in a repository that has an IaC root |
| `PF-8 <pkg> <v> is below the minimum <m>` | the lockfile resolves an old version | Upgrade the package (it also unblocks prod from warning) |
| `PF-9 ... below the recommended` | newer version available | Upgrade when you can; nothing blocks |
| `the policy could not be evaluated` | a malformed `root-kinds`, a missing profile or `yq` | Fix the input; in prod it only warns |

### 12.4 Adopting it in a repository (one PR)

1. Change the caller to `@v2`. **Before**, the trust policy of every cloud role whose `job_workflow_ref` pins the workflow must list `@refs/tags/v2` (**in addition to** `v1`, never instead:
   `v1` stays alive for whoever does not migrate). A deploy that pins `@v2` with the trust policy not updated is **denied**; see `docs/iam/README.md`.
2. Declare `root-kinds` (and `install-dirs` with every root).
3. Give the repository a `guardrails` target (`make guardrails`) or pass `guardrails-command`.
4. Adopt `@nextep/cdk-guardrails` in the `infra/` of the repository, at `0.3.0` or later.

A repository that only deploys `prod` (no `dev` or `stg`) is always in warn mode: for it the policy shows warnings and has no teeth. That is a consequence of "prod never blocks".

### 12.5 The catalog: minimum and recommended version of each package

`contracts/package-profiles.yml` has, next to the kinds, a catalog `packages:` with `min_version` and `recommended_version` (plain `X.Y.Z`, `recommended >= min`) per package. It is read
**only** from there: it travels with the tag (no network, reproducible), and no input overrides it. It is compared with the version **resolved in the lockfile**; a version that cannot be
compared (a prerelease, a URL) is PF-8 (fail-closed); an in-repo (`workspace`) package is skipped. The gate `RK-PROFILES` checks the file.

**Releasing a package so the repositories that use it find out, without touching them** (two releases: the package and the platform):

- [ ] 1. Release the package in its repository (its own flow, unchanged).
- [ ] 2. PR in this repository: raise `recommended_version` (and `min_version` only to **force** an upgrade), with the evidence of why. It is a reviewed change.
- [ ] 3. Release this repository (`release.yml`, `dry_run` first): the catalog is a data contract, so it counts as surface.
- [ ] 4. On their next run, every repository on `@v2` shows `⚠️` below `recommended_version` in all environments, and `❌` in dev and stg below `min_version`.

Raising `min_version` puts **every** repository below it in red in dev and stg **without that repository having changed anything**; a published release is not undone, it is fixed with the next
one. The normal push is `recommended_version`; `min_version` is reserved for forcing.

### 12.6 What it does not do

- It defines no package for `backend`, `frontend` or `platform` (they stay `required: []`; a package joins a list with evidence of adoption).
- `lego-node-ci`, `lego-package-release`, `lego-aws-package-publish` and `lego-aws-image-publish` have no environment and stay in report mode.
- A defect of pinning in a package nobody requires (a range, an origin that is not a Release) is red in the block but is **not** a finding of the policy.
- A `Makefile` can reassign `NEXTEP_GUARDRAILS_MODE` inside its own recipe. The independent net is the guard step: the platform runs it and maps the result with its own mode.

### 12.7 NOT VERIFIED

- **Not exercised on GitHub.** Everything is verified with fixtures and fake binaries (bats and gates in red). The first real run of a caller on `@v2` is the check: the `Mode` row, the annotations,
  the table in the summary, and that a red guard in dev stops the migration and the deploy.
- The behaviour of GitHub with more than 10 `::warning::` annotations in a step (the table of the summary is the complete list).
- That `make guardrails` of a real repository runs offline on `ubuntu-latest`.
- That `yq` is on the runner (inherited from the evidence).
- The trust policies of the cloud accounts that pin `job_workflow_ref` to `@refs/tags/v1` have not been inventoried by this repository.
- The warn mode of prod cannot be exercised safely with a real deploy: it is covered by the tests until the first real deploy to prod.

## 13. Propagating a release to the repositories that consume it (`lego-engine-notify` and `lego-engine-sync`)

For a component that one repository **produces** (an image in ECR, one `X.Y.Z` tag per release) and others **consume** by pinning `version` + `digest` in a file of their
own. `docs/specs/propagacion-de-releases/SPEC.md` is the design; this section is how to adopt and operate it.

### 13.1 What happens

```
producer: tag vX.Y.Z -> publishes the image -> job `notify` (lego-engine-notify)
   reads consumers.yml, mints a GitHub App token limited to those repositories (Actions: write only)
   -> `gh workflow run engine-sync.yml --ref <ref> -f released-version=X.Y.Z` in each consumer
consumer: engine-sync.yml (workflow_dispatch, plus a daily schedule) -> lego-engine-sync
   resolve  read-only role -> describe-images -> the highest tag that is exactly X.Y.Z (not excluded) -> {version, digest}
   verify   rewrites the two values of the data file and runs `verify-command` (only when something changed)
   commit   rewrites again on a clean checkout, commits `chore: Bump the engine to X.Y.Z` to ONE branch and dispatches the deploy workflow
```

- **The notification is only an alarm clock.** The consumer never takes a version or a digest from the event: it reads them from ECR with its own role. `released-version` is informational.
- **"Latest" is not an alias.** ECR tags are immutable and `latest` is never pushed: latest means the highest `X.Y.Z`, resolved to a concrete version and digest and **written to git** on every sync.
- **Decisions** (job summary and output `decision`): `noop` (the pin is already the latest), `bumped`, `held` (a version above the chosen one exists but is in `exclude-versions`) and `refused-downgrade` (the latest in ECR is lower than the pin: the run fails and touches nothing; going back is a human decision).
- **The ring is the caller's.** `branch` has no default; the reusable neither forbids nor configures any environment. Start with the ring that integrates (for example `develop`); extending it to another ring is another caller, another role and another deploy lane, decided that day.

### 13.2 Adopting it as a consumer (checklist)

1. **A data file** with exactly one `version: 'X.Y.Z'` and exactly one `digest: 'sha256:<64 hex>'`. Only those two values are rewritten; with 0 or 2 matches the run fails with the file intact.
2. **A command that validates the pin** (`verify-command`, for example `make infra-test`). It is required: there is no "no gate". It runs with the pin already rewritten and a failure means nothing is committed.
3. **A deploy workflow that accepts `workflow_dispatch`** and deploys on that event (`run-deploy` true for it). The sync dispatches it on the ring with the token of the run.
4. **A read-only role** (`docs/iam/engine-sync-read-*.example.json`): `ecr:DescribeImages` on the repository of the component; trust policy on the workflow at the exact tag and on the ring's branch. Its ARN goes in a repository variable.
5. **A caller `engine-sync.yml`** (`test/sandbox/callers/engine-sync.yml`): `workflow_dispatch` (input `released-version`) and `schedule` (inside the power window of the environment, if it has one), `permissions: { id-token: write, contents: write, actions: write }`, the reusable pinned by an **exact tag**, `branch` explicit, `role-arn: ${{ vars.<NAME> }}`. The file name is irreversible: the registry of the producer references it.
6. **An entry in the `consumers.yml` of the producer** (a pull request there) and the GitHub App installed in the consumer repository.

A consumer with a frozen audit window does **not** do 5 and 6.

**A consumer whose root is not Node** (for example a Python repository whose `package.json` lives in `infra/` and has no `packageManager` field) must pass `pnpm-version` in the caller, next to `install-dirs`: `pnpm-version: "10.0.0"`. Empty means "the `packageManager` field of the `package.json` of the **root**", which such a repository does not have, so without it the `verify` job fails in `setup-project` before the gate of the consumer runs (the input exists since `v2.3.0`; `v2.2.0` omitted it). The value is numeric (`10`, `10.4` or `10.4.1`); a tag such as `latest`, a range, a URL or a package spec is refused up front with `input 'pnpm-version' must be empty … or a numeric pnpm version`. The same rule applies to `lego-aws-cicd` and `lego-aws-environment-deploy`.

If `verify-command` needs private packages, pass the five `registry-*`/`codeartifact-*` inputs (all or none, from `vars`) and list `lego-engine-sync.yml` in the trust policy of the **registry-read** role (`docs/iam/README.md`). The `verify` job holds `id-token` only for that login.

### 13.3 Adopting it as a producer

The caller (`test/sandbox/callers/engine-notify.yml`): after the job that publishes the image, a job `notify` with `needs: [<publish job>]` (never `always()`: a failed publication notifies nobody), `permissions: { contents: read }`, `released-version` from the output `version` of the publication, `app-id: ${{ vars.<NAME> }}` and `app-private-key: ${{ secrets.<NAME> }}` **by name** (never `secrets: inherit`).

`consumers.yml` (any path, validated before a token exists):

```yaml
consumers:
  - repo: example-org/consumer-a
    workflow: engine-sync.yml
    ref: develop
```

At least one entry; every `repo` of the producer's own organization (a token cannot reach another one); no duplicates; `workflow` is a file name without a path.

**The GitHub App** is created by a person, once (never by a pipeline):

1. In the organization settings, Developer settings → GitHub Apps → New: webhook **off**, repository permissions **Actions: Read and write** and **Metadata: Read-only**, nothing else; at least two owners with access to it.
2. Install it **only** in the producer and the consumer repositories.
3. Store the id and the key in the **producer** (PowerShell; the key is read from the downloaded `.pem` and never pasted into a chat or a log):

```powershell
gh variable set ENGINE_NOTIFY_APP_ID --repo <org>/<producer> --body "<app-id>"
Get-Content -Raw .\<downloaded-key>.pem | gh secret set ENGINE_NOTIFY_APP_PRIVATE_KEY --repo <org>/<producer>
```

4. Write the date of the next rotation of the key in the producer's runbook. Rotating = generate a new key in the App, `gh secret set` again, delete the old key.

### 13.4 Rollback of a bad release (and why it does not undo itself)

One commit in the consumer that (a) reverts the data file to the good version and (b) adds the bad one to `exclude-versions` in `engine-sync.yml`. Without (b) the next run resolves the highest version again and re-applies it. The migrations the component ran on start are **not** reverted by lowering the image.

### 13.5 Reading a failure

| Message (fragment) | Meaning | Action |
|---|---|---|
| `input 'branch' is required` / `the checkout is on '…', not on the branch '…'` | The ring is empty or the checkout is somewhere else | Set `branch` in the caller; nothing was read from AWS |
| `no candidate version in ECR repository` | No image has a tag that is exactly `X.Y.Z` (or all are excluded) | Check the tags and `exclude-versions` |
| `refused downgrade: the latest version in ECR (…) is lower than the current one (…)` | The pin is ahead of ECR | Decide by hand (§13.4); the run touched nothing |
| `data-file '…': expected exactly one "version: …" value, found N` | The file does not meet the contract | Leave one line per value |
| `input 'pnpm-version' must be empty (the packageManager field of package.json) or a numeric pnpm version` | The caller passed a tag, a range, a URL or a package spec | Pass `10`, `10.4` or `10.4.1`; nothing was installed |
| `No pnpm version is specified` (from `pnpm/action-setup`, in `verify`) | Root without `packageManager` and no `pnpm-version` in the caller (a Python-root consumer on `v2.2.0`) | Pass `pnpm-version` and pin `v2.3.0` or later |
| `'verify-command' failed` | The gate of the consumer is red on the new pin | Nothing was committed; fix the consumer or exclude the version |
| `could not read the images of '…' from ECR` | Permissions, region or outage (the cause is shown without ARNs or accounts) | Check the role policy and its trust policy |
| `could not push the commit to '…'` | The branch moved, or it is protected | Re-run; with branch protection the bot needs a bypass (a pull request flow is another spec) |
| `could not dispatch '…'` | The deploy workflow has no `workflow_dispatch` or the token lacks `actions: write` | Add the trigger; check the caller's permissions |
| `N consumer(s) could not be notified` | A consumer has no `engine-sync.yml` caller yet, or the App is not installed there | The release is already published; fix the consumer and re-run the `notify` job. The reconciler of each consumer covers the gap meanwhile |
| `belongs to another organization` / `duplicate repository` / `no consumers` | `consumers.yml` is invalid | Fix the registry; no token was minted |

### 13.6 NOT VERIFIED

Written from the documentation and verified with `aws`, `gh` and `git` fakes and the gates. **Not run against GitHub or a real account:** that a `workflow_dispatch` created with the token of the run triggers a run of the deploy workflow, the effective scope of `permission-actions` of the App token, the `repositories:` format of `actions/create-github-app-token` with several names, `job_workflow_ref` as an IAM condition (ADR 0001), that the digest of the OCI index in `describe-images` is the one `lego-aws-image-publish` emits and that Fargate resolves it, and that `actions/checkout` with `ref: <branch>` leaves the checkout on that branch with a shallow clone.

## 14. The evidence checklist at the top of the gate summary (`lego-aws-cicd` and `lego-aws-environment-deploy`)

The summary of the `quality-and-security-gate` job starts with a short checklist that answers "did this run meet the standard?" in one screenshot, and keeps everything that used to be printed (opt-in, policy, package tables, the output of the repository's guard command) collapsed below it. It is controlled by the same input as the packages evidence, `packages-evidence` (boolean, default `true`); there is no second input.

### 14.1 What the reader sees

```
## NEXTEP delivery evidence: ✅ VERIFIED

`example-org/shop-api` · `e1135c4` on `refs/heads/main` · **prod** (mode `warn`: reports, never blocks) · [run 46514300516 (attempt 1)](…) · platform `example-org/platform-workflows@c5f2066`

| | Check | Result |
|---|---|---|
| ✅ | **Opt-in** · `root-kinds` declared | `.` → backend, `infra` → iac |
| ✅ | **iac · `infra`** · `@nextep/cdk-guardrails` required, locked, Release origin | `0.3.0` (min `0.3.0`) |
| ✅ | **iac · `infra`** · guard rules loaded | 18 rules |
| ✅ | **iac · `infra`** · guard run (`make guardrails`) | passed |
| ➖ | **backend · `.`** · `@nextep/*` packages | none defined for this kind yet |
| ✅ | **Pipeline** · Quality gate (lint and tests) | passed |

**0 blocking · 0 warnings · 1 not applicable** · full detail below
```

The golden file is `test/fixtures/evidence/golden-prod-warn.md`; the test `EV9` compares the output of the engine to it byte for byte.

| Mark | Meaning |
|---|---|
| ✅ | The condition holds and there is evidence for it |
| ❌ | Not met, and it blocks: a policy finding in `dev`/`stg` (mode `enforce`), or a failed validation in any mode |
| ⚠️ | Not met but not blocking: the same finding in `prod` (mode `warn`), or a version below the recommended one (`PF-9`) in any mode |
| ⏭️ | It should have run and did not (the row names what stopped it) |
| ➖ | Does not apply to this repository, with the reason |

The verdict follows a fixed precedence: any ❌ gives `❌ FAILED`; else any ⚠️ gives `⚠️ NOT GREEN`; else no required package was evidenced gives `n/a` (never a tick for having nothing to prove); else any ⏭️ gives `⏭️ INCOMPLETE`; else `✅ VERIFIED`.

**Every row that is not ✅ or ➖ carries its `Fix:` in the same cell**, already filled in (the package, the root, the versions), so nobody has to open the detail or this document to know what to do. The texts live in `contracts/evidence-checks.yml`, one per cause.

### 14.2 How it works (one writer, two layers)

`GITHUB_STEP_SUMMARY` can only be appended to, and the checklist needs the result of steps that run after the writers that used to fill it. The only way to put it first is that nobody writes before it:

1. `evidence-begin` (first step after the checkout) creates a private buffer, `$RUNNER_TEMP/nextep-evidence/parts` (mode `0700`), and exports `NEXTEP_EVIDENCE_DIR`.
2. From then on every writer appends to a **part** of the buffer through one function, `summary_target` (`scripts/lib/evidence.sh`): the opt-in (`10-optin`), the commands of the repository (`20-<label>`, because `run-command.sh` gives each command its own `GITHUB_STEP_SUMMARY`), the policy (`30-policy`) and the packages evidence (`40-packages`). Without the buffer every writer appends to the real summary exactly as before.
3. `nextep-evidence-summary` (last step before the end stamp, `always()`) runs `scripts/evidence.sh compose` in a child process and appends one complete block: the checklist on top, every part collapsed below in a fixed order. Output of the repository's own commands is labelled *written by the repository's command, not verified by the platform*, escaped, and cut at 200 KiB per part (900 KiB in total).

The checklist is **derived**, never written: the rows come from `packages-evidence.sh findings` (the same reading of the disk that the policy uses, so they cannot disagree), from `contracts/package-profiles.yml`, from the real result of the guard step and from the real outcome of every validation step. The status of a row is derived by one set of functions (`ev_status_*`); no script writes `pass` by hand (gate `EV-NOLITERAL`). The mode comes from `enforcement_mode` for `environment`, like everywhere else.

**It never fails the job.** If the compositor cannot run (an unreadable profile, a malformed `root-kinds`, no buffer) the summary gets a red block, `evidence could NOT be generated`, followed by the raw parts, and a `::warning::`. Treat a run with that block as having no verified checklist; the steps of the job are unaffected.

### 14.3 Extending it is editing data

| You want | You edit | Code? |
|---|---|---|
| A kind of root to **require** a package | `kinds.<kind>.required` and the entry in `packages:` of `contracts/package-profiles.yml` | No: a row `<package> required, locked, Release origin` appears for every root of that kind, with `PF-3/6/8/9` wired |
| A package that is used but not required | An entry in `packages:` | No: no row while it is fine; a ⚠️/❌ row if it falls below its recommended/minimum version |
| A new **validation** (typecheck, e2e) | One line `<label>=${{ steps.<id>.outcome }}` in `validations:` of the evidence steps of the workflow | No: a row `Pipeline · <label>` (the gate `EV-OUTCOME` forces every validation step to be reported) |
| The words of a row or of its `Fix` | `contracts/evidence-checks.yml` | No |
| A new **kind of check** (a producer that is not a package, a validation or a finding) | A producer function and its id in the catalog | Yes, deliberately: the gate `EV-CATALOG` forces the id to exist in both places |

Changing `required` for a kind turns every repository of that kind red in its next `dev`/`stg` run: it is a reviewed change with evidence of adoption, not a casual edit (section 11.6).

### 14.4 Gates and where they run

`test/gates/evidence.bats` runs in `self-ci` (job `tests`: `bats --recursive test/bats test/gates`), and each gate is verified in red in `test/bats/gates-red-evidence.bats`:

| Gate | Enforces |
|---|---|
| `EV-CATALOG` | Every check id a script emits is in the catalog and every id of the catalog has a producer; every `Fix` key a producer asks for exists |
| `EV-FIX` | Every check that can fail defines a non-empty `Fix` for each cause |
| `EV-NOLITERAL` | No script writes a `pass` status of its own |
| `EV-WIRING` | `evidence-begin` is the first step after the checkout; the summary step is `always()`, has no `continue-on-error`, runs after every writer and before the end stamp; `packages-evidence` stays a boolean with default `true` in the workflow and in its contract |
| `EV-OUTCOME` | The validations are `steps.<id>.outcome` of validation steps that exist and run before; none is left out; the guard result is `steps.<id>.outputs.result` |
| `EV-SINGLE-WRITER` | Only the engine names the real summary in code, unless `docs/evidence-surface.yml` declares the file (with a reason); a stale entry fails |
| `EV-SURFACE` | Every `lego-*.yml` is declared in `docs/evidence-surface.yml` as `compose`, `summary-format` or `exempt` (with a reason), and the declaration matches the disk |
| `EV-SAFE` | The engine and its composites use no network, installer, secret or environment dump; the buffer is private |

`G4` (nothing writes to `GITHUB_ENV`) is amended for exactly one line: `scripts/evidence.sh` exports `NEXTEP_EVIDENCE_DIR`, a directory name. Anything else it writes fails the gate.

### 14.5 Scope today

`lego-aws-cicd` and `lego-aws-environment-deploy` compose the checklist. The other `lego-*` workflows are declared `exempt` in `docs/evidence-surface.yml` ("pending until F1 is proven"): `lego-node-ci` still uses the packages evidence block alone, and the publish, image and engine families keep their own summaries. The `nextep-packages-evidence` composite keeps running in the two deploy workflows: it writes the `40-packages` part.

**Not verified in a real run yet:** that tables inside `<details>` render on GitHub, that the child of `make guardrails` or `cdk` inherits the redirected summary, that `NEXTEP_EVIDENCE_DIR` set through `GITHUB_ENV` by one composite is seen by the later composites of the same job, and the order of the summaries of several jobs on the page of the run. The number of warnings and the rule ids of the guard are not in the checklist yet (they need the package to write its result): until then a guard that passed with warnings shows `passed`.

## 15. ECS: forcing a deployment or registering the image (`ecs-deploy-mode`, since v2.5.0)

`lego-aws-cicd` with `compute: ecs` has two modes (`ecs-deploy-mode`). `docs/specs/ecs-registrar-imagen/SPEC.md` is the design.

### 15.1 Which one to use

| | `force-new-deployment` (default) | `register-image` |
|---|---|---|
| Image tag | the full commit sha | `<ecs-image-tag-prefix><sha>` (sha cut to `ecs-image-tag-sha-length`) |
| `latest` | pushed in `dev` only | **never**, in any environment |
| Task definition | not touched: the service restarts what it already runs | a **new revision** is registered with the new image and the service is pointed to it |
| Use it when | the task definition points to a mutable tag (`latest`) and the ECR repository allows overwriting it | the task definition has the image tag **pinned**, the ECR repository has **immutable** tags, or the lifecycle rules of the repository match a tag prefix |

With `force-new-deployment` on an immutable repository the second `latest` push is refused, and a service whose task definition did not change restarts the **old** image. That is what `register-image` solves.

### 15.2 What `register-image` does

1. The tag is `ecs-image-tag-prefix` (a template: `{project}`, `{stage}`, `{env}`, `{region}`, for example `{env}-`) followed by the commit sha, cut to `ecs-image-tag-sha-length` (`0` = full sha; otherwise `7` to `40`). The result must be a valid image tag (at most 128 characters, no `/`, no spaces); the validation resolves it with a filler sha, so a bad prefix fails before anything runs, naming the input.
2. The image is built and pushed with that tag only. If the tag already exists in ECR it is not rebuilt (same commit, immutable tag).
3. `scripts/ecs-register-image.sh` reads the cluster and the service from the two SSM parameters, takes the task definition the **service runs now**, replaces the image of the containers whose repository is the one just pushed (any previous tag; sidecars and other repositories are untouched), registers a new revision, runs `update-service --task-definition` and waits for `services-stable` (about 10 minutes at most).
4. Only the fields of `scripts/lib/ecs-register-fields` go into the new revision (an allow list); everything read-only is dropped, tags are kept.
5. If the task definition already runs exactly that image (a re-run), no revision is registered and the service is not updated; the wait still runs.
6. After the wait it checks that the service ended on the **new** revision: with a deployment circuit breaker, a failed rollout goes back to the old revision and looks "stable". That is reported as a failure.

The log prints only `family:revision` (previous and new), never an ARN or an account id.

### 15.3 Going back to a previous revision

The log line `registered task definition <family>:<new> (previous: <family>:<old>)` names the way back. Nothing here reverts automatically and the database is never touched. In PowerShell, with the role of the environment:

```powershell
aws ecs update-service --cluster <CLUSTER> --service <SERVICE> --task-definition <family>:<old> --query "service.serviceName" --output json
aws ecs wait services-stable --cluster <CLUSTER> --services <SERVICE>
```

The next deploy of the IaC registers its own revision with the image tag **it** pins: update that pin (or accept that the IaC deploy goes back to it). The revisions registered by the pipeline are not deleted; deregistering the old ones is a manual, optional cleanup.

### 15.4 Reading a failure

| Message (fragment) | Meaning | Action |
|---|---|---|
| `input 'ecs-deploy-mode' must be force-new-deployment or register-image` | A value that does not exist | Fix the input |
| `input 'ecs-deploy-mode' register-image only applies when compute=ecs` | The mode was set on a lambda or static caller | Remove it |
| `input 'ecs-image-tag-prefix' only applies with ecs-deploy-mode=register-image` (or the sha length) | A tag input with the default mode: it would do nothing, so it is refused | Set the mode or remove the input |
| `input 'ecs-image-tag-sha-length' must be 0 … or a whole number from 7 to 40` | A length outside the range, or not a number | Use `0` or `7`..`40` |
| `input 'ecs-image-tag-prefix' produces the image tag '…', which is not valid` | The resolved tag has a character a tag cannot have, starts with `.` or `-`, or is over 128 characters | Fix the prefix (letters, digits, `_`, `.`, `-`) |
| `no container of <family>:<rev> uses the image repository '<repo>'` | The task definition of the service does not run the repository that `ecr-repository` names | Nothing was changed. Check `ecr-repository` and the container images of the task definition |
| `register-task-definition for <family>:<rev> failed: …` | ECS refused the revision (permissions, `PassRole`, `TagResource`, an invalid field) | The message is sanitized. Compare the deploy role with `docs/iam/deploy-role-ecs-register-image-policy.example.json`. The service was not updated |
| `service … did not become stable on <new> (previous: <old>)` | The rollout did not finish in about 10 minutes | Read the events of the service. The new revision stays registered and the service points to it; go back with §15.3 if needed |
| `service … ended on <old>, not on <new>` | The service is stable on the old revision: the circuit breaker rolled the deployment back | The new image does not start (health check, secrets, port). Fix forward; the old revision is already running |

### 15.5 NOT VERIFIED

Written from the documentation and verified with a fake `aws`, the real `jq` and a realistic `describe-task-definition` fixture. **Never run against a real ECS service:** which fields `describe-task-definition` returns for every launch type, the `ecs:TagResource` requirement when registering with tags, the wait time of `services-stable` for a slow service, the behavior of the circuit breaker check, and the exact action set of the IAM example. The first adoption in `dev` of a consumer settles them.

