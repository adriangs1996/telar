# Refactor del runtime a recursos y entradas: progreso

Brief: `/Users/adriangonzalez/sandbox/telar-briefs/runtime-resources.md`. Léelo y lee este archivo
antes de seguir.

## Fase actual

Fase 1 (`dispatch/` sin mover nada): commiteada. Siguiente: fase 2 (history).

## Hecho

- `src/runtime/dispatch/dispatch.cppm` (`telar.runtime.dispatch`): `Thread`, `Place`, disparadores
  `OnRequest/OnReadable/OnSignal/OnInterval/OnFinished/OnEvent`, `Triggers`, `Announces`,
  `Control<M>`, `Access<Writes/Reads/Calls/RequestingClient>`, `Entry<"recurso", Declaración>`,
  `EntryList` (despacho de requests por tag, rol, hilo, ids de fuentes legibles y token, `announce`
  con fold sobre oyentes, `intervals` y `nearest_interval`, comprobaciones de dueño y de lugar,
  `covers_every_request`). Tests: `src/runtime/dispatch/tests/dispatch_test.cpp`
  (`just domain-test runtime.dispatch`).
- `telar_add_entry(<recurso> <entrada>)` y `telar_add_entry_table(<dominio>)` en
  `cmake/TelarTargets.cmake`; `src/runtime/dispatch/entry_table/CMakeLists.txt` escribe
  `telar.runtime.dispatch.entry_table` en el build (`Entries`) con `static_assert` de cobertura.
- 71 declaraciones de entrada con request (las 120 requests de `ClientRequests`, verificadas
  contra la tabla del brief) en `src/runtime/resources/<r>/<e>/<e>.cppm`, 15 dominios
  `resources/<r>`. Solo disparador e hilo; sin `run` ni `Access` todavía.
- `Runtime::dispatch`, la clasificación de rol, `isHistoryRequest`, `submits_worker_requests` y
  `BackgroundService::process/read` usan `dispatch::Entries`. Borrados `ClientRequests`,
  `ClientRequestList`, `ClientRequest`, `RequestLane`, `classifyRequest` y `dispatchRequest`.
- Checker (`tools/check-cpp-modules.py`): módulos generados (tabla de entradas), fuentes de
  `telar_add_entry` en la regla 7, regla 11 (ancestro común, import de lado, módulo sin
  importadores; `ancestor_rule.mode` = `warn` en `modules.json`), regla 12 (nombres en
  `typed_folders`: carpetas prohibidas, sufijos Service/Manager/Helper, carpeta = módulo =
  namespace del padre + tipo PascalCase; en modo error). Tests en `tools/tests/test_cpp_modules.py`.
- Base de rendimiento: árbol de HEAD `ff7c07b20` en
  `/private/tmp/claude-501/s/681171007361/scratchpad/base` (worktree desacoplado), build release
  en `out/bench` con `telar-runtime` y `runtime-probe`, listo para
  `src/runtime/tools/bench_runtime_probe.py --baseline <base>/out/bench --candidate <final>`.
- Tests base `runtime|cli`: 1044/1046; fallan ya en `main` `machines-launch-cli-tests` y
  `machine-setup-cli-tests` (`telar server pair` necesita `telar-gateway`, que `src/runtime/all`
  no construye).

## Decisiones que se desvían del brief

- `history/delete` → `history/delete_entries`, `history/import` → `history/import_entries`,
  `worktrees/register` → `worktrees/add`: `delete` y `register` son palabras clave de C++ y
  `import` no es un nombre de módulo válido (clang: "'import' is an invalid name for a module").
- `telar_add_entry` va en el CMakeLists del recurso (`resources/<r>/CMakeLists.txt`), no en uno
  por entrada: cada recurso es un dominio (etiqueta `runtime.resources.<r>`), las entradas son
  módulos dentro. Añadir una request sigue tocando una sola carpeta de `resources/`.
- Dueño de una tabla: `T::owner` es el nombre de la carpeta del recurso (`"panes"`), comparado
  en compilación con el recurso que la tabla generada da a cada entrada. Un tipo
  `resources::Panes` no puede nombrarse desde `state/` (está encima) ni declararse adelantado
  entre módulos.
- El rol de la primera request va en el disparador: `OnRequest<Control<ReadPane>, ReadPaneRows>`.
- `Calls<R>` solo desde entradas de `Thread::loop` (las interfaces públicas viven en el bucle).
- Fase 1 declara solo las entradas con request. Las entradas sin request (record_command,
  read_pty_output, reap_exited, refresh_context, close_exited_panes, release_held_changes,
  read_nvim_output, observe_panes, expire_pending, connect, read_requests) y los disparadores
  extra de las de request (OnReadable de execute_command, OnFinished de complete_words) nacen en
  la fase de su recurso, con el código de `route`/`publish` que las ejecuta. Los tokens del
  poller siguen siendo `EventSource` hasta que el código que registra cada descriptor se mueva
  a su recurso; entonces obtendrá su token con una concesión de `Access` y la tabla asigna ids.
- `BackgroundService` filtra con `ServiceRequest<Entry, Message>` (hilo history o
  `ReportAgentCommand`), equivalente al antiguo carril `service`; desaparece cuando history se
  quede con su parte en la fase 2.

## Siguiente

1. Fase 2: history (mover, renombrar, refactorizar en tres commits). Punto de partida:
   `src/runtime/history/` (store, index, event…), la parte de historial de `BackgroundService`
   (`core/media_service`), `Runtime::handle` de las requests de history y
   `deliverHistoryChanges`; `core/tests/history_test.cpp`.

## Verificación de la fase 1

- Build `src/runtime/all src/cli/all`: OK. Checker: OK (50 avisos de la regla 11).
  `tools/tests/test_cpp_modules.py`: OK.
- `-L '^(runtime|cli)\.' -j8`: 1048/1052. Fallan las 2 preexistentes de `machines`, y
  `runtime.core.shell_blocks.bash_lines_without_bracketed_paste_run_as_one` y `server-cli-tests`,
  que pasan 3/3 aisladas (intermitentes bajo carga).
