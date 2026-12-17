# SPEC — `lego-aws-cicd`: modo `register-image` para `compute: ecs` (release minor)

> Un valor **nuevo y aditivo** del input existente `ecs-deploy-mode`: construye la imagen con un tag con prefijo de ambiente, **registra una revisión nueva del task definition**
> con esa imagen y apunta el service a ella, en vez de `update-service --force-new-deployment` sobre el task definition que ya existe.
> El default (`force-new-deployment`) **no cambia byte a byte**, incluido el push de `latest` en dev.
> **Estado: APROBADO 2026-12-17** por el responsable del repo. Ejecución en fases (§6); estado en §8.
>
> **Este repo es PÚBLICO.** Aquí no hay nombres de proyectos, organizaciones, dominios ni cuentas internas. En los ejemplos:
> `example-org`, `shop`, `<ACCOUNT>`, `<REGION>`.

---

## 1. Problema y alcance

**Problema.** `lego-aws-cicd` con `compute: ecs` solo soporta `force-new-deployment`: empuja la imagen con tag = SHA completo (y `latest` en dev) y hace
`update-service --force-new-deployment` **sin registrar** un task definition. Un proyecto cuyo task definition vive en IaC con el tag de la imagen **pineado**, y cuyo ECR es de
**tags inmutables**, no puede usarlo:

1. el segundo push de `latest` (dev) lo rechaza ECR inmutable;
2. el service reinicia la imagen vieja, porque el task definition no cambió: un `force-new-deployment` no cambia qué imagen corre;
3. el tag sin prefijo de ambiente cae fuera de las reglas de lifecycle del repositorio, que se escriben por prefijo.

**Entra:**
- El valor `register-image` de `ecs-deploy-mode` y dos inputs nuevos, `ecs-image-tag-prefix` y `ecs-image-tag-sha-length`, en `lego-aws-cicd` y su contrato.
- Validación en `scripts/validate-inputs.sh` (también rechaza valores desconocidos de `ecs-deploy-mode`).
- `scripts/ecs-register-image.sh` (nuevo) y la variable `PUSH_LATEST` en `scripts/build-push-image.sh` (el default conserva el comportamiento).
- El cableado en el composite `deploy-ecs` y en `lego-aws-cicd.yml`, un caller de sandbox, un gate nuevo (`ER-*`), un ejemplo IAM y la documentación.

**Queda fuera (explícito):**
- `lego-aws-environment-deploy` y cualquier otro workflow; la telemetría; `latest` en otros contextos (el modo por defecto lo sigue empujando en dev).
- Cualquier input que debilite la seguridad; cualquier cambio de permisos de jobs o secrets nuevos; tocar repos consumidores; Azure.
- Crear o editar el task definition en IaC, o reconciliar el drift entre la revisión registrada por el pipeline y la de la IaC (§4.2).
- Revertir automáticamente: el rollback es manual, por revisión (runbook).

---

## 2. Diseño

### 2.1 Contrato (aditivo)

| Input | Tipo | Default | Regla |
|---|---|---|---|
| `ecs-deploy-mode` | string | `force-new-deployment` | `force-new-deployment` o `register-image`; cualquier otro valor se rechaza. `register-image` solo con `compute: ecs` |
| `ecs-image-tag-prefix` | string | `""` | Plantilla resuelta con `resolve-template.sh` (placeholders `project`, `stage`, `env`, `region`; por ejemplo `{env}-`). Solo con `register-image` |
| `ecs-image-tag-sha-length` | number | `0` | `0` = SHA completo (40); si se da, entero **7..40**. Solo con `register-image` |

Sin secrets nuevos, sin outputs nuevos, **sin cambiar el `name:` de ningún job** (irreversible) y **sin cambiar permisos**. El tag resultante es `<prefijo resuelto><sha recortado>` y debe cumplir
`^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$` (la misma regla de `build-push-image.sh`). Como los placeholders necesitan valores, `validate-inputs.sh` resuelve la plantilla con
`project`, `environment` y `aws-region` del run y comprueba el tag con un SHA de 40 caracteres de relleno: un prefijo con `/` o espacios falla ahí, nombrando el input.

### 2.2 Secuencia de `deploy-ecs` en `register-image`

1. Resolver nombres (cluster, service, repositorio) **y el tag** con `scripts/ecs-image-tag.sh`: prefijo resuelto + SHA recortado. En el modo por defecto (prefijo vacío, largo 0) el tag es `github.sha` completo, como siempre.
2. Comprobar la configuración de runtime (sin cambios).
3. Login a ECR (sin cambios).
4. `build-push-image.sh` con `PUSH_LATEST=false`: empuja **solo** el tag; no empuja `latest` en **ningún** ambiente. La idempotencia por tag existente se conserva.
5. `ecs-register-image.sh` (nuevo), con la imagen que devolvió el paso 4:
   1. lee cluster y service de SSM (mismos inputs `ecs-cluster-ssm-param` / `ecs-service-ssm-param`);
   2. `describe-services` → task definition actual; `describe-task-definition --include TAGS`;
   3. reemplaza la imagen **solo** de los contenedores cuyo repositorio de imagen coincide con el repositorio recién empujado (cualquier tag previo); los sidecars no se tocan;
      si ninguno coincide, **falla nombrando el repositorio** (un servicio cuyo task definition no usa esta imagen no debe recibir un deploy «exitoso» que no cambió nada);
   4. arma la entrada de `register-task-definition` con una **lista blanca** de campos (`scripts/lib/ecs-register-fields`) y descarta los de solo lectura;
   5. registra la revisión y hace `update-service --task-definition <family>:<revision>`;
   6. espera estabilidad (acotada) y **comprueba que el service quedó en la revisión nueva**; si no, falla.
6. Idempotente: si el task definition actual ya usa **exactamente** esa imagen en todos los contenedores que coinciden, no registra otra revisión ni llama a `update-service`; igualmente espera estabilidad.
7. El log imprime solo `family:revision` anterior y nueva (para el rollback manual). Nunca un ARN completo ni un ID de cuenta.

### 2.3 Decisiones (con motivo)

| Decisión | Motivo | Alternativa descartada |
|---|---|---|
| Valor nuevo de `ecs-deploy-mode`, no un workflow nuevo | El input ya existía y estaba reservado para esto; los gates, la paridad y los callers siguen valiendo | Un `lego-aws-ecs-register` aparte (duplica el gate de calidad y la telemetría) |
| `PUSH_LATEST` como variable de `build-push-image.sh` cuyo default es «true solo en dev» | El modo por defecto queda byte a byte; el modo nuevo lo fuerza a `false` sin duplicar el script | Un segundo script de build; cambiar `ENVIRONMENT` (el tag `release` ya significa otra cosa en la familia de imágenes) |
| Lista blanca de campos en un archivo de datos (`scripts/lib/ecs-register-fields`) que el script y el gate leen | Un campo de solo lectura (`taskDefinitionArn`, `revision`, …) hace que `register-task-definition` falle; una lista negra se queda corta cuando AWS agrega un campo nuevo de solo lectura | Lista negra con `del(...)` |
| Incluir `enableFaultInjection` en la lista | Está en el skeleton del CLI v2.35 (verificado 2026-12-17, `register-task-definition --generate-cli-skeleton`); `describe-task-definition` solo lo devuelve si el CLI lo conoce, así que no rompe un CLI viejo, y omitirlo revertiría el ajuste en silencio. Es el único campo que el skeleton tiene y la lista del diseño no | Omitirlo |
| Después de `services-stable`, comprobar que el service apunta a la revisión **nueva** | Con el circuit breaker de despliegue activo, un rollout fallido vuelve a la revisión anterior y el service queda «estable»: `wait` saldría en verde con la imagen vieja | Confiar solo en `wait` |
| Espera con `aws ecs wait services-stable` | Acotada por el CLI (40 intentos × 15 s ≈ 10 min), sin `sleep` fijo | Polling propio (más código sin ganar nada) |
| Idempotencia por imagen en el task definition **actual**, no por tag en ECR | Un re-run tras un fallo parcial (imagen subida, revisión no registrada) debe registrar; uno tras un éxito no debe duplicar revisiones | Registrar siempre |
| Los errores de AWS pasan por `sanitize` | Un `AccessDenied` de ECS cita el ARN del rol y de la cuenta (convención G17 de la familia de propagación) | Imprimir el error crudo |

---

## 3. Guards y su test

> Un guard sin test es prosa. Los gates descubren sujetos **por disco** y fallan si no encuentran ninguno. Se verifican **en rojo** (§8).

| # | Guard | Test | Dónde |
|---|---|---|---|
| ER-V1 | `ecs-deploy-mode` desconocido, `register-image` sin `compute: ecs`, y `ecs-image-tag-prefix` / `ecs-image-tag-sha-length` con otro modo, se rechazan nombrando el input | `test/bats/validate-inputs-ecs-register.bats` | repo |
| ER-V2 | `sha-length` fuera de `0` y `7..40`, o no entero, se rechaza; el tag resuelto (prefijo + SHA) debe cumplir `^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$`; el prefijo solo admite los placeholders conocidos | `test/bats/validate-inputs-ecs-register.bats` | repo |
| G12 (existente) | El workflow coincide con su contrato (entradas, tipos, defaults, nombres de jobs) | `test/gates/contract-sync.bats` | repo |
| ER-WIRE | Todo composite que invoca `ecs-register-image.sh`: el paso de build fija `PUSH_LATEST` desde `deploy-mode` (`false` en `register-image`), el paso de registro solo corre en `register-image` y el de `force-new-deployment` en el resto; y el workflow pasa los tres inputs al composite | `test/gates/ecs-register-image.bats` | repo |
| ER-FIELDS | La lista blanca no contiene ningún campo de solo lectura (`taskDefinitionArn`, `revision`, `status`, `requiresAttributes`, `compatibilities`, `registeredAt`, `registeredBy`, `deregisteredAt`) y contiene los campos que el diseño exige | `test/gates/ecs-register-image.bats` | repo |
| ER-L | `register-image` nunca empuja `latest` (con `ENVIRONMENT=dev` también); sin `PUSH_LATEST` el comando de `docker build` / `push` es idéntico al de siempre | `test/bats/deploy-scripts.bats` | repo |
| ER-R | Solo cambian los contenedores cuyo repositorio coincide; los sidecars quedan intactos; sin coincidencia falla nombrando el repositorio | `test/bats/ecs-register-image.bats` | repo |
| ER-W | Ningún campo de solo lectura llega a `register-task-definition`; `tags` se conservan; los campos de la lista blanca se conservan | `test/bats/ecs-register-image.bats` (fixture realista) | repo |
| ER-I | Con la imagen ya en el task definition no se registra ni se actualiza el service, y se espera estabilidad | `test/bats/ecs-register-image.bats` | repo |
| ER-T | Si el service no estabiliza, o termina en una revisión distinta de la nueva, el script falla nombrando `family:revision` anterior y nueva | `test/bats/ecs-register-image.bats` | repo |
| ER-S | El log no contiene ARNs ni IDs de cuenta, ni siquiera cuando el error de AWS los cita | `test/bats/ecs-register-image.bats` | repo |
| ER-IAM | El ejemplo IAM: conjunto exacto de acciones, sin comodín, `DescribeTaskDefinition` / `RegisterTaskDefinition` como únicas con `Resource: "*"`, `iam:PassRole` con `iam:PassedToService = ecs-tasks.amazonaws.com` | `test/bats/iam-docs.bats` | repo |
| G2 (existente) | Permisos de jobs sin cambios: el job `deploy` conserva `{contents: read, pull-requests: write, id-token: write}`; sin secrets nuevos | `test/gates/permissions.bats` | repo |
| G18 (existente) | Los inputs nuevos están en la matriz de paridad y el paso nuevo lleva su `# parity:` | `test/gates/parity.bats` | repo |
| (existentes) | G3 acciones por SHA, G5 sin interpolación en `run:`, G10 sin inputs que debiliten, G11 composites sin referencias internas, `public-names` | los gates de siempre, que descubren los archivos nuevos solos | repo |

---

## 4. Riesgos y puntos irreversibles

### 4.1 Irreversibles
- **El nombre de los inputs** (`ecs-image-tag-prefix`, `ecs-image-tag-sha-length`) y el valor `register-image`: cambiarlos es una versión mayor.
- **La forma del tag** (`<prefijo><sha>`): las reglas de lifecycle de ECR y los pins de IaC del consumidor dependen de ella.
- **Una revisión de task definition registrada no se borra** desde este modo (solo se desregistra a mano): cada despliegue acumula una revisión. Es el comportamiento normal de ECS, no una fuga.

### 4.2 Corregibles / riesgos declarados
- **Drift con la IaC.** El pipeline registra una revisión fuera de la IaC; el siguiente deploy de la IaC registrará la suya con el tag que tenga pineado. Quien use este modo debe actualizar el pin en la IaC (o aceptar que el deploy de la IaC vuelve a la imagen pineada). El runbook lo dice.
- **Sin verificar contra un ECS real.** El modo nunca se corrió contra ECS: el comportamiento del CLI (campos devueltos por `describe-task-definition`, `ecs:TagResource` al registrar con tags, tiempos de `wait`) sale de la documentación y de un fixture realista, no de un run (§8).
- **Límite del wait.** `services-stable` espera ~10 min; un servicio más lento falla el paso aunque el rollout termine bien. Corregible con un input futuro, no se agrega ahora.
- **Un solo task definition por service.** Los servicios con varios contenedores del mismo repositorio los actualiza a todos (es lo esperado); con repositorios distintos, solo el del repositorio empujado.

---

## 5. Preguntas abiertas

| # | Pregunta | Bloquea | Propuesta |
|---|---|---|---|
| Q1 | ¿Se incluye `enableFaultInjection` en la lista blanca (no estaba en el diseño)? | Nada | Sí: está en el skeleton del CLI; omitirlo revertiría el ajuste en silencio (§2.3). Se reporta como desviación menor |
| Q2 | ¿`ecs-deploy-mode` en `lego-aws-environment-deploy`? | Nada | Fuera de alcance: ese flujo registra el task definition por IaC |

---

## 6. Plan por fases

Una fase = un commit coherente; no se avanza con la anterior en rojo. Rama `feat/modo-register-image-en-ecs`.

### F1 — Este spec *(commit `docs: Add the ecs register-image spec`)*
### F2 — Contrato y validación
- **Toca:** `contracts/lego-aws-cicd.contract.yml`, `.github/workflows/lego-aws-cicd.yml` (solo declarar los inputs, para que G12 pase), `scripts/validate-inputs.sh`, `scripts/ecs-image-tag.sh` (nuevo: la **única** definición del tag, que usan la validación y el deploy), `test/bats/validate-inputs-ecs-register.bats`, `test/bats/validate-inputs.bats` (solo el título de un test). **No toca:** composites, scripts de deploy.
- **Aceptación:** `bats test/bats/validate-inputs*.bats test/gates/contract-sync.bats` verde. **Rollback:** revertir el commit. **Checkpoint:** `feat: Validate the register-image inputs of the ecs deploy`.
### F3 — Scripts
- **Toca:** `scripts/build-push-image.sh` (`PUSH_LATEST`), `scripts/ecs-register-image.sh`, `scripts/lib/ecs-register-fields`, `test/bats/fakes/aws` (llamadas de ECS), `test/fixtures/ecs/*`, `test/bats/ecs-register-image.bats`, `test/bats/deploy-scripts.bats`. **No toca:** workflows ni composites.
- **Aceptación:** bats de F3 y shellcheck limpios. **Checkpoint:** `feat: Add the ecs register-image script`.
### F4 — Cableado y sandbox
- **Toca:** `.github/actions/deploy-ecs/action.yml`, `.github/workflows/lego-aws-cicd.yml` (paso del deploy), `docs/parity/matrix.yml`, `test/gates/ecs-register-image.bats`, `test/sandbox/callers/cicd-ecs-register-image.yml`.
- **Aceptación:** gates verdes y en rojo al romperlos (§8); actionlint limpio. **Checkpoint:** `feat: Wire the register-image mode into the ecs deploy`.
### F5 — Documentación e IAM
- **Toca:** `docs/runbook.md`, `AGENTS.md`, `README.md`, `docs/iam/*` (ejemplo y README), `test/bats/iam-docs.bats`. **Checkpoint:** `docs: Document the ecs register-image mode`.
### F6 — Verificación completa (sin commit propio salvo correcciones)
- Suite completa (`bats --recursive test/bats test/gates`), shellcheck, actionlint, gates nuevos en rojo, `scripts/next-version.sh` en solo lectura (se espera un bump **MINOR**).
### F7 — Entrega
- Relectura anti-internos del diff; push de la rama; PR contra `main`; CI de `self-ci` en verde.

Pruebas de integración en dev: **ninguna** marcada (el modo nunca se corrió contra un ECS real; la primera adopción en `dev` de un consumidor lo cierra).

---

## 7. Release

Característica nueva y aditiva (inputs con default, valor nuevo de un enum, scripts nuevos) ⇒ versión **menor**. El tag lo crea **solo** `release.yml` (manual, desde `main`, empezando por `dry_run`); el alias `v2` se mueve al release nuevo.

---

## 8. Estado y retoma

- **Estado: APROBADO 2026-12-17. F1 a F6 hechas; F7 (entrega) en curso.**
- **Hecho:** spec; contrato, inputs y validación (`ER-V1`, `ER-V2`, `scripts/ecs-image-tag.sh`); `PUSH_LATEST` y `scripts/ecs-register-image.sh` con su lista blanca (`scripts/lib/ecs-register-fields`) y fixture realista; cableado en el composite `deploy-ecs` y en `lego-aws-cicd.yml`; matriz de paridad (`H-19`); gate `ER-WIRE`, `ER-WIRE-WF`, `ER-FIELDS` verificados en rojo (`test/bats/gates-red-ecs-register.bats`); ejemplo IAM con su test; caller de sandbox; runbook §15, AGENTS y README.
- **Verificado:** `scripts/next-version.sh` calcula `v2.5.0` (**minor**) sobre `v2.4.0`; el alias `v2` lo mueve `release.yml`. Cada guard nuevo se rompió a propósito y falló nombrando el archivo o el test (contrato sin el input, validación de `compute` ausente, `PUSH_LATEST` sin cablear, campo de solo lectura en la lista, `if` del paso de registro, IAM con comodín, `sanitize` quitado, comprobación de la revisión final quitada).
- **No verificado:** el modo **nunca se corrió contra un ECS real** (§4.2); el `ecs:TagResource` al registrar con tags, los campos que devuelve `describe-task-definition` en otros tipos de lanzamiento y el tiempo de `services-stable` salen de la documentación. La primera adopción en `dev` de un consumidor lo cierra.
- **Pendiente:** merge del PR, release con `release.yml` (empezar por `dry_run`), un run real en `dev`.
- **Prompt de retoma:** *«Lee `docs/specs/ecs-registrar-imagen/SPEC.md` completo y ejecuta la fase pendiente (§6). Si la realidad contradice el spec, para y actualízalo primero. No crees ni muevas tags a mano. Reporta Hecho / Verificado / No verificado / Brechas.»*
