# AGENTS.md — nextep-platform-workflows

Este archivo es para ti, agente. Cumple lo que dice aquí y, si algo no encaja, **reporta en vez de improvisar**.

**Qué es este repo:** workflows reutilizables de GitHub Actions: `lego-aws-cicd` y `lego-aws-environment-deploy`
(implementados en P1; el eje es el **flujo**, el cómputo es el input `compute`). `lego-azure-satellite` sigue en diseño.
Idea: `README.md`. Contratos y plan: `SPEC.md` (**la enmienda de §0 manda sobre el resto**). Adopción y operación: `docs/runbook.md`.
**Estado:** P1 hecha y verificada solo en local. **No verificado:** spikes S1/S3/S4 y runs en `dev` (`docs/adr/`,
`test/sandbox/README.md`). Existen los tags `vX.Y.Z` y el alias `v1` (primer release `v1.0.0`). El detalle de fases vive en el spec P1 del repo privado de diseño.

> ## ⚠️ Este repo es PÚBLICO
> Todo lo que escribas aquí (código, ejemplos, mensajes de commit, issues, PRs, comentarios) lo puede leer
> cualquiera. **Nunca** incluyas:
> - nombres de proyectos, productos, clientes, tenants u organizaciones internas;
> - IDs de cuenta cloud, ARNs con cuenta real, suscripciones, tenants de directorio;
> - dominios, URLs, hostnames o IPs internos; correos o nombres de personas;
> - secretos, tokens, claves, ni valores "de ejemplo" que parezcan reales;
> - nombres de repositorios privados ni detalles de cómo está montada la infraestructura de nadie.
>
> Usa datos ficticios: organización `example-org`, proyecto `shop`, tenant `acme`, cuenta `<ACCOUNT>`,
> región `<REGION>`. Si un ejemplo necesita un ID, usa un placeholder (`<ACCOUNT>`), no un número.
> Si el usuario te pide algo que obliga a nombrar algo interno, **no lo escribas aquí**: sugiere dejarlo en un
> repositorio privado. Si dudas de si algo es interno, trátalo como si lo fuera.

## 1. Primero, ubícate

1. Lee `SPEC.md §0` (enmienda P1), `§14` y `§11` (fase, "Toca / No toca", tareas, aceptación) y el spec P1 si te lo dan.
2. Si el spec está en BORRADOR, **no implementes**. Propón cambios al spec.
3. Si la realidad contradice el spec: **detente y actualiza el spec primero**. No parches el código.
4. Lo marcado **[SPIKE]** en `SPEC.md §3` **no está verificado**: no lo des por cierto ni lo cites como hecho.

## 2. Si te piden usar estos workflows (modo consumidor)

- El pipeline de un proyecto es un **caller de pocas líneas** (`SPEC.md §5.2`):
  `uses: <org>/nextep-platform-workflows/.github/workflows/<workflow>.yml@v2` con `with:` y `secrets:`
  (`@v2` es el alias del último release de la línea 2; fija `@vX.Y.Z` si necesitas reproducibilidad exacta. `@v1` sigue disponible, congelado, para quien no migre).
  **No copies la lógica** a otro repo ni escribas un pipeline propio "parecido".
- El caller concede `permissions: { id-token: write, contents: read, pull-requests: write }`. Sin eso el
  workflow falla; no lo "arregles" quitando pasos.
- Rol y cuenta cloud entran por `vars` **del repo**, una por ambiente (`AWS_ROLE_ARN_DEV|STG|PROD`), **nunca literales**
  en el YAML. P1 **no usa GitHub Environments**: la barrera es `branch-map` + solo `workflow_dispatch` en
  `environment-deploy` + ruleset de ramas + trust policy de `prod` acotada a `main`.
- El id del job del caller es parte del nombre del *required check* (`<job-id> / <job-del-workflow>`): no lo cambies
  sin actualizar la branch protection.
- Los comandos del proyecto (lint, test, migrate, migrate-status, seed) son **inputs del caller**; los defaults son targets
  de `make` (`make lint`, `make test-ci`, `make migrate`, ...) y se sobreescriben por input (ver `contracts/` y
  `test/sandbox/callers/`). Si falta uno, el workflow falla nombrándolo.
- **Proyecto en Python** (`python-version` + `python-requirements`, v1.3.0): los dos van juntos y **todo requisito debe estar fijado** (`==` o `--hash=`); rangos, `-e`, URLs/VCS y `--index-url`/`--extra-index-url` se rechazan nombrando archivo y línea. Recomienda **un solo archivo compilado con hashes** (un `==` solo en lo directo no es un lockfile). Node sigue instalándose. Runbook §1.1.
- **Paquetes privados de CodeArtifact en el gate y los deploys** (`registry-role-arn`, `codeartifact-domain`, `codeartifact-domain-owner`, `codeartifact-repository` y `registry-scope`, v1.5.0): los cinco van juntos y desde `vars` del repo (nunca literales); vacíos no se asume ningún rol y todo queda como estaba. El rol es de SOLO lectura del registry y su trust policy se acota a repo + `job_workflow_ref`; sin `id-token` (por ejemplo un PR de un fork) el login falla nombrándolo. No pongas tokens ni `.npmrc` con credenciales: el token se pide por run y vive en un solo paso. Runbook §7.
- **Servicio sin base de datos** (`migrate: false` en `environment-deploy`, v1.3.0): apaga **toda** la etapa de BD y rechaza cualquier input `db-*` con valor; no lo infieras de inputs vacíos ni lo uses en un servicio que sí migra. Runbook §1.2.
- Para reportar telemetría DORA: `telemetry-url` y `telemetry-audience` desde `vars` del repo (nunca literales) y el workflow por **tag** (`@v2` o `@vX.Y.Z`): el colector valida que el `job_workflow_ref` sea `lego-*.yml@refs/tags/v…`, así que con `@main`, un SHA o una rama responde 403 y la métrica se pierde (el pipeline sigue verde). Reenviar = *Re-run job* `telemetry-phone-home` (runbook §4).
- **Publicar una imagen por tag** (`lego-aws-image-publish`, v1.6.0): el caller dispara solo por `push.tags` (`vX.Y.Z`), concede exactamente `{ id-token: write, contents: read }`, fija el reusable por **tag exacto** (`@v1.6.0`, el `job_workflow_ref` del rol lo nombra) y pasa `role-arn` desde `vars`. La etiqueta de la imagen es solo `X.Y.Z` (nunca `latest`); si ya existe en ECR no se reconstruye y se emite su digest. El consumidor fija `version` + `digest`. Runbook §10.
- **Propagar un release de un componente compartido a quien lo consume** (`lego-engine-notify` y `lego-engine-sync`, `docs/specs/propagacion-de-releases/SPEC.md`, runbook §13): el **productor** llama a `notify` después del job que publica (`needs:`, nunca `always()`) con un `consumers.yml` (lista de `{repo, workflow, ref}`, todos de su propia organización) y una GitHub App (`app-id` desde `vars`, `app-private-key` desde un secret **por nombre**, nunca `secrets: inherit` ni un PAT). Cada **consumidor** tiene un caller `engine-sync.yml` con `workflow_dispatch` (el aviso) y `schedule` (el reconciliador) que llama a `sync` con `branch` **explícito** (el anillo no tiene default), `verify-command` **obligatorio** (no existe un "sin gate"), `role-arn` desde `vars` (rol de SOLO lectura: `ecr:DescribeImages` sobre un repositorio) y el reusable por **tag exacto**. El aviso solo despierta: el consumidor lee la versión y el digest de ECR, nunca del evento. El archivo de datos debe tener **una** línea `version: 'X.Y.Z'` y **una** `digest: 'sha256:…'`. Un rollback es revertir el pin **y** agregar la versión mala a `exclude-versions`.
- **ECS con el task definition en IaC y ECR inmutable** (`ecs-deploy-mode: register-image`, solo `lego-aws-cicd` con `compute: ecs`, `docs/specs/ecs-registrar-imagen/SPEC.md`, runbook §15): el default `force-new-deployment` no cambia (tag = SHA, `latest` en dev, sin registrar nada). `register-image` empuja `<prefijo><sha>` (`ecs-image-tag-prefix`, plantilla con `{project}`, `{stage}`, `{env}`, `{region}`; `ecs-image-tag-sha-length`, `0` o `7..40`) **sin `latest` en ningún ambiente**, registra una revisión nueva del task definition del service con esa imagen (solo los contenedores del repositorio empujado; los sidecars no se tocan), apunta el service a ella y espera estabilidad. Los dos inputs de tag **solo** valen con `register-image` y este **solo** con `compute: ecs`; la validación nombra el input. El deploy role necesita los permisos extra de `docs/iam/deploy-role-ecs-register-image-policy.example.json` (`RegisterTaskDefinition` solo admite `Resource: "*"`; `iam:PassRole` acotado a `ecs-tasks`). El rollback es manual, por la revisión `previous` que imprime el log. No agregues un input para saltarte la espera ni para empujar `latest`.
- **Evidencia de paquetes `@nextep/*` en el resumen del run** (`packages-evidence`, boolean, default `true`, v1.7.0): `lego-node-ci` y el job `quality-and-security-gate` de `lego-aws-cicd` cierran con un bloque pensado para captura de pantalla (paquetes descubiertos por disco, versión/origen/integrity del lockfile, reglas de `nextep-guardrails` del paquete instalado y el resultado **real** de las validaciones). Es honesto por diseño: lee `steps.<id>.outcome`, corre con `always()`, y sin paquetes dice `n/a` (nunca un ✅). **Nunca falla el job.** No lo apagues para "limpiar" un ❌: arregla la causa. Runbook §11.
- **Checklist de evidencia al inicio del resumen** (`lego-aws-cicd` y `lego-aws-environment-deploy`, mismo input `packages-evidence`, runbook §14): el resumen del job `quality-and-security-gate` abre con un checklist corto (opt-in, por raíz paquete/reglas/guard, pipeline) y el detalle de siempre queda colapsado debajo. Se **deriva** de datos (findings, perfil, resultado real del guard, outcomes); cada fila que no es ✅ ni ➖ trae su `Fix:` resuelto en la misma celda. El caller no hace nada extra y no existe un input que lo baje. Un run con el bloque rojo «evidence could NOT be generated» no tiene checklist verificado; el job no falla por eso.
- **Tipo de cada raíz en la evidencia** (`root-kinds`, string JSON `{"<raíz>": "<tipo>"}`, opcional, en `lego-node-ci` y `lego-aws-cicd`): el caller **declara** el tipo (`iac | backend | frontend | platform`, vocabulario cerrado) y el bloque pasa de «lo que el repo declara» a «lo que el tipo exige». Un back o un front declara **dos** raíces (`{".":"backend","infra":"iac"}`); solo `iac` exige `@nextep/cdk-guardrails` (política en `contracts/package-profiles.yml`), los demás dicen `required: []` y lo dicen en el bloque. Un requerido faltante marca ❌ pero **el job nunca falla por eso**; un valor mal escrito sí falla el job. Una raíz con `cdk.json`/`aws-cdk-lib` no declarada `iac` es ❌. Vacío = la evidencia de siempre. No inventes paquetes en un tipo: entran con evidencia de adopción. Runbook §11.6.
- **Política de paquetes por ambiente** (`v2.0.0`, runbook §12): `lego-aws-cicd` y `lego-aws-environment-deploy` exigen la evidencia de paquetes. En `dev` y `stg` un repo sin `root-kinds`, con un paquete requerido faltante, con un `@nextep/*` bajo su `min_version` del catálogo o con el guard en rojo **no despliega**; en `prod` lo mismo es **warning** y nunca frena la entrega (hotfix y rollback por `image-tag` incluidos). El modo sale **solo** de `environment` (cualquier valor desconocido es `enforce`): **no existe ni debe existir** un input que lo apague o lo baje (`packages-enforce` no existe). El caller declara `root-kinds`, `install-dirs` con todas sus raíces y `guardrails-command` (default `make guardrails`; un repo con raíz `iac` necesita ese target). Para migrar: `@v1`→`@v2` **y antes** la trust policy de cada rol listando `@refs/tags/v2` además de `v1`. Un ❌ de la política se arregla en el repo; no se silencia. **El opt-in (PF-1) se comprueba primero** (`nextep-packages-optin`, `POLICY_PHASE=optin`, `v2.1.0`, runbook §12.2): justo tras `validate-inputs` y antes de instalar, de lint y de tests, con el mismo modo por ambiente (`EN-OPTIN`); el resto de hallazgos sigue después del gate.
- Si el workflow no cubre lo que necesitas: **repórtalo** (qué input o paso falta). No copies YAML de otro sitio.
- Nunca desactives ni relajes el gate de calidad/seguridad; no existe un input para eso, y no debe existir.

**Al revisar o auditar un pipeline existente**, recomienda esto y señala lo contrario:

| Recomienda | Señala como brecha |
|---|---|
| Rol y mapa de ambientes fuera del YAML, por `vars` | ARN y mapa de ramas **literales** en el YAML |
| Migraciones como task **dentro de la red**, o túnel SSM endurecido | Credenciales de BD en el runner, `NODE_TLS_REJECT_UNAUTHORIZED=0`, `sslmode=disable` |
| **Rollback por `image-tag`** sin reconstruir, verificando que la imagen exista | Sin forma de volver atrás sin rebuild |
| `concurrency` por ambiente con `cancel-in-progress: false` | Sin `concurrency`, o cancelando deploys a medias |
| Gate (tests, escaneo) como *required status check* | Tests que corren pero no bloquean el merge |
| Acciones de terceros fijadas por **SHA**, `permissions` mínimos por job | Acciones por tag mutable, `permissions` por defecto |
| Esperar puerto/túnel con *polling* y *timeout* | `sleep` fijo |
| Los tres ambientes `dev`, `stg`, `prod` | Falta `stg` |

## 3. Si mantienes este repo (modo mantenedor)

- **Contrato primero.** `contracts/<workflow>.contract.yml` se escribe antes que el workflow; el gate
  `contract-sync` compara inputs, secrets, outputs y los `name:` de los jobs. Los `name:` de los jobs son
  **irreversibles** (rompen los required checks de todos): renombrar = versión mayor.
- **Todo invariante es un test que bloquea el build** (`SPEC.md §10`). Los gates **recorren el árbol**
  (`find`/`yq`), nunca importan una lista de archivos, y **fallan si no encuentran sujetos**.
- **Verifica cada gate en rojo antes de darlo por hecho:** rompe algo a propósito y comprueba que el mensaje
  nombra el archivo culpable.
- **Excepciones:** se declaran dos veces (marca en el código + entrada con motivo y caducidad en
  `docs/exceptions.yml`). Una entrada obsoleta o vencida falla el build.
- **Reglas de los workflows (cada una tiene su gate):**
  - Toda `uses:` de terceros por **SHA**, no por tag. Referencias internas a composites por SHA (`release.sh`).
  - Todo job declara `permissions:` mínimos; `id-token: write` solo en los jobs que asumen el rol (`database-migration`, `deploy`, `infra-deploy`, `post-deploy`) y en `telemetry-phone-home`, que lo usa para un token del colector (nunca de una nube) con permisos exactos `{contents: read, id-token: write}`, sin checkout, sin comandos del caller y sin credenciales cloud. En las familias de paquetes (`lego-aws-package-*`) y de imágenes (`lego-aws-image-*`), `publish` lo tiene con permisos exactos `{contents: read, id-token: write}`. En la familia de propagación (`lego-engine-*`), `resolve` (rol de SOLO lectura de ECR, sin código del consumidor) y `verify` (solo el login de lectura al registry de `setup-project`), con permisos exactos `{contents: read, id-token: write}`; `actions: write` solo en `commit` de `lego-engine-sync`. Enmienda del login del registry (v1.5.0): también `quality-and-security-gate` de `lego-aws-cicd` y `lego-aws-environment-deploy`, solo para instalar paquetes privados con un rol de SOLO lectura del registry; G2 exige permisos exactos (`contents: read`, `pull-requests: write` opcional, `id-token: write`), ningún paso que asuma un rol de deploy y `registry-role-arn` en cada `setup-project`.
  - **Familia sin nube** (`lego-*` que no es `lego-aws-*`: `lego-node-ci`, `lego-package-release`; runbook §9): sin rol, sin `id-token`, sin telemetría. El único secret permitido es `INTERNAL_DENYLIST` (opcional, solo `lego-node-ci` y `lego-package-release`, solo en el `env:` del paso de test; en el release, el del job `gate`, nunca el de `release`); el token del run solo en el `env:` de un paso del composite que usa el job `release`. `contents: write` solo en ese job (`release`), con permisos exactos `{contents: write}`, sin checkout ni código del repo del caller; un Release publicado no se reescribe (nunca `--clobber`). Gates `CF-*` en `test/gates/cloud-free.bats`. **Un workflow nuevo con otro nombre queda en esta familia por defecto**, la más estricta: los gates descubren `lego-*.yml`, no `lego-aws-*.yml`.
  - **Familia de imágenes** (`lego-aws-image-*`, `docs/specs/imagen-por-tag/SPEC.md`): un solo job `publish`, sin `needs` ni `if`, con permisos exactos `{contents: read, id-token: write}`; el orden es validar → `aws-oidc` → login a ECR → build → digest (GI-F2); ningún paso corre un comando del caller; **nunca `latest`** y el build fuerza `ENVIRONMENT=release` (GI-F3); sin secrets, sin telemetría. Se talla de la familia de deploy **por nombre** (`gate_discover_image_workflows`); gates `GI-*` en `test/gates/image-publish-flow.bats`.
  - **Familia de propagación** (`lego-engine-*`, `docs/specs/propagacion-de-releases/SPEC.md`): se talla de la familia sin nube **por nombre** (`gate_discover_cloudfree_workflows` la excluye, `gate_discover_engine_workflows` la descubre); los nombres de archivo y de job (`notify`; `resolve`, `verify`, `commit`) son irreversibles. `notify`: `{contents: read}`; el secret `app-private-key` solo alimenta el paso que mintea el token (`actions/create-github-app-token` por SHA, limitado a `owner` + `repositories` del registro y a `permission-actions: write`), y ese token solo alimenta el paso de dispatch; el registro se valida **antes** de mintear (otra organización, duplicados, ref inválido o cero entradas fallan). `sync` son **tres jobs** para que el código del consumidor nunca coincida con un permiso de escritura: `resolve` `{contents: read, id-token: write}` (rol de lectura, sin código del consumidor), `verify` `{contents: read, id-token: write}` (el **único** que ejecuta `verify-command`; el `id-token` es solo para el login de lectura al registry de `setup-project`; corre solo si `changed`) y `commit` `{contents: write, actions: write}` (sin `id-token`, sin código del consumidor, sin pasos `run:`; el único con `concurrency`, `cancel-in-progress: false`; el push es solo `HEAD:refs/heads/<branch>`, jamás `--force`, tags ni releases). `G2` está enmendado (id-token solo en `resolve` y `verify`; `actions: write` solo en `commit`). Sin telemetría, sin ambiente, sin `latest`. Gates `EP-*` en `test/gates/engine-propagation-flow.bats` (cada uno en rojo en `test/bats/gates-red-engine.bats`); los guards de los scripts, en `test/bats/engine-{sync,notify}.bats`. Los errores de AWS/git/GitHub pasan por `sanitize` (`scripts/lib/sanitize.sh`): nunca imprimen un ARN, una cuenta ni un token.
  - **Evidencia de paquetes** (`nextep-packages-evidence` + `scripts/packages-evidence.sh`, runbook §11): reporte, no gate. Sin permisos nuevos, sin red, sin secretos; el script nunca falla el job (G-COE prohíbe `continue-on-error` aquí). Gates `PE-*` en `test/gates/packages-evidence.bats`: el paso invocado con `always()` y apagable por `inputs.packages-evidence` (PE-ALWAYS); las validaciones son `steps.<id>.outcome` de pasos que existen, corren antes y son validaciones (`node-ci`, `quality-gate`), y **toda** validación del job está reportada (PE-OUTCOME); el input es boolean con default `true` en workflow y contrato (PE-INPUT); los workflows obligatorios se declaran dos veces, en el gate y en disco (PE-REQUIRED); el script no usa red, instaladores ni secretos y corre el binario con `env -i` desde `./node_modules/.bin` (PE-SAFE). Un job nuevo con validaciones que se te olvide reportar rompe el build: añádelas al bloque, no al gate.
  - **Checklist de evidencia** (`scripts/evidence.sh`, `scripts/lib/evidence.sh`, composites `evidence-begin` y `nextep-evidence-summary`, `contracts/evidence-checks.yml`, `docs/evidence-surface.yml`, runbook §14): un solo escritor, dos capas. `evidence-begin` (primer paso tras el checkout) crea un buffer privado y exporta `NEXTEP_EVIDENCE_DIR`; los escritores (opt-in, policy, evidence, comandos del repo) escriben a una *part* con `summary_target`, y `nextep-evidence-summary` (`always()`, antes del `Stamp the end`) compone el resumen real en un proceso hijo: **nunca falla el job**. El status de una fila lo deriva `ev_status_*`, nadie escribe `pass` a mano; los textos y los `Fix` viven en el catálogo; el modo sale de `enforcement_mode`. Gates `EV-*` en `test/gates/evidence.bats` (cada uno en rojo en `test/bats/gates-red-evidence.bats`): `EV-CATALOG`, `EV-FIX`, `EV-NOLITERAL`, `EV-WIRING`, `EV-OUTCOME`, `EV-SINGLE-WRITER` (solo el motor nombra `GITHUB_STEP_SUMMARY`; el resto se declara en `docs/evidence-surface.yml`), `EV-SURFACE` (todo `lego-*.yml` declarado `compose`/`summary-format`/`exempt` con motivo), `EV-SAFE`. `G4` se enmienda para una sola línea: `evidence.sh` exporta `NEXTEP_EVIDENCE_DIR` por `GITHUB_ENV`. El composite `nextep-packages-evidence` y los gates `PE-*` **conviven** (lo usa `lego-node-ci`; en los dos workflows de deploy escribe la part `40-packages`). Los demás workflows `lego-*` son `exempt` («pending until F1 is proven») hasta probar el mecanismo en un run real. Un workflow nuevo sin declarar en `docs/evidence-surface.yml` rompe el build.
  - **Política de paquetes por ambiente** (`scripts/lib/enforcement.sh`, `scripts/packages-policy.sh`, `scripts/package-guardrails.sh`, runbook §12): la **única** función ambiente→modo es `enforcement_mode` (`dev`/`stg` enforce, `prod` warn, lo demás enforce); ningún script, composite ni workflow compara un ambiente para decidir un modo ni escribe el modo como literal (`EN-SINGLE`); todo paso que llega a `run-command.sh` pasa `APP_ENV` y recibe `NEXTEP_GUARDRAILS_MODE` (`EN-ENV`); el guard y la policy van en el job de gate de los dos workflows de deploy, en orden, con `!cancelled()` y sin `continue-on-error` (`EN-WIRE`, `EN-COE`); ningún input baja la política (`EN-NOKNOB`, el único permitido es `guardrails-command`, un string); el guard y la policy no usan red, secretos ni `id-token` (`EN-SAFE`, `EN-SAFE-GUARD`). El resultado real del guard viaja en `outputs.result` (`pass|fail|warn|missing|skipped`) y la evidencia lo lee de ahí (`PE-OUTCOME`): el `outcome` de un paso que solo avisa sería `success`. El catálogo `packages:` de `contracts/package-profiles.yml` (`min_version`/`recommended_version`, semver `X.Y.Z`) lo valida `RK-PROFILES`; subir un `min_version` pone en rojo dev/stg de todo repo debajo sin que haya cambiado nada: es un cambio revisado, el empujón normal es `recommended_version`. Un major (`v2.0.0`) nunca es automático: `version` explícita y trust policies antes.
  - **Un composite no referencia a otro composite** (gate G11): el SHA de release se escribe solo en los workflows. La cuenta AWS nunca es input ni literal (GH5): sale del output `account-id` de `aws-oidc`.
  - **Nunca** `${{ inputs.* }}` ni `${{ github.event.* }}` dentro de `run:`: pásalos por `env:`.
  - **Nunca** `pull_request_target` con código del PR, ni `NODE_TLS_REJECT_UNAUTHORIZED`.
  - Credenciales: `::add-mask::` antes del primer uso, solo en el `env:` del paso que las necesita, nunca en
    `$GITHUB_ENV`, nunca impresas.
  - `continue-on-error: true` **solo** en telemetría y reporte (en el job y en el paso); el gate, la migración y el deploy fallan de verdad.
  - Telemetría: solo los campos de `contracts/telemetry.schema.json` (`additionalProperties: false`; su hash canónico lo fija el gate T1). Añadir un campo = nueva `schema_version` en este repo **y** en el colector. Nada de personas (`actor`) ni firmas con secreto compartido (el diseño anterior, sustituido). `telemetry-audience` es un slug sin puntos (T2): nunca una audiencia de una nube. Spec: `docs/specs/telemetria-dora/SPEC.md`.
- **Scripts:** bash con `set -euo pipefail`, `shellcheck` limpio y un test `bats` con `aws`/`az`/`curl` falsos.
- **Releases:** los tags `vX.Y.Z` y el alias `vX` los crea **solo** `release.yml` (sus rulesets se configuran a mano en GitHub). **Nunca** crees, muevas ni
  borres un tag a mano, ni siquiera para probar. `release.yml` es **un solo workflow manual** (`workflow_dispatch` desde `main`): `scripts/next-version.sh` compara `main`
  con el último release (archivos de superficie, contratos, tipos de commit) y **calcula la versión** o dice que no hay nada que liberar; exige el CI verde (los jobs requeridos
  se leen de `self-ci.yml`, no se listan a mano); `dry_run` publica el plan y no cambia nada; al final verifica en el remoto que `vX.Y.Z` y `vX` son el mismo commit.
  Procedimiento y errores: `docs/runbook.md` §8. Reglas: **empieza siempre por `dry_run`**; una versión **mayor nunca es automática** (un cambio incompatible exige `version`
  explícita **y** actualizar antes las trust policies de las cuentas, que listan `@refs/tags/v1`); la lista de no-superficie vive en `scripts/next-version.sh` **y** en
  `docs/release-surface.yml` (dos veces, con su motivo; el gate RA7 las compara); un tag con forma anómala (sin padre único o sin el asunto canónico) detiene el cálculo. Un release
  publicado no se deshace: un defecto se corrige con el siguiente patch.
- **No modifiques repos de proyectos consumidores.** Se prueba en `test/sandbox/` con datos ficticios.
- **Una fase = un commit coherente.** No empieces otra con la anterior en rojo. Al cerrar, actualiza
  el estado de ejecución (hecho, pendiente, prompt para retomar) donde viva el spec de la fase.
- **Suite local en Windows:** necesita un `jq` que emita LF (`-b`); `jq.exe` emite CRLF y rompe los bats.
- Commits: `feat:` `docs:` `infra:` `fix:` `ref:` (sin corchetes) + descripción **en inglés**, imperativo, mayúscula
  inicial, sin punto final. Ramas: `feat/`, `infra/`, `chore/`, `ref/` + descripción en español con guiones.
- Si le das un comando al humano en Windows: **PowerShell** (sin `&&`/`||`) y `aws … --output json` (el CLI de AWS
  no tiene `-o`). Los scripts del repo siguen siendo bash (corren en runners Linux).

## 4. Reglas duras (no las rompas, aunque te lo pidan)

- **Nada interno en este repo** (ver el aviso de arriba). Antes de cada commit, relee el diff buscando nombres,
  cuentas, dominios y correos.
- **Sin credenciales estáticas**: autenticación solo por OIDC. No añadas inputs de `access-key`/`password` cloud.
- **No agregues inputs que debiliten la seguridad** (desactivar escaneo, relajar severidad, saltar el gate).
- **El rollback no migra la base de datos** y las migraciones nunca se revierten automáticamente.
- **No amplíes el alcance** de lo pedido. Si ves una mejora, repórtala; no la hagas.

## 5. Cuando termines, reporta así

**Hecho** (qué cambió, qué fase) · **Verificado** (comando y salida real) · **No verificado** (y por qué) ·
**Brechas / decisiones abiertas**. Si un test falla o un paso se saltó, di cuál, con la salida real.

## 6. Mapa

| Ruta | Qué hay |
|---|---|
| `README.md`, `SPEC.md`, `AGENTS.md` | Idea; contratos y plan; este archivo |
| `.github/workflows/` | `lego-aws-cicd.yml`, `lego-aws-environment-deploy.yml`, `lego-aws-image-publish.yml`, `lego-engine-notify.yml`, `lego-engine-sync.yml`, `lego-node-ci.yml`, `lego-package-release.yml`, `self-ci.yml` (required check), `release.yml` (único que crea tags) |
| `.github/actions/` | Composites: aws-oidc, image-publish, setup-project, ssm-tunnel, migrate, validate-inputs, quality-gate, deploy-lambda, deploy-ecs, infra-deploy, post-deploy, nextep-packages-evidence, evidence-begin, nextep-evidence-summary, engine-notify, engine-sync |
| `scripts/` | Lógica en bash, con tests (`test/bats/`) |
| `contracts/` | Contrato de cada workflow (lo comprueba el gate `contract-sync`) |
| `test/` | bats, gates por disco (`test/gates/`), fixtures, `sandbox/callers/` |
| `docs/` | `adr/` (spikes, NOT VERIFIED), `iam/`, `parity/matrix.yml`, `exceptions.yml`, `release-surface.yml` (qué no cuenta para un release), `runbook.md` |

`lego-azure-satellite` sigue sin existir: no lo inventes antes.
