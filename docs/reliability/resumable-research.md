# Investigación reanudable con Omega

Frontbot ejecuta `research → verify → draft` en el sidecar. El trabajo se identifica por `run_id`. Si el sidecar se interrumpe, la app reenvía una vez la misma solicitud, incluidas las capturas originales. El borrador llega al calendario para revisión humana.

## Reproducir una caída y dos reanudaciones

Desde la raíz del repositorio, instala las dependencias una vez con `npm ci --prefix agent`. La versión fijada de [@future-agi/omega-core en npm](https://www.npmjs.com/package/@future-agi/omega-core/v/1.17.6) es 1.17.6. [Omega requiere Node 22.18.0 o posterior](https://docs.futureagi.com/docs/omega/reference/supported-environments). Puedes comprobar los metadatos publicados con `npm view @future-agi/omega-core@1.17.6 version engines`.

Las pruebas siguientes se ejecutan sin red, claves ni cuentas.

```sh
cd agent
npm test -- test/research-recovery.test.ts -t 'mata el sidecar'
npm test -- test/research-recovery.test.ts -t 'simultáneas'
npm test -- test/research-recovery.test.ts test/research-permissions.test.ts test/research-safety.test.ts
```

Para repetir esas pruebas con la versión mínima de Node desde `agent/`, usa el comando siguiente. La primera ejecución descarga Node si falta en la caché de npm.

```sh
npm exec --yes --package=node@22.18.0 -- node node_modules/vitest/vitest.mjs run test/research-recovery.test.ts test/research-permissions.test.ts test/research-safety.test.ts
```

1. Vitest lanza un proceso Node con el servidor JSON-RPC real y un `Runner` de prueba. El proceso recibe las capturas de un archivo histórico. Cuando entra en `verify`, avisa por IPC y queda bloqueado. El padre le envía `SIGKILL` y espera a que termine.
2. La prueba abre `SqliteWorkflowRunStore` y comprueba que el checkpoint contiene `completedNodeIds = ["research"]` y `nextNodeIds = ["verify"]`. Relanza el servidor con la misma carpeta y el mismo `run_id`. El historial de llamadas debe ser `research, verify, verify, draft`. La primera verificación fue interrumpida. Una tercera solicitud recupera la respuesta idéntica.
3. En la prueba simultánea, dos procesos compiten por el mismo trabajo. El primero que entra en `verify` espera al otro. Debe haber un resultado `pending_review`, un error `reliability_in_progress` y una sola fila con la clave `archive:draft`.
4. Otros casos enfrentan fuentes de 1995 y 1996, comprueban una cita inventada, corrompen dos veces el último checkpoint, dañan la cabecera del registro y dejan un trabajo sin checkpoints válidos. Cada prueba usa un directorio temporal nuevo.

Para verificar el post real en SQLite y ejecutar las suites completas, vuelve a la raíz del repositorio.

```sh
(cd agent && npm test && npm run typecheck && npm run build)
(cd app && FRONTBOT_NODE="$(command -v node)" swift test --filter AgentClientCallTests < /dev/null)
(cd app && FRONTBOT_NODE="$(command -v node)" swift test < /dev/null)
```

La prueba nativa reabre el sidecar y entrega ambas respuestas a `createReliabilityDraft`. Deben quedar un solo post en estado `.draft` y una evaluación. Otra prueba comprueba que el reenvío por caída se limite a `research.run`.

## Contrato y límites

La app llama a `research.run` por JSON-RPC sobre stdio. El siguiente ejemplo usa la fila de IANA incluida en el proyecto y se ejecuta sin modelo.

```json
{"jsonrpc":"2.0","id":1,"method":"research.run","params":{"run_id":"iana-01","topic":"HTTP 404","sources":[],"demo":true,"shareBrand":false,"forbiddenPhrases":[]}}
```

El cliente debe mantener abierta la entrada estándar hasta recibir la respuesta. El método anterior `reliability.run` traduce `runId` al mismo contrato. `reliability.retry` vuelve a evaluar una edición del usuario de manera independiente.

- **Research.** Para una ejecución real, Swift captura hasta tres fuentes públicas HTTPS y entrega su identificador, URL, fecha y texto UTF-8. Se exige `authorizeModel: true`. El modelo recibe el tema, los identificadores y el texto. Sus propuestas tienen que identificar las fuentes y citar fragmentos literales.
- **Verify.** El verificador comprueba cada fragmento contra su captura y vincula la evidencia con la afirmación. Los valores estructurados de la demo se comparan de forma local. El juez de prosa debe devolver una cita presente en el fragmento para respaldar o contradecir una afirmación. Una respuesta inválida del juez se consulta una segunda vez. Se verifican hasta cuatro afirmaciones a la vez. Una contradicción tiene prioridad. `report.claims[].verdict` distingue `corroborated`, `contradicted` e `insufficient`. Se conservan los estados detallados y los motivos del inspector.
- **Draft.** El modelo ordena únicamente identificadores de afirmaciones corroboradas. Si se autoriza `shareBrand`, recibe también la guía. Frontbot comprueba los identificadores, compone el texto y aplica la evaluación local. Si el texto supera `maxLength`, el límite de la red elegida, se omiten afirmaciones completas. Sin respaldo devuelve `insufficient_evidence` y un cuerpo vacío. Swift no crea un post vacío. Una evaluación aprobatoria sigue requiriendo revisión, aprobación y publicación manuales.

El modo interno `research` usa el `ProviderRunner` existente. La interfaz nativa mantiene Claude con autorización explícita. El RPC también admite `provider: "codex"` con `model` y `codex_runtime` explícitos (`session` o `api`). La sesión usa el directorio de Frontbot y nunca recurre a la clave de API al fallar. Ningún nodo ofrece al modelo herramientas de escritura, navegación, shell, skills, memoria, trading o publicación. Las tres funciones registradas en Omega pertenecen al grafo y quedan fuera del catálogo de herramientas del modelo.

## Persistencia y recuperación

`agent/src/workflows/research/` registra los nodos y las aristas en `AgentWorkflowRunner`. Omega ejecuta `run` o `resume` y entrega el resultado de cada nodo al siguiente por referencia. Con `durability: "sync"`, la siguiente etapa espera a que `SqliteWorkflowRunStore.appendCheckpoint` confirme el checkpoint. La ubicación parte de `FRONTBOT_DATA_DIR`, que Swift fija a la raíz del perfil.

| Ubicación relativa al perfil | Contenido |
| --- | --- |
| `research/omega.sqlite` | Registros y checkpoints de Omega por `run_id`, con referencias a los resultados. |
| `research/effects/<sha256 del run_id>.sqlite` | Huella de la solicitud, capturas, afirmaciones, evidencia, veredictos y respuesta final. Cada resultado tiene una clave única. |
| `frontbot.sqlite` | Post, relación con el trabajo y evaluaciones que ya guarda la app. |

[Omega documenta los límites de la reanudación concurrente](https://docs.futureagi.com/docs/omega/how-to/workflows/keep-workflow-state-on-a-thread-details). Antes de leer el checkpoint, Frontbot adquiere el bloqueo exclusivo del archivo de efectos de ese trabajo. Lo mantiene entre transacciones hasta cerrar la conexión. El sistema operativo libera el bloqueo al morir el proceso. Trabajos con otros identificadores pueden avanzar a la vez.

Las claves `<run_id>:<etapa>` cubren la ventana entre confirmar el resultado y guardar el checkpoint. Cada par de afirmación y fragmento verificado también tiene una clave. Una consulta interrumpida antes de guardar su respuesta puede repetirse y consumir cuota. La transacción nativa deduplica el post por el mismo identificador.

Al reanudar hay que enviar los mismos parámetros y capturas. Un cambio de entrada o proveedor produce `research_run_conflict`. Los checkpoints se validan por formato, trabajo y suma de comprobación. Si Omega 1.17.6 no puede leer una fila o la cabecera por daños en el JSON, Frontbot abre la base en modo de solo lectura y reconstruye el registro con los checkpoints intactos mediante el SDK. Este paso depende del formato de esa versión. Sin un checkpoint válido en un historial existente se devuelve `research_checkpoint_invalid` y se detiene el trabajo.

Los resultados locales contienen texto de las fuentes y del borrador. Los archivos tienen permisos privados y no incluyen la solicitud completa, claves de configuración ni errores crudos del proveedor. La salida estándar del sidecar queda reservada para JSON-RPC. Si una investigación falla, repetir el mismo encargo desde la hoja reutiliza su identificador y sus capturas mientras la app siga abierta. Reiniciar la app o cambiar algún dato crea otro identificador.

La tabla `researchRun` de `frontbot.sqlite` relaciona cada trabajo con su marca desde antes de enviarlo. Al borrar la marca se borran sus archivos de `research/effects`. En `research/omega.sqlite` quedan solo identificadores y referencias, sin textos.

## Prueba independiente con modelo real

Esta prueba manual consume cuota de la sesión de Codex conectada en Frontbot. Envía una fila pública de IANA y un tema fijo. Comprueba que el resultado incluya «Not Found» y que el mismo ID reproduzca la respuesta. El script usa el sidecar y deja el resultado pendiente de revisión. Para ver un post en el calendario, usa la interfaz nativa.

```sh
cd agent
npm run build
SMOKE_MODEL=gpt-6-luna node scripts/research-smoke.mjs --live iana-01
```

Usa un modelo disponible en tu sesión. Para probar Claude desde la app, abre Calendario → Agent Reliability, desactiva la demo, introduce un tema y una fuente pública de texto, y autoriza el envío. Ninguna de las dos pruebas con modelo real forma parte de las suites automáticas.

## Qué cambió desde el 15 de diciembre de 2026

La referencia de Git de esta rama al 15 de diciembre es `33a9255` (5 de diciembre). Se puede comprobar con `git log -1 --before=2026-12-15 --format='%h %as %s'`.

| Procedencia | Alcance |
| --- | --- |
| En la referencia de Git | SwiftUI, SQLite con GRDB, JSON-RPC, Claude y Codex, permisos, borradores y publicación manual. |
| Cambios locales de Agent Reliability presentes al empezar | Captura en Swift, contratos de evidencia, verificador, evaluación local de Future AGI, trazas, demo IANA, inspector, historial y deduplicación del post. Git no permite fechar por separado estos cambios sin commit. |
| Añadido en este trabajo | Dependencia de Omega, grafo y checkpoints síncronos, integración con Runner, modo sin herramientas, protección entre procesos, claves de idempotencia por etapa y veredicto, recuperación al reiniciar el sidecar, pruebas de caída, corrupción y concurrencia y prueba manual de Codex. Se reutiliza el esquema de Swift existente. |
