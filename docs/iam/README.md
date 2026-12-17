# IAM examples (reference, placeholders only)

| File | What it is |
|---|---|
| [`deploy-role-ssm-tunnel-policy.example.json`](deploy-role-ssm-tunnel-policy.example.json) | Minimum permissions the deploy role needs for the SSM-tunnel migration (`SPEC.md §7.1`) |
| [`trust-policy.example.json`](trust-policy.example.json) | Trust policy of the role per (project, environment) |
| [`package-publish-trust-policy.example.json`](package-publish-trust-policy.example.json) | Trust policy of the role that publishes npm packages (`lego-aws-package-publish`): the workflow file by tag and a subject limited to the version tag |
| [`package-publish-policy.example.json`](package-publish-policy.example.json) | Minimum permissions of that role: mint the registry token, resolve one endpoint, publish and describe the packages of one scope |
| [`image-publish-trust-policy.example.json`](image-publish-trust-policy.example.json) | Trust policy of the role that publishes an image (`lego-aws-image-publish`): the workflow file at an EXACT release tag and a subject limited to the version tags of one repository |
| [`image-publish-policy.example.json`](image-publish-policy.example.json) | Minimum permissions of that role: the ECR login token and the push and describe actions on ONE repository. Nothing that deletes, creates or reconfigures |
| [`engine-sync-read-trust-policy.example.json`](engine-sync-read-trust-policy.example.json) | Trust policy of the READ-ONLY role of `lego-engine-sync`: the workflow file at an EXACT release tag and a subject limited to ONE branch of ONE repository (the ring that is synchronized) |
| [`engine-sync-read-policy.example.json`](engine-sync-read-policy.example.json) | Minimum permissions of that role: `ecr:DescribeImages` on ONE repository. Nothing that writes, pulls layers or mints a token |
| [`registry-read-trust-policy.example.json`](registry-read-trust-policy.example.json) | Trust policy of the READ-ONLY role that the gates and deploys use to install private packages (`registry-role-arn`): `lego-aws-cicd` and `lego-aws-environment-deploy` at a release tag, and one repository |
| [`registry-read-policy.example.json`](registry-read-policy.example.json) | Minimum permissions of that role: mint the registry token and read one repository. Nothing that writes |
| [`deploy-role-ecs-register-image-policy.example.json`](deploy-role-ecs-register-image-policy.example.json) | What the deploy role needs **in addition** to its image push permissions for `ecs-deploy-mode: register-image` (`docs/specs/ecs-registrar-imagen/SPEC.md`): read the two SSM names, describe and update ONE service, read and register task definitions, tag the revisions of ONE family, pass the two task roles to `ecs-tasks` only |

Replace every `<...>` placeholder. Nothing here is a real account, role or resource.

## Status of the trust policy: NOT VERIFIED

The `job_workflow_ref` condition key is **spike S1** ([ADR 0001](../adr/0001-s1-job-workflow-ref-in-iam.md)) and has not been
tested against a real account. Until it is, treat the `job_workflow_ref` condition as the intended design, not as a
verified control. The `sub` condition is the standard, documented one.

## Rules the example encodes

- One role per (project, environment); the `prod` role is only assumable from `refs/heads/main` (there are no GitHub
  Environments to hold an approval, so the trust policy and the branch ruleset are the barrier).
- The tunnel permissions are scoped to **one** bastion instance and **one** SSM document; the secret and the parameters
  are scoped to the project/stage prefix.
- The role that creates the OIDC role stack is deployed by hand, never from a workflow run that uses it.

## The package publishing role (v1.4.0)

- It is a **separate role** from the deploy roles: it can publish packages and nothing else, and the deploy roles cannot publish.
  One role per (project, package scope) is the natural cut; the policy above scopes the package actions to one repository and one
  namespace (`<NAMESPACE>` is the npm scope without the `@`).
- The barrier is **two things together**: the trust policy (`job_workflow_ref` = the reusable workflow file at a release tag, and a
  `sub` limited to the version tags of the project, `refs/tags/<tag-prefix>*`) and a **tag ruleset** in the consuming repository that lets
  only maintainers create tags with that prefix. Neither alone is enough: a role open to any tag trusts whoever can push one.
- The role holds no delete, copy, dispose or status-update permission: a published version is immutable and is fixed forward
  with a new version.
- The exact set of CodeArtifact actions that `npm publish` and `describe-package-version` need is **NOT VERIFIED**: it comes from
  the AWS documentation and has not been exercised against a real domain. The first integration run in `dev` settles it (runbook section 6).
- The same status as the deploy trust policy applies to `job_workflow_ref` (**NOT VERIFIED**, [ADR 0001](../adr/0001-s1-job-workflow-ref-in-iam.md)).

## The registry read role (v1.5.0)

The gates and the deploys can install private `@scope/*` packages from CodeArtifact (`registry-role-arn`, runbook section 7). That role is **not** the deploy
role and **not** the publishing role.

- **Read-only, and nothing else.** The policy example allows `GetAuthorizationToken` (domain), `sts:GetServiceBearerToken` (only for `codeartifact.amazonaws.com`),
  `GetRepositoryEndpoint` and `ReadFromRepository` (one repository). No `Publish*`, `Put*`, `Delete*`, `Create*`, nothing of `iam:*`. A test pins the exact set of actions.
- **Why this matters more than for the others.** The `quality-and-security-gate` job runs the code of the pull request (lint, tests) with `id-token: write`, because it has to log in
  before it installs. `id-token` belongs to the job, not to the step, so that code could ask for the same OIDC token and assume the same role. The defence is that the role can do
  **nothing but read one repository** and that its trust policy is limited to one repository and to the two deploy-family workflows at a release tag. A pull request from a fork never
  receives `id-token`.
- **The trust policy.** `job_workflow_ref` names `lego-aws-cicd.yml` and `lego-aws-environment-deploy.yml` at a release tag (list `@refs/tags/v1` for the alias or each exact `@refs/tags/vX.Y.Z`
  a caller pins). `sub` is `repo:<org>/<repo>:*`, because the gate also runs on pull requests (`repo:<org>/<repo>:pull_request`) and on branches, so it cannot be narrowed to a tag as the publishing
  role's can. The workflow file is what fences the role; keep the repository variable that holds the role ARN limited to the repositories that need it.
- Same status as the others: the exact action set and `job_workflow_ref` as an IAM condition are **NOT VERIFIED** (runbook section 7.6).

## The image publishing role (v1.6.0)

- **A separate role** from the deploy, registry-read and package-publishing roles: it can push to **one** ECR repository and nothing else. It is created by the owner of the
  repository, **outside the pipeline that uses it** (a pipeline cannot create the role it runs with: one deploy by hand, declared as an exception in the owner's repository).
- **The barrier is two things together**: the trust policy (`job_workflow_ref` = `lego-aws-image-publish.yml` at an EXACT release tag, and a `sub` limited to `refs/tags/<tag-prefix>*` of one
  repository) and a **tag ruleset** in the consuming repository that lets only maintainers create those tags. A role open to any tag trusts whoever can push one.
- **The repository** must have `IMMUTABLE` tags and scan on push; that is what makes the digest of a version final. The role cannot change either setting.
- `ecr:GetAuthorizationToken` is the only action with `Resource: "*"` (ECR has no resource-level scope for it). The set of push actions (`BatchCheckLayerAvailability`, `InitiateLayerUpload`,
  `UploadLayerPart`, `CompleteLayerUpload`, `PutImage`) plus `DescribeImages` and `BatchGetImage` is pinned by a test. **`BatchGetImage` is required** and was found by a first real run: `docker push` (buildx) issues a `HEAD` on the manifest by digest after uploading the layers, and without it the push ends in `403 Forbidden`. The rest of the set still comes from the AWS documentation and is **NOT VERIFIED** beyond that run.
- Same status as the others for `job_workflow_ref` as an IAM condition (**NOT VERIFIED**, [ADR 0001](../adr/0001-s1-job-workflow-ref-in-iam.md)).

## The engine sync read role (`lego-engine-sync`)

- **A separate role**, read-only: it lists the images of ONE ECR repository (`ecr:DescribeImages`) and nothing else. The consumer assumes it in the `resolve` job, which runs no code of the repository. It is not the deploy role and not the registry-read role.
- **The barrier**: the trust policy pins `job_workflow_ref` to `lego-engine-sync.yml` at an EXACT release tag and `sub` to `repo:<org>/<repo>:ref:refs/heads/<branch>` (a `StringEquals`, no wildcard): the ring is one branch. A consumer that synchronizes another ring gets another role.
- **The `verify` job** also holds `id-token`, only for the read-only registry login (`registry-role-arn`). If you use it, list `lego-engine-sync.yml` in the trust policy of the registry-read role, in addition to the two deploy-family workflows.
- Same status as the others for `job_workflow_ref` as an IAM condition (**NOT VERIFIED**, [ADR 0001](../adr/0001-s1-job-workflow-ref-in-iam.md)).

## The ECS register-image mode (`ecs-deploy-mode: register-image`)

Not a new role: these statements are added to the deploy role of the (project, environment) that uses the mode. The ECR push permissions of the quick deploy are the same as before and are not repeated here.

- **`ecs:DescribeTaskDefinition` and `ecs:RegisterTaskDefinition` accept only `Resource: "*"`.** They have no resource-level scope in IAM, so no ARN can narrow them: that is why they are the only actions in the example with a wildcard resource, and a test pins it. What narrows the blast radius is the rest: `UpdateService` is scoped to **one** service, `PassRole` to **two** roles and to `ecs-tasks.amazonaws.com`, and `TagResource` to the revisions of **one** family.
- **`iam:PassRole`** is what lets a new revision name the task role and the execution role. The condition `iam:PassedToService = ecs-tasks.amazonaws.com` keeps the deploy role from handing those roles to any other service. List exactly the roles the task definition already has.
- **`ecs:TagResource`**: registering a revision **with tags** needs it. The mode copies the tags of the current revision, so a task definition that has tags needs this statement; one without tags does not. This comes from the AWS documentation and is **NOT VERIFIED** against a real account (the first run in `dev` settles it).
- `aws ecs wait services-stable` only needs `ecs:DescribeServices`, already granted.
- The way back is manual: `aws ecs update-service --task-definition <family>:<revision>` with the revision the log printed as `previous`. That is the same `UpdateService` + `PassRole` of the example; no deregister permission is granted.
- Same status as the others for the exact action set: it is **NOT VERIFIED** beyond the documentation.

## Moving to a new major (`v2.0.0`): update the trust policies FIRST

A trust policy that pins `job_workflow_ref` names the workflow at a tag (`@refs/tags/v1`). A caller that moves to `@v2` presents `@refs/tags/v2`, so with the trust policy not updated its
deploy is **denied**. The order is always: (1) list `@refs/tags/v2` in every role that pins the workflow, **in addition to** `@refs/tags/v1` (never instead: `v1` stays alive for whoever
does not migrate, and adding an entry is reversible); (2) release; (3) change the callers. The examples in this directory list both. The image publishing example pins an exact tag
(`vX.Y.Z`) and is updated with the release that the consumer pins.
