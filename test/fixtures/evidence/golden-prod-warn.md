## NEXTEP delivery evidence: ✅ VERIFIED

`example-org/shop-api` · `e1135c4` on `refs/heads/main` · **prod** (mode `warn`: reports, never blocks) · [run 46514300516 (attempt 1)](https://github.com/example-org/shop-api/actions/runs/46514300516/attempts/1) · platform `example-org/platform-workflows@c5f2066`

| | Check | Result |
|---|---|---|
| ✅ | **Opt-in** · `root-kinds` declared | `.` → backend, `infra` → iac |
| ✅ | **iac · `infra`** · `@nextep/cdk-guardrails` required, locked, Release origin | `0.3.0` (min `0.3.0`) |
| ✅ | **iac · `infra`** · guard rules loaded | 18 rules |
| ✅ | **iac · `infra`** · guard run (`make guardrails`) | passed |
| ➖ | **backend · `.`** · `@nextep/*` packages | none defined for this kind yet |
| ✅ | **Pipeline** · Quality gate (lint and tests) | passed |

**0 blocking · 0 warnings · 1 not applicable** · full detail below

<details>
<summary>Opt-in and policy</summary>

**Package opt-in ✅** declared in `prod` (mode `warn`): the repository declares `root-kinds`.

**Package policy ✅** passed in `prod` (mode `warn`): no finding. The policy evaluated every root and every `@nextep/*` package against the catalog.

</details>

<details>
<summary>Packages (versions, origin, integrity)</summary>

| | |
|---|---|
| Roots scanned | `.` → backend, `infra` → iac (2 roots, 2 package.json) |

### backend · `.`

➖ no packages are defined for this kind

### iac · `infra`

**Required by this kind**

| Required package | Status |
|---|---|
| `@nextep/cdk-guardrails` | ✅ declared and resolved in the lockfile |

**Packages declared in this root** (1 found, 0 with a problem)

| Package | Declared in | Version | Origin | Integrity (lockfile) | Exact | Status |
|---|---|---|---|---|---|---|
| `@nextep/cdk-guardrails` | `infra/package.json` (devDependencies) | `0.3.0` | `https://github.com/example-org/example-packages/releases/download/cdk-guardrails-v0.3.0/nextep-cdk-guardrails-0.3.0.tgz` | `sha512-nkvQREsRj/V…oqbQ==` | yes (Release URL) | ✅ |

**Guardrails rules** (output of the installed package, offline)

| Package | Root | Rules | Rule ids |
|---|---|---|---|
| `@nextep/cdk-guardrails` | `infra` | 18 | NX-FIN-001, NX-COST-001, NX-COST-002, NX-COST-003, NX-POWER-001, NX-POWER-002, NX-POWER-003, NX-POWER-004, NX-POWER-005, NX-ECS-001, NX-PROT-001, NX-S3-001, NX-BKP-001, NX-BKP-002, NX-WAF-001, NX-WAF-002, NX-ALM-001, NX-LOG-001 |

The integrity is abbreviated; the full value is in the lockfile of the commit above.

</details>

<details>
<summary>Guardrails output (written by the repository's command, not verified by the platform)</summary>

### nextep-guardrails · stage `prod`

Modo `NEXTEP_GUARDRAILS_MODE=warn`: las violaciones de severidad error se reportan como aviso (excepto NX-EXC-00x, que siguen siendo error).

Sin violaciones.

</details>
