# SPEC — `lego-engine-notify` y `lego-engine-sync`: propagar un release a los repos consumidores

> Dos reusables **nuevos y aditivos** (una familia nueva, `lego-engine-*`). Cuando un repo **productor** publica una versión de un componente
> compartido (el «engine», una imagen en ECR con etiqueta `X.Y.Z`), `lego-engine-notify` despierta a los repos **consumidores** registrados y
> `lego-engine-sync` resuelve en ECR la última versión, la valida con el gate del consumidor, actualiza su archivo de datos, la commitea y dispara su
> pipeline de deploy. **No despliega nada por sí mismo.**
> **Estado: APROBADO v0.1 (2026-11-30) por el responsable del repo. Q1–Q3 con la recomendación; Q4 y Q5 se aceptan como están. Ejecución fase por fase (§5); estado en §7.**
> Viene de la fase F1 de un spec de diseño de un consumidor (repositorio privado de diseño); este documento es el spec **propio** que exige este repo
> para una familia nueva (§1.3) y **sustituye** el «Toca / No toca» de esa F1 (§5.1).
>
> **Este repo es PÚBLICO.** Aquí no hay nombres de proyectos, organizaciones, repos, dominios ni cuentas internas. En los ejemplos:
> `example-org`, `example-engine`, `consumer-a`, `<ACCOUNT>`, `<REGION>`. Los valores reales viven en los callers (repos privados) y en `vars`.

---

## 1. Problema, alcance y por qué hace falta este spec

### 1.1 Problema

Un consumidor fija el engine con `version` + `digest` en un archivo de datos de su repo. Un release del engine no llega a ninguna parte hasta que alguien
edita ese archivo a mano y dispara el deploy: conocimiento tácito. Ningún reusable de este repo cubre el ciclo (verificado leyendo el árbol, 2026-11-30):
`lego-aws-image-publish` publica la imagen y emite el digest, pero no avisa a nadie; los de deploy no leen ECR para decidir qué versión desplegar.

### 1.2 Entra / queda fuera

**Entra:** los dos reusables y sus contratos; dos composites (`engine-notify`, `engine-sync`) con sus scripts; una **familia nueva de gates** `EP-*`
con su carve-out por nombre; los bats de los guards; ejemplos IAM del rol de lectura; callers de sandbox; documentación (AGENTS, SPEC §0, README, runbook).

**Queda fuera (explícito):** `lego-aws-image-publish`, `lego-aws-cicd`, `lego-aws-environment-deploy` y los tags existentes (no se tocan); la GitHub App, el rol
OIDC, el ruleset de tags y la `INTERNAL_DENYLIST` (los crea una persona: §5.4); los callers y el archivo de registro de los repos reales (viven en los repos
privados); `stg`/`prod` (lo decide el caller: el reusable no los prohíbe ni los configura); el release (`vX.Y.Z`) lo corta **una persona** con `release.yml`.

### 1.3 Por qué hay que escribir este spec antes de código (lo que la F1 original no vio)

AGENTS.md no dice «un reusable nuevo exige spec», pero dos cosas lo hacen obligatorio aquí: (a) cada familia anterior (telemetría, imágenes, toolchain) trae su
spec propio aprobado, y AGENTS.md §1 manda detenerse y actualizar el spec cuando la realidad lo contradice; (b) **la realidad contradice la F1 original**:

| # | Hallazgo en disco | Consecuencia |
|---|---|---|
| H1 | AGENTS.md §3: «un workflow nuevo con otro nombre queda en la familia **sin nube** por defecto». `CF-SEC` solo admite el secret opcional `INTERNAL_DENYLIST`; `G2` prohíbe `id-token` a todo job de un `lego-*` que no sea `lego-aws-*`; `CF-CALLER` y `CF-REL` fijan permisos y pasos | Con los nombres `lego-engine-*` el build **rompe** en cuanto existan: `sync` necesita `id-token: write` (leer ECR por OIDC) y `contents/actions: write`; `notify` necesita el secret de la App. Hace falta un carve-out por nombre y gates propios, como los de imágenes |
| H2 | `G2` ya trata `contents: write` como prohibido salvo `release` de `lego-package-release`; **no mira `actions: write`** | Hay que enmendar G2 (permisos exactos del job que escribe) y cerrar el hueco de `actions: write` |
| H3 | Un workflow reutilizable corre en el contexto del caller: sus scripts solo se alcanzan por un **composite** referenciado por SHA (`github.action_path`) y un composite no llama a otro (G11) | La F1 original lista un solo composite (`engine-sync`). `notify` necesita el suyo (`engine-notify`) |
| H4 | La F1 original pone `verify-command` (código del repo del caller: `make …`) **en el mismo job** que `contents: write` + `actions: write` + `id-token: write` | Es el patrón que `CF-REL` ya prohíbe en la familia sin nube (el job con permiso de escritura no ejecuta código del repo). Se separa en tres jobs (D3) |
| H5 | La F1 original «Toca» solo `.github/workflows`, `.github/actions/engine-sync/`, `scripts/`, `contracts/`, `test/` | Faltan `test/gates/` (carve-outs y EP-*), `test/sandbox/callers/`, `docs/iam/`, `docs/runbook.md`, `README.md`, `AGENTS.md`, `SPEC.md §0` y `docs/release-surface.yml` si procede |
| H6 | (Descubierta al diseñar F1, 2026-11-30) `verify-command` es del consumidor (`make …`) y necesita Node, el gestor de paquetes y, si hay paquetes privados, el login del registry | `verify` usa el composite `setup-project` (instalación inmutable) y lleva `id-token: write` **solo** para ese login, con las mismas condiciones que la enmienda v1.5.0 de G2 (D3) |

---

## 2. Diseño

### 2.1 Familia y nombres (**irreversibles**: quedan en los callers y, si el rol OIDC lo exige, en el `job_workflow_ref` de IAM)

| Archivo | Jobs (`name:` exacto) | Contrato |
|---|---|---|
| `.github/workflows/lego-engine-notify.yml` | `notify` | `contracts/lego-engine-notify.contract.yml` |
| `.github/workflows/lego-engine-sync.yml` | `resolve`, `verify`, `commit` | `contracts/lego-engine-sync.contract.yml` |
| `.github/actions/engine-notify/action.yml` | — | scripts: `scripts/engine-notify.sh` |
| `.github/actions/engine-sync/action.yml` | — | scripts: `scripts/engine-sync.sh` (+ `scripts/lib/`) |

El prefijo `lego-engine-` es el que fijó el spec del consumidor; este spec lo **conserva** y talla la familia **por nombre** (como `lego-aws-image-*`), en
vez de renombrar a `lego-aws-engine-*` (que la dejaría en la familia de deploy, con telemetría obligatoria). Ver Q1.

### 2.2 Flujo

```
repo productor                      este repo                          repo consumidor
──────────────                      ─────────                          ───────────────
tag vX.Y.Z → publica imagen
 └ job notify ──▶ lego-engine-notify
                   1 lee el archivo de registro (consumers) del productor
                   2 mintea un token de GitHub App acotado a esos repos
                   3 por cada entrada: gh workflow run <workflow> --ref <ref> -f released-version=X.Y.Z ──▶ caller delgado `engine-sync.yml`
                                                                                                                │ (también `schedule`)
                                                                                                                ▼
                                    lego-engine-sync  ◀─────────────────────────────────────────────────────────┘
                                      job resolve   (id-token)  rol OIDC de SOLO lectura → ecr describe-images → {version, digest}
                                      job verify    (read)      reescribe el archivo de datos y corre `verify-command` (código del caller)
                                      job commit    (write)     reescribe otra vez (mismo valor), commit a `branch`, `gh workflow run <deploy-workflow>`
```

### 2.3 Decisiones, con motivo y alternativa descartada

| # | Decisión | Motivo | Descartado |
|---|---|---|---|
| D1 | **El aviso es solo un despertador:** `released-version` es informativo; el sync **nunca** toma versión ni digest del evento, los lee de ECR con su propio rol | Quien tenga el token de dispatch no puede inyectar una imagen arbitraria en un ambiente | `{version, digest}` en el payload |
| D2 | Familia nueva `lego-engine-*`, tallada por nombre de la sin nube (`gate_discover_cloudfree_workflows` excluye `lego-engine-*`; descubrimiento nuevo `gate_discover_engine_workflows`). La dirección de la exclusión es la de siempre: un `lego-*` nuevo sin familia sigue siendo sin nube | H1; el patrón ya existe para paquetes e imágenes | Relajar `CF-SEC`/`G2` en general (debilita a todos); renombrar a `lego-aws-*` (telemetría obligatoria que aquí no aplica) |
| D3 | `lego-engine-sync` se parte en **tres jobs** con permisos exactos: `resolve` `{contents: read, id-token: write}` (sin código del caller); `verify` `{contents: read, id-token: write}` (el **único** que ejecuta `verify-command`; sin escritura; el `id-token` existe solo para el login de SOLO lectura al registry de `setup-project`, como en la enmienda v1.5.0 de G2; **límite honesto:** el código del consumidor en ese job podría pedir un token OIDC, por eso los roles que lo aceptan son de solo lectura); corre solo si `resolve` dice `changed=true`; `commit` `{contents: write, actions: write}` (sin código del caller, sin `id-token`). `resolve` y `verify` pasan a `commit` el resultado por `needs.*.outputs`, no por artifact | H4: el código del repo del caller nunca coexiste con un permiso de escritura (ni con el rol de lectura de ECR en el mismo job). `commit` repite la reescritura determinista (`rewrite`) sobre un checkout limpio: los bytes commiteados son los que `resolve` decidió, no los que `verify` dejó en disco | Un job único (H4); pasar el archivo reescrito por artifact (un canal más que verificar) |
| D4 | El anillo lo decide el caller: `branch` es input **obligatorio, sin default**; el reusable no hardcodea ninguna prohibición de ambientes. `commit` solo empuja a `branch` y falla antes de tocar AWS si `branch` está vacío o no existe | Evita el auto-sync en todas las ramas por defecto; no es un invariante de ambiente, es que el anillo sea explícito | Default `develop`; lista blanca de ramas en el reusable |
| D5 | Resolución del «latest»: `describe-images` → solo imágenes con **algún** tag `^[0-9]+\.[0-9]+\.[0-9]+$` → menos `exclude-versions` → orden **numérico** (major, minor, patch) → mayor. El `digest` es el `imageDigest` de esa imagen (el mismo valor que emite `lego-aws-image-publish`). Sin downgrade: mayor candidata `<` la del archivo ⇒ falla sin tocar nada. Decisiones del resumen: `noop`, `bumped`, `held` (al menos una versión fue excluida por `exclude-versions` y la elegida no es la mayor publicada), `refused-downgrade` (el run falla) | Nada flotante: la identidad es el digest, escrito en git | Alias `latest` (inmutabilidad de ECR + gate GI-F3) |
| D6 | **Contrato del archivo de datos:** exactamente **una** línea que case `version:\s*'(\d+\.\d+\.\d+)'` y **una** que case `digest:\s*'(sha256:[0-9a-f]{64})'`; se reescriben solo esos dos valores; con otro recuento falla con el archivo **intacto** | Es lo que hace estándar al consumidor y lo que hace seguro editar un archivo ajeno | Parsear TS/JSON/YAML por tipo (acopla el reusable a un formato) |
| D7 | **Transporte del aviso:** `workflow_dispatch` del workflow del consumidor con un token de **GitHub App** minteado por run con `actions/create-github-app-token` (por **SHA**, el mismo pin que `release.yml`), acotado por `owner` + `repositories` derivados del archivo de registro y con `permission-actions: write` únicamente. La App y su key viven en el productor (`vars`/`secrets` por nombre, nunca literales); el reusable solo recibe el secret `app-private-key` y el input `app-id` | Sin PAT; permiso mínimo; revocable; el token vive una hora | PAT; `repository_dispatch` (exige `contents: write`); reutilizar la App de release (otro blast radius) |
| D8 | El archivo de registro (`consumers-file`) se **valida antes de mintear**: ruta relativa dentro del workspace, ≥ 1 entrada, `repo` con forma `owner/name`, **mismo owner** que el repo que corre, sin duplicados, `workflow` sin `/`, `ref` no vacío | El token solo puede apuntar a lo que el archivo declara y el archivo no puede apuntar a otra organización | Aceptar cualquier `owner/name` |
| D9 | El deploy lo dispara `commit` con `gh workflow run <deploy-workflow> --ref <branch>` y el `GITHUB_TOKEN` del run (un `workflow_dispatch` creado con `GITHUB_TOKEN` sí genera un run; un push no). Reconciliación: si no hubo cambio (`noop`) pero el último run de `deploy-workflow` sobre el HEAD de `branch` no terminó en `success`, se vuelve a disparar | El aviso puede perderse y el deploy de un ambiente con ventana de encendido falla a propósito fuera de ella | Segundo secreto de escritura; confiar solo en el aviso |
| D10 | `concurrency` **solo en el job `commit`** (el que muta): grupo por repo y `branch`, `cancel-in-progress: false`; un `resolve` o `verify` pendiente reemplazado por uno nuevo se vería como cancelado, y un `commit` pendiente reemplazado resuelve el mismo latest; el commit es un push **sin `--force`**: si `branch` se movió entre jobs, falla y el re-run lo resuelve | Dos syncs a la vez (aviso + cron) no se pisan; G6 cubre la idempotencia | Cancelar a medias |
| D11 | Mensaje del commit: `chore: Bump the engine to X.Y.Z` (prefijo sin corchetes, inglés, imperativo); cuerpo: versión anterior, digest nuevo, `released-version` si vino y URL del run. Autor `github-actions[bot]` | Formato del grupo; trazabilidad en git | Mensaje libre por input |
| D12 | **Nada interno en el repo (G18):** los fixtures y ejemplos usan nombres neutros; el gate de nombres públicos de `self-ci` ya recibe `INTERNAL_DENYLIST` (la lista la amplía una persona, §5.4) | Repo público | — |

### 2.4 Contratos (resumen; la fuente ejecutable son los `contracts/*.contract.yml`)

**`lego-engine-notify`** — inputs: `consumers-file` (string, obligatorio), `app-id` (string, obligatorio; viene de `vars`), `released-version` (string, obligatorio, `^[0-9]+\.[0-9]+\.[0-9]+$`).
Secret: `app-private-key` (**required: true**). Outputs: `notified` (JSON con los repos avisados). Job `notify`: `{contents: read}`.

**`lego-engine-sync`** — inputs: `data-file`, `ecr-repository` (nombre **literal**, sin plantillas), `aws-region`, `role-arn` (de `vars`, nunca literal), `branch`
(obligatorio, sin default), `verify-command` (obligatorio, sin default: no existe un «sin gate»), `exclude-versions` (string JSON, default `[]`), `deploy-workflow`,
`released-version` (opcional, informativo) y, para el toolchain de `verify`, `package-manager` (`pnpm`), `pnpm-version` (`""`; vacío = el campo `packageManager` del `package.json` de la **raíz**), `node-version` (`22`), `node-version-file`, `install-dirs` (`.`) y los cinco inputs opcionales del login del registry (`registry-role-arn`, `codeartifact-domain`, `codeartifact-domain-owner`, `codeartifact-repository`, `registry-scope`; todo o nada, desde `vars`). **Sin secrets.** Outputs: `decision`, `previous-version`, `version`, `digest`, `deploy-url`.

**Inputs de toolchain de `verify` (cierre de Q10, v2.3.0).** El v2.2.0 publicó `verify` sin `pnpm-version`: `setup-project` lo recibía vacío y tomaba `packageManager` del `package.json` de la raíz. Un consumidor con raíz Python (su `package.json` vive en `infra/` y no declara `packageManager`) fallaba en `setup-project`, antes de correr el gate. `pnpm-version` se declara **con el mismo nombre, tipo, default y descripción** que en `lego-aws-cicd` y `lego-aws-environment-deploy`, se valida con la **misma regla** (`scripts/lib/toolchain.sh`: vacío o numérico `N`, `N.N`, `N.N.N`; un tag como `latest`, un rango, una URL o un spec de paquete se rechazan) y solo lo reciben el paso `validate` (scope `toolchain`, antes de instalar) y `setup-project` del job `verify`. **Hueco encontrado al cerrarla:** `lego-aws-cicd` y `lego-aws-environment-deploy` declaraban `pnpm-version` pero **no lo validaban** (el único filtro era `pnpm/action-setup`, que lo resuelve desde la red); la regla compartida cierra los tres workflows a la vez. Enforcement: `EP-TOOLCHAIN` (declaración idéntica en workflow y contrato, validación previa a `setup-project`, único receptor), `PNPM1-3` en `test/bats/validate-inputs-pnpm.bats` y `EP-CALLER` (el caller del sandbox no pasa inputs que el contrato no declara ni omite uno obligatorio).

El caller del consumidor concede `{contents: write, actions: write, id-token: write}` (techo de los jobs) y fija el reusable por **tag exacto** (no `@vX`, ni rama, ni SHA).

### 2.5 Subcomandos de `engine-sync.sh` (cada uno se prueba aislado)

`validate` (entradas y `branch`; `resolve` lo repite antes de tocar AWS) · `resolve` (§D5) · `rewrite` (§D6) · `verify` (corre `verify-command` por `run-command.sh`, con el nombre del check en el error) · `commit` ·
`dispatch`. Cada subcomando escribe su parte del resumen (versión anterior → nueva, digest, decisión, URL del deploy). `resolve` emite `decision` (`noop|bumped|held|refused-downgrade`), `changed`, `previous-version`, `version`, `digest` y `held-versions`. `engine-notify.sh`: `validate` (§D8) · `repos` (lista para `repositories:`) · `dispatch`.

---

## 3. Guards de seguridad y el test que los hace cumplir

**Nomenclatura:** `G1–G19` son los guards del spec del consumidor (los números se conservan para no perder la trazabilidad); `EP-*` son los gates por disco nuevos de este repo.
Los gates **recorren el árbol** y **fallan si no encuentran sujetos**; las excepciones se declaran dos veces. Cada gate se **verifica en rojo** antes de cerrarlo.

### 3.1 Unitarias de los scripts (`test/bats/engine-sync.bats`, `engine-notify.bats`; `aws`, `gh`, `git` y `jq` falsos)

| # | Guard | Test |
|---|---|---|
| G1 | El sync nunca usa versión/digest del evento | `aws` falso devuelve `0.2.0`; `released-version=9.9.9` → el archivo queda en `0.2.0` |
| G2 | Solo tags `^[0-9]+\.[0-9]+\.[0-9]+$` | tags `latest`, `0.1`, `v0.1.0`, `0.2.0-rc1`, sin tag → ignorados; solo no-semver → falla «sin candidatos» |
| G3 | Orden numérico y sin downgrade | `0.10.0` gana a `0.9.0`; mayor `<` actual → falla y el archivo queda intacto |
| G4 | Edición estricta del archivo de datos | 0 o 2 coincidencias de `version`/`digest` → falla; hash antes = hash después |
| G5 | No se commitea si `verify-command` falla | verify con exit 1 → ningún `git commit`, error con el nombre del check |
| G6 | Idempotencia | segunda ejecución con el mismo latest → `noop`, exit 0, sin commit |
| G7 | El anillo es explícito | `branch` vacío o inexistente → rechazado **antes de tocar AWS** (el `aws` falso no registra llamadas); el push va solo a `branch` |
| G8 | `exclude-versions` | la mayor excluida → toma la siguiente; decisión `held` |
| G9 | El digest coincide con el del release | mismo `describe-images` falso → mismo digest que `image-publish.sh digest` (test de contrato) |
| G10 | Token de dispatch acotado | el paso del token usa `repositories:` derivado del archivo; archivo con otro owner, duplicados, 0 entradas o `workflow` con `/` → rechazado antes de mintear |
| G17 | Los errores no filtran internals | `aws` y `gh` falsos que fallan con el ARN del rol y un token en stderr → ni el resumen ni la salida los contienen |

### 3.2 Gates por disco (`test/gates/engine-propagation-flow.bats`)

| # | Guard | Test |
|---|---|---|
| EP-FAMILY | Todo `lego-engine-*.yml` tiene contrato y composite; **ninguno** cae en la familia sin nube; la lista de excepciones de `CF-*` no nombra `lego-engine-*` | carve-out por nombre en `gates.bash`; falla con 0 sujetos |
| EP-PERM | Permisos **exactos** por job: `resolve {contents: read, id-token: write}`, `verify {contents: read, id-token: write}` (con las condiciones de la enmienda v1.5.0: sin composite que asuma un rol de deploy y `registry-role-arn` en cada `setup-project`), `commit {contents: write, actions: write}`, `notify {contents: read}`; ningún otro job de ningún `lego-*` tiene `actions: write` (cierra H2) | `permissions.bats` (G2) enmendado + EP-PERM |
| EP-NOCALLERCODE | `verify-command` solo llega al paso del job `verify` (por `env:`, a `run-command.sh`); `resolve` y `commit` no lo reciben ni ejecutan nada de `inputs.*` | recorre los `env:` y `run:` de cada job |
| EP-ORDER | `verify` necesita `resolve` y corre solo con `changed == 'true'`; `commit` necesita ambos, exige `success` de `resolve` y `success` de `verify` (o `skipped` con `changed == 'false'`); ningún job usa `if: always()`; no hay `continue-on-error` | gate de flujo |
| EP-TOKEN | `app-private-key` solo en el `private-key` del paso que mintea; el token minteado solo en el `env:` del paso de dispatch; `permission-actions: write` y nada más; sin `ghp_`, `github_pat_`, `RELEASE_TOKEN` ni `secrets: inherit` en workflows, composites, contratos ni sandbox | gate |
| EP-NOSECRET | `lego-engine-sync` no declara secrets; `lego-engine-notify` solo `app-private-key` y `required: true` | contract-sync + EP |
| EP-NOTAG | Los callers de sandbox llaman a la plataforma por **tag exacto** y con los permisos del techo | recorre `test/sandbox/callers/engine-*.yml` |
| EP-NOREWRITE | El script nunca usa `--force`, `--force-with-lease`, `git tag`, ni `gh release`; el push va a `branch` | gate sobre `scripts/engine-*.sh` |
| EP-SAFE | Ningún `${{ inputs.* }}` dentro de `run:` (ya cubierto por el gate existente: se comprueba que **descubre** los workflows nuevos) | gate existente + verificación en rojo |
| EP-IAM | El ejemplo de política del rol de lectura contiene **solo** `ecr:DescribeImages` sobre un ARN con placeholders; sin acciones de escritura ni `ecr:GetAuthorizationToken` | `iam-docs.bats` extendido |

### 3.3 Gates existentes que deben **descubrir** los workflows nuevos (se verifica que no pasen en verde por no verlos)

`G2`, `G11`, `G12`/`contract-sync`, `G15`, `G23`, `FLOW*`, `PE-*`, `EN-*`, `T-DOC`, `CF-*` (que ahora **excluyen** la familia) y el gate de nombres públicos. Cada uno se comprueba
**en rojo** metiendo una violación en un `lego-engine-*.yml` de una copia y leyendo que el mensaje nombra el archivo.

---

## 4. Riesgos y puntos irreversibles

### 4.1 Irreversibles (parar y escalar si algo los toca)

| # | Qué | Por qué |
|---|---|---|
| I1 | Nombres de archivo de los reusables y `name:` de sus jobs (`notify`, `resolve`, `verify`, `commit`) | Quedan en los callers, en los required checks y, si la trust policy los usa, en IAM |
| I2 | Tag que consuma el primer caller | Un release publicado no se reescribe |
| I3 | El contrato del archivo de datos (D6) | Cada consumidor lo cumple; cambiarlo es un major |
| I4 | Nombre del workflow del consumidor que `notify` invoca (`workflow` del registro) | Referenciado por el productor |

### 4.2 Corregibles

| # | Riesgo | Mitigación |
|---|---|---|
| R1 | Tag mutable: quien tenga write en este repo puede mover `vX.Y.Z` y ejecutar código propio con los roles OIDC de los consumidores | **Precondición de la F1:** ruleset de tags `v*` sin `update` ni `delete` (§5.4), hoy inexistente. Deuda de plataforma que este spec agrava (suma una App key) |
| R2 | Un release malo se auto-aplica en el ambiente de integración | `verify-command` antes de commitear (G5) + `exclude-versions` (G8) |
| R3 | Migración incompatible del engine llega sola a la BD de integración | Fuera de este repo; lo cubre el spec del consumidor |
| R4 | Branch protection futura rechaza el commit del bot | `commit` falla con mensaje claro; pasar a PR con bypass explícito es otro spec |
| R5 | `actions: write` permite disparar **cualquier** workflow del consumidor | El token de la App se acota a los repos del registro y `deploy-workflow`/`workflow` son nombres explícitos validados (D8); el riesgo residual es el de un caller del consumidor mal escrito |

---

## 5. Plan por fases

Reglas: una fase = un commit coherente, en `main` (instrucción expresa del responsable para este trabajo); no se arranca la siguiente con la anterior en rojo.
Commits: `feat:`/`docs:`/`infra:`/`fix:`/`ref:` + inglés imperativo. **No** se crea ni se empuja ningún tag: lo libera una persona con `release.yml` (`dry_run` primero).

### 5.1 Sustituye al «Toca / No toca» de la F1 original

**Toca:** `.github/workflows/lego-engine-{notify,sync}.yml`, `.github/actions/engine-{notify,sync}/`, `scripts/engine-{notify,sync}.sh` y `scripts/lib/` (solo helpers nuevos), `contracts/lego-engine-*.contract.yml`,
`test/bats/engine-*.bats` y `gates-red-engine.bats`, `test/gates/engine-propagation-flow.bats` y las líneas de `test/gates/lib/gates.bash`, `permissions.bats` y `cloud-free.bats` que implementen el carve-out,
`test/fixtures/`, `test/sandbox/callers/engine-*.yml`, `docs/iam/`, `docs/runbook.md` (§13), `README.md`, `AGENTS.md`, `SPEC.md` (§0, una enmienda) y `docs/release-surface.yml` solo si un archivo nuevo no debe contar como superficie.
**No toca:** `lego-aws-image-publish`, `lego-aws-cicd`, `lego-aws-environment-deploy` ni sus composites/scripts, `release.yml`, `self-ci.yml`, los tags existentes, ningún repo consumidor.

### 5.2 Fases

| Fase | Objetivo | Tareas ordenadas | Aceptación (verificable) | Rollback | Checkpoint |
|---|---|---|---|---|---|
| **A — Tests primero** | Los guards G1–G10 y G17 existen como bats **antes** del código | 1. `test/fixtures/` neutros (`describe-images` con los casos de G2/G3/G8, archivo de datos válido/inválido, registro válido/inválido). 2. `aws`, `gh`, `git`, `jq` falsos en `test/bats/fakes`. 3. `engine-sync.bats` (G1–G9, G17) y `engine-notify.bats` (G10, G17). 4. **Verificar G2, G4 y G7 en rojo** contra un script mínimo que los incumple y pegar la salida | `bats test/bats/engine-*.bats`: G2, G4 y G7 fallan con el mensaje esperado; el resto falla por «script ausente» | revertir el commit | `test: Add the engine sync and notify bats with fakes` (prefijo a confirmar con Q4) |
| **B — Familia y gates** | La familia existe en los gates antes que los workflows | 1. `gate_discover_engine_workflows` y carve-out en `gate_discover_cloudfree_workflows`/`CF-*`. 2. Enmienda de G2 (§3.2 EP-PERM). 3. `engine-propagation-flow.bats` (EP-*) y `gates-red-engine.bats` (cada EP en rojo). 4. Ejemplos IAM + su test (EP-IAM) | `bats --recursive test/gates`: EP-* **fallan con 0 sujetos** (nadie existe aún) y el resto sigue verde | revertir el commit | `infra: Carve the engine family out of the cloud-free gates` |
| **C — Implementación** | Scripts, composites, workflows y contratos hacen pasar A y B | 1. Contratos. 2. `engine-sync.sh` por subcomando (D5, D6, D10). 3. `engine-notify.sh` (D8). 4. Composites. 5. Workflows con los permisos de D3. 6. Callers de sandbox. 7. Resumen del run | `bats --recursive test/bats test/gates` → `# fail 0` **y** sin `cancelled` ni `skipped` inesperados; `shellcheck` limpio; `yq`/`actionlint` si el repo ya los usa; self-ci verde en local | revertir el commit; sin tag no los llama nadie | **`feat: Add the engine notify and sync reusable workflows`** |
| **D — Documentación** | Nadie depende de explicaciones mías | AGENTS (familia, reglas, mapa), `SPEC.md §0` (enmienda), README, runbook §13 (alta de un consumidor con comandos **PowerShell**, rotación de la key, qué hacer si `notify` falla) | `T-DOC` y los gates de documentación verdes; el runbook no tiene TODO | revertir | `docs: Document the engine propagation family` |

Cada fase deja su estado en §7 y un prompt de retoma.

### 5.3 Pruebas de integración en dev

Ninguna en este repo (no hay ambiente de dev propio). Se cubren cuando el primer consumidor adopte el tag, fuera de este spec. Lo no verificable en local queda en §7 como **NO VERIFICADO**:
que un `workflow_dispatch` creado con `GITHUB_TOKEN` dispare run en el consumidor, el alcance real de `permission-actions` de la App, y que el digest del índice OCI resuelva igual en `describe-images` que en el publish.

### 5.4 Manual de una persona (bloquea el **tag**, no el código)

1. Agregar a `INTERNAL_DENYLIST` los nombres reales (producto, consumidor, ID de cuenta) y comprobar el gate en rojo.
2. Crear el ruleset de tags `v*` (`update` y `deletion` bloqueados) y verificarlo con `gh api repos/<org>/<repo>/rulesets`.
3. Crear la GitHub App del productor (`Actions: write` + `Metadata: read`, instalada solo en el productor y los consumidores) y cargar `app-id` en `vars` y la key en `secrets` **del productor**.
4. Cortar el release con `release.yml`: `dry_run` primero. Ruta de versión: minor (workflows nuevos = superficie), esperado `v2.2.0`; lo confirma `next-version.sh`.

---

## 6. Preguntas abiertas

| # | Pregunta | Bloquea | Recomendación |
|---|---|---|---|
| Q1 | ¿Se conserva el nombre `lego-engine-*` (fijado por el spec del consumidor) o se renombra a `lego-aws-engine-*`? | Fase B (I1) | **Conservar.** El nombre ya está en el spec aprobado del consumidor; la familia se talla por nombre y no arrastra telemetría. `notify` no usa nube, así que `lego-aws-*` le mentiría |
| Q2 | ¿Se aprueba el reparto en tres jobs (D3) en vez del job único del spec original? | Fase C | **Sí.** Evita que `verify-command` (código del consumidor) coexista con escritura y OIDC; cuesta dos runners más y un `needs` |
| Q3 | ¿`notify` mintea el token dentro del reusable (D7) o lo recibe el caller ya minteado? | Fase C | **Dentro:** el caller no maneja el token ni el pin de la acción de terceros, y EP-TOKEN lo hace cumplir en un solo sitio |
| Q4 | La F1 original pide **un** commit `feat: Add the engine notify and sync reusable workflows`; aquí hay cuatro (A–D) por la instrucción de «commits conforme avances». ¿El commit con ese mensaje es el de la fase C? | Fase A | **Sí:** el mensaje exacto va en C; A, B y D llevan los suyos |
| Q5 | ¿Se actualiza el «Toca / No toca» de la F1 en el spec del consumidor (§5.1 de este documento lo sustituye)? | Ninguna | **Sí, tras aprobar este spec:** lo edita quien mantiene ese repo para que los dos no diverjan en silencio |
| Q10 | (Numeración del spec del consumidor, donde viven Q6–Q9.) ¿`lego-engine-sync` expone `pnpm-version` para el toolchain de `verify`? v2.2.0 lo omitió | Cualquier consumidor con raíz Python | **Sí, v2.3.0** (cambio aditivo de contrato = minor): mismo nombre y descripción que en `lego-aws-cicd`, regla de validación compartida, forward solo a `setup-project`. **Cerrada** |

---

## 7. Estado y retoma (se actualiza al cerrar cada fase)

- **Hecho (2026-11-30):** spec aprobado v0.1; fase A (bats de G1–G10 y G17 con fakes, G2/G4/G7 verificados en rojo), fase B (familia tallada por nombre, G2 enmendado, gates `EP-*` y su rojo, ejemplos IAM), fase C (scripts, composites, workflows, contratos y callers de sandbox) y fase D (AGENTS, `SPEC.md §0`, README, `docs/iam/`, runbook §13). Cada una en su commit local de `main`; **sin push y sin tag**.
- **Evidencia del rojo de la fase A** (`bats test/bats/engine-sync.bats --filter 'G2:|G4:|G7:'` contra un stub ingenuo —orden léxico y sin filtro semver, sin recuento estricto del archivo de datos, sin comprobar la rama—, que no forma parte de ningún commit):

```
not ok 1 G2: latest, 0.1, v0.1.0, 0.2.0-rc1 and untagged images are ignored; a tag list that mixes latest and X.Y.Z still counts for the X.Y.Z
#   `[ "$(out version)" = 0.3.0 ]' failed
not ok 2 G2: with no X.Y.Z tag at all it fails with 'no candidate' and changes nothing
#   `[ "$status" -eq 1 ]' failed
not ok 3 G4: zero or two matches of version or digest fail (naming which and how many) and the file is byte for byte the same
# rewrite accepted: no-version
not ok 4 G4: a version or a digest that is not well formed is refused by rewrite before the file is touched
not ok 6 G7: an empty branch, and a checkout that is on another branch, are refused BEFORE any call to AWS
not ok 7 G7: a branch with characters outside a branch name (or '..') is refused
# accepted 'a b'
not ok 8 G7: the commit goes to the branch and ONLY there (HEAD:refs/heads/<branch>, never --force); on another branch nothing is pushed
```

- **Decisiones tomadas durante la ejecución (a revisar):**
  1. **`jq` real, no falso.** El spec pedía «`aws`, `gh`, `git` y `jq` falsos»; un `jq` falso reimplementaría el parser que se prueba. Los fakes son `aws`, `gh` y `git`; `jq` y `yq` son los reales.
  2. **H6** (toolchain de `verify`): `verify` lleva `id-token: write` solo para el login de lectura al registry, con las condiciones de la enmienda v1.5.0 de G2 (D3, EP-PERM).
  3. **`verify` solo corre con `changed == 'true'`**; `commit` usa `!cancelled()` para evaluarse cuando `verify` quedó `skipped` y reconcilia el deploy (D9).
  4. **`concurrency` solo en `commit`** (D10).
  5. **Semver estricto:** los candidatos cumplen `^(0|[1-9][0-9]*)\.…` (sin ceros a la izquierda), el mismo que emite `lego-aws-image-publish`; el spec decía `[0-9]+`.
  6. **Mismo `X.Y.Z` con otro digest en ECR** se corrige al digest de ECR (`bumped`): ECR es la fuente de verdad.
  7. **`held`** significa «hay una versión mayor excluida»; la acción (`changed`) es una salida aparte. `refused-downgrade` falla el run.
  8. **`validate` por alcances** (`ring,data,source,deploy,registry,released`): cada job valida solo lo que recibe.
  9. **`notify` también tiene composite** (`engine-notify`, H3) y `scripts/lib/sanitize.sh` es compartido por los dos scripts (G17).
- **Q10 (2026-11-30):** `pnpm-version` en `lego-engine-sync` (input, contrato, validación previa y forward a `setup-project` de `verify`), con la regla compartida también para `lego-aws-cicd` y `lego-aws-environment-deploy`. Release esperado `v2.3.0`; el sandbox caller y el trust policy de ejemplo pasan a ese tag.
- **No verificado:** todo lo de §5.3 y runbook §13.6.
- **Pendiente (lo hace una persona, §5.4):** ampliar `INTERNAL_DENYLIST`, ruleset de tags `v*`, crear la GitHub App y liberar el tag con `release.yml` (`dry_run` primero; minor esperado `v2.2.0`). Después: F2 en el repo consumidor, F3 en el productor.
- **Prompt para retomar:** «Lee `AGENTS.md` y `docs/specs/propagacion-de-releases/SPEC.md` de nextep-platform-workflows. La F1 está en `main` local (sin push ni tag). Verifica `bats --recursive test/bats test/gates` en WSL, revisa que el tag lo haya liberado una persona y que §5.4 esté hecho antes de que un consumidor fije el tag. No crees ni empujes tags.»
