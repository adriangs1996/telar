# Refactor del runtime a recursos y entradas: progreso

Brief: `/Users/adriangonzalez/sandbox/telar-briefs/runtime-resources.md`. Léelo y lee este archivo
antes de seguir.

## Deuda: entradas que esperan a Panes

Se salda justo después de panes en la fase 5, antes de agents y workspaces, un commit por recurso
(tachando casillas). Nada se difiere sin entrar aquí.

- [x] clipboard copy (CopySelection): entrada `panes/copy` (lee el terminal, que solo panes escribe)
- [x] clipboard paste (PastePaneClipboard): entrada `panes/paste` (escribe la entrada del pane)
- [x] clipboard CompleteClipboardDesktop: `panes/paste`; el Runtime añade el interés de lectura (media)
- [x] clipboard expire_pending: `OnInterval<100>`; el Runtime corre las entradas de intervalo en cada publish
- [x] files ChangeFiles: `files/hold_changes` (loop) avisa a los editores por `resources::panes::Editors` y pasa la petición a `files/change_files` (workers, `OnPassed`)
- [x] files KeepExplorer: `panes/keep_explorer`. CreateExplorerPane sigue en `files/open_explorer` vía Runtime: coloca un pane en un workspace, sale con workspaces
- [x] files release_held_changes: `OnInterval<100>`, y también cuando un editor responde
- [x] worktrees launch (LaunchWorktree): `workspaces/launch_worktree`; el registro del worktree cambia por `resources::worktrees::Checkouts`
- [x] worktrees forget (ForgetWorktree): `workspaces/launch_worktree`, igual
- [x] worktrees: sondeo, refresco y detección: `worktrees/observe` (`OnInterval<100>`). La detección guarda por ranura de la tabla de panes la revisión de cwd que miró (antes `Pane::worktree_checked_cwd`, que escribía en la tabla de panes); la sonda va a los workers por `Passes<WorktreeProbeRequest>`
- [x] editor send_input (NvimInput, NvimPaste, NvimMouse, NvimFocus): por `resources::panes::Editors::request`
- [x] editor navigate (NvimNavigate)
- [x] editor answer_prompts (NvimMenuSelect, NvimPromptReply)
- [x] editor list_buffers (NvimBuffers, NvimList, NvimPreview): NvimBuffers por `Editors::queryBuffers` (la consulta pendiente vive en el pane)
- [x] editor open (CreateNvimPane, NvimOpen): CreateNvimPane pasa por el worker del editor (`editor/prepare`); colocar el pane sigue en `WorkspaceService::createEditor` hasta workspaces
- [x] editor open_from_pane: el paso del loop es `editor/find_editors`, que pasa la request (`OnPassed`) a `open_from_pane`
- [x] editor read_nvim_output (OnReadable): la lectura de las tuberías de Neovim. Lo que el editor dijo y se reparte en cada vuelta (`relay`: buffers, portapapeles, review, ficheros escritos, movimientos oídos) va con `refreshPane`, que sigue en el Runtime como el del terminal, y sale en la fase 6
- [x] completion CompleteWords y el reparto de lo encontrado: `completion/deliver_words` (`OnFinished<WordResult>`, `OnFinished<ShellCompletionResult>`); un cliente que no acepta ni el fallo se anuncia con `ClientUnreachable`, que suelta `clients/drop_unreachable`
- [x] completion suggest_command: el paso del loop es `completion/build_prompt`, que lee la pantalla por `resources::panes::Screens` y pasa la request (`OnPassed`) a `suggest_command`
- [x] history watch (WatchHistory) y la publicación de cambios: `history/watch` declara `Watch` (escribe la sesión que pide, excepción de la regla 4) y `PublishChanges` (`OnFinished<HistoryChanged>`, `Calls<resources::Clients>` → `tellHistoryWatchers`). `resources/history` sube en las capas por encima de `resources/clients`; `description_test` pasa a `resources/history/tests` (el checker lo pide)
- [x] history record_command (OnEvent<CommandFinished>): el worker de observación encola el fin de
      un comando en la historia (`recordHistory`, sin pasar por el loop, como antes); en el hilo de
      history, `BackgroundService::processInternal` anuncia `state::memory::events::CommandFinished`
      y `history/record_command` lo guarda con el `Database` que presta `History::record(keep)`. Los
      demás eventos de una sesión (inicio, comando empezado, fin de sesión) se guardan como antes.
      Comprobado: con `run` vacío fallan 2 tests de runtime.core
- [x] history `Reader`: decidido no separarlo. La regla 4 solo veta `Writes<T>` a quien no es dueño y las consultas son de history. Separarlo pide envolver en un `[[tbc::shared]]` la conexión que comparten los carriles de una historia en memoria, que usan todos los writers: coste sin regla que lo pida
- [x] review open (NvimReview): el editor pasa a quien lo conduce por `Editors::drive`
- [x] review query (QueryReview)
- [x] review comment (ReviewComment): la entrada nombra el pane; el autor (proveedor del agente) lo resuelve el carril, que ya lee agents
- [x] review act_on_cards (NvimCardAction, NvimSlotMeasured)
- [x] review: la orquestación sale del Runtime a `resources::Review` (`review/review.cppm`, que
      guarda también el worker). `resources/review` sube en las capas por encima de agents y
      workspaces (solo el runtime lo importa), y llama a agents y workspaces por vistas que presta
      el loop: `panes::Editors` (`tell`, `tellEach`), `workspaces::Tabs` (lanzar el tab de un
      revisor) y `agents::Prompts` (escribirle a un agente como su ventana). `review/deliver_results`
      (`OnFinished<ReviewResult>`) reparte lo que contesta el worker; `review/note_writes` corre
      `AgentReported`. Pedir una revisión (`Passes<ReviewRequest>`, el editor que pide) y el paso de
      cada vuelta del loop (`askFinishedTurns`, `tellEditorsAgents`, junto a `deliverSounds` y
      `deliverNotices`) llaman a `Review` desde el loop
- [x] agents ReportAgentCommand: `agents/report` valida el pane y la pasa (`Passes`) a `history/record_agent_command` (`OnPassed`, hilo de history; `BackgroundService::process` busca primero las pasadas)
- [x] editor configure (NvimConfiguration), opción A. Comprobado: el arranque de Neovim no pasaba
      por el worker (CreateNvimPane provisionaba y lanzaba en el loop). Ahora pasa:
      - `editor/configure` (workers) escribe la configuración.
      - `editor/open` (loop) guarda una copia de CreateNvimPane en `editor::Opening` y la pasa a
        `editor/prepare` (workers, `OnPassed`), que provisiona Neovim (escribe el init.lua de telar)
        en la misma cola FIFO y devuelve programa e init al loop (`EncodedReply::handBack`, un tag 0
        que ningún mensaje del servidor usa: un `static_assert` en `connection.cppm` lo comprueba con
        `serverTagName`, que nombra cada tag de lib/wire). El loop lanza el pane al recibirlo.
      - `Provision` es estado de disco del editor (lo presta `EditorService`, con `data_home` y el
        directorio de la configuración); `RuntimeOptions::editor_configuration` desaparece.
      - NvimOpen no arranca Neovim: abre un fichero en uno que ya corre.
      - Test `nvim_pane_wire.editor_asked_after_a_configuration_starts_on_it`.
      - Efecto lateral: mientras una configuración o una apertura esperan en la cola, OpenEditor se
        rechaza por ocupado (`editorBusy` cuenta toda la cola del worker), como con otro OpenEditor.

## Fase actual

Fase 5 cerrada (ver "Hecho"); la lista de deuda está vacía. Fase 6 en curso.

### Hecho en la fase 6

- `core/` borrado: saved session a `state/disk/saved_session` (`eb5d0c986`); client_control
  repartido (`e80ed6859`); Runtime y sus tests e2e a `server/runtime` y `server/tests`
  (`f764dd653`, label `runtime.server`); media_service repartido, pool e hilo de history a
  `server/workers` (`df08d1996`); admission, delivery, executions y telemetry (`a10d0f5bc`).
- Tokens por entrada (`c2df040df`): `dispatch::Polled` (marcado `[[tbc::shared]]` como `Kqueue`),
  fuentes declaradas por cada recurso, `dispatch::Finished` reservado para las respuestas del pool;
  `route` usa `Entries::readable`. `clients/accept|admit|serve` declaradas sin `run` (el Runtime
  las corre con `read(Source, …)`), igual que `panes::Pty`, `Nvim` y las tres de ejecución.
- `route` a entradas (`fc5bd0748`, `9c0cd6d42`, `52bb710c4`): pty, nvim, ejecuciones, clientes
  (accept/admit/serve), y el resultado de cada worker por su fuente (`OnFinished` es un evento).
- `publish` a fases (`375013840`): `OnInterval<ms, Phase>` con `gather, refresh, settle, deliver,
  serve, start`; señales por `OnSignal` (`panes/note_exits`, `shutdown/stop`).
- Clase `Runtime` disuelta (`edbad2ffa`): `dispatch::Loop<Table, World>` corre todas las entradas
  y pide a la composición sus ganchos (`lender`, `admit`, `submit`, `fail`, `reach`, `finished`,
  `stopping`, `counters`); `server/composition` (`Composition`, `[[tbc::shared]]`) posee el estado
  y presta. `clients/deliver_replies` (fuente `Replied`) reparte lo que contestan los workers.
- Regla 12 a cero (`60ad5bd43`): `*Service` renombrados por su carpeta, cada módulo de
  `resources/` y `state/` en el namespace de su carpeta, `checkpoint` → `state::disk`.
- Dominios bajo quien los importa (`5901f6143`): nvim/editor, terminal/text_reader/engine,
  traffic/proxy absorbe tls y http2 (un módulo cada uno), host y metrics a sus recursos.
- Reglas 11 y 12 a cero y en modo error (commit siguiente): imports laterales resueltos sin
  reexportar (la regla 4 lo prohíbe) — `editor.cppm` con particiones `:provision|:opening|:prepared`;
  `FuzzyMatch` a `src/runtime/fuzzy_match` (solo lo usan search y editor; la GUI y lib/base usan
  otro algoritmo, FuzzyMatchV2 de fzf, así que no va a lib/base); agents/refresh ya no llama a
  `Admission`: anuncia `ClientAnswered` y `clients/follow_answered` vigila al cliente; dominio
  `metrics` disuelto en `resources/monitor` (`MonitorSampler` → `monitor::Sampler`); módulos
  movidos llevan el namespace de su carpeta (review::sessions, search::paths…).
- Regla 6 (`03011fe29` history, `cfdc953fc` files, `4fcb3224c` editor y search, `b3045eb3d`
  review.db, commit siguiente saved_session): `dispatch::DiskResult<T>` = `std::expected<T,
  DiskError>`; `DiskError` copia código y texto (no toma prestado nada); `dispatch::onDisk`
  convierte lo que lance el trabajo de disco; un concept por estado (`history::Storage`,
  `files::Listing|Versioned|Changing|Reading`, `WorktreeListing`, `editor::Provisioning|Reusing`,
  `search::Searching`, `review::sessions::Storage`, `state::disk::Storage`) y las entradas son
  plantillas sobre él; el carril de workers y `History::execute` responden el fallo.
- `history::Reader`: cerrado (no se separa; ver la lista de deuda).
- Prueba (d), hecha y quitada: `ProbeRuntime` (cliente 0x2e) y su respuesta nueva
  `RuntimeProbed` (servidor 0xf1). Tocó `lib/wire/vocabulary/vocabulary-messages.cppm`,
  `lib/wire/runtime/runtime.cppm` y `src/runtime/resources/limits/` (`probe/probe.cppm`,
  `probe/probe.cpp`, una línea `telar_add_entry` en su CMakeLists). Compiló, el checker pasó y un
  caso temporal sobre un runtime real (`RuntimeHost` + `ProtocolPeer`) recibió `RuntimeProbed`.
  Para llegar ahí hicieron falta dos cambios que se quedan:
  - `deliveryLane`: probé que una respuesta sin carril propio saliera por `management`
    (`default`), y lo deshice a petición del coordinador: con el `default`, un mensaje nuevo que
    debía adelantar a los demás caía en `management` en silencio. Un script
    (`lanes.py ff7c07b20 HEAD`) comprobó que los 108 `ServerTag` salían por el mismo carril que en
    la base. La alternativa pedida, que declare el carril la entrada que envía el mensaje
    (`Sends<Msg, lane>`, cada tag una vez), choca con lo que no envía ninguna entrada: gráficos y
    portapapeles del escritorio los compone `terminal/*`, los snapshots de panes y workspaces los
    empuja `clients/delivery`, y `RequestCompleted`/`RequestFailed` los mandan 13 y 19 sitios. Queda
    el `switch` exhaustivo de la base, en error con `-Wswitch`: una respuesta nueva añade una línea
    a `deliveryLane` (una request que reutiliza una respuesta no la toca).
  - El checker deduce el nombre de los módulos `resources/<r>/<x>/<x>.cppm` por su ruta (regla
    12) en vez de pedirlos en `docs/build/modules.json` (166 líneas menos).
  Fuera del runtime, el lado cliente (schema, `handshake::since`, contrato) sigue la receta.
  - Una request de los workers tampoco toca `server/workers`: `BackgroundPool::submit` elige el
    worker por el recurso de su entrada (`EntryList::resourceOf<Message>()`), no por listas de
    mensajes (`FileRequest` y la del editor se van). Una lectura nueva del historial va al
    escritor salvo que se añada a `HistoryRead`, que es una optimización del lector.

### Hallazgo ajeno al refactor

`runtime.resources.files.transfer.an_arrival_is_part_of_the_last_change_and_goes_back_with_it`
falla desde el 7-dic: el test manda a la papelera real del usuario (`~/.Trash/report.txt`, con
nombres "beside" al chocar) y, tras `Changer::beside_attempts` ejecuciones, todos los nombres
están cogidos y `intoTrash` devuelve EEXIST. No lo toca este refactor; no borro la papelera del
usuario. Arreglo propuesto (fuera de alcance): que el test use un home de prueba.

### Plan de la fase 6 (orden de commits)

1. Tokens por entrada: `dispatch::Polled<Poller, Table>` envuelve el poller de la composición y
   da `token<Source>(identidad)` con el id que la tabla asigna (`EntryList::token`); cada recurso
   declara las fuentes que vigila (`clients::Listener`, `clients::Handshake`,
   `clients::Connection`, `panes::Pty`, las de las ejecuciones y una por worker). Muere
   `EventSource` (`host/stream_read_buffer`); `route` pasa a `Entries::readable`.
2. `route` a entradas `OnReadable`: `clients/accept`, `clients/admit`, `clients/serve` (lee el
   socket y entrega cada mensaje a dispatch), `panes/serve_pty` (hoy `paneEvent`),
   `panes/execute_command` (pipes de la ejecución), y una entrada por worker que recoge lo suyo
   (hoy `collectBackground`). Las respuestas genéricas del pool las entrega dispatch. `SIGCHLD`
   como `OnSignal`. `dropClient` anuncia `ClientLeft`, que escuchan los dueños.
3. `publish` a entradas `OnInterval` que devuelven su próximo plazo (fold de `min`).
4. Lo que queda de `core/` a su dueño (checker, regla del ancestro común); la clase `Runtime`
   desaparece: el bucle es `dispatch` (`dispatch/loop`) y la composición, `server/` (los
   miembros y sus `lend`). Se borra `core/`.
5. Regla 6: disco detrás de un concept por estado de disco, con los errores en `Result<>`;
   `history::Reader` si sigue abierto.
6. Reglas 11 y 12 del checker en error, cero avisos.
7. Prueba: añadir y quitar una request tocando solo `lib/wire` y una carpeta.

### Diseño del Refactor de panes (decidido)

- `panes::Processes` pasa a `resources::Panes` en `resources/panes/panes.cppm` (se borra
  `processes/`). Al leer la clase entera, no guarda procesos: lanza, escribe la entrada,
  redimensiona, adjunta clientes, hace la E/S del editor y pega del portapapeles, así que es el
  recurso. El brief pide confirmar ese nombre al migrar. Su vocabulario (`LaunchOptions`,
  `Placement`, `IgnoreInput`…) queda en `resources::panes::`.
- `Panes<Poller, History>` sigue siendo plantilla: la composición elige el bucle (el test de
  arranque fallido inyecta un `FailingPoller`) y el sumidero del historial. Grant nuevo en
  dispatch, `Of<R>`: `Calls<dispatch::Of<resources::Panes>>` nombra la plantilla y el mundo
  presta la única instancia que construyó. La entrada que lo toma tiene un `run` plantilla
  (cuerpo en la interfaz, `[[tbc::generic]]`). Clang acepta una plantilla con conceptos como
  argumento plantilla-de-plantilla (comprobado).
- La tabla `state::memory::Panes` (dueño panes, lugar memory) envuelve el `SlotStore` de panes y
  absorbe de `RuntimeModel` `pane_revision`, `next_pane_generation` e `input_sequence`.
  `PaneStore` pasa a nombrar esa clase.
- Los eventos viven en `state/memory`, junto a la tabla de panes (el brief: state/memory guarda
  las tablas "y los eventos que describen sus cambios"): `InputSent{pane, bytes}` (los bytes
  del mensaje, sin copia), `PtyServiced{pane}` y `PaneExited{pane}`.
- Las entradas que anuncian reciben un `announce` del mundo; el Runtime entrega con
  `Entries::announce<Event>`. Un oyente sin `run` (agents, workspaces, aún en core) lo atiende el
  Runtime, igual que una request sin `run`.
- Entradas nuevas del brief: `read_pty_output` (OnReadable, anuncia PtyServiced),
  `reap_exited` (anuncia PaneExited) y `refresh_context` (OnInterval). Oyentes:
  `agents/observe_panes` (InputSent, PtyServiced) y `workspaces/close_exited_panes`
  (PaneExited).
- Lo que un método de panes escribe de otro dueño (sesiones de clientes, la política del
  portapapeles del pane) va por la interfaz pública de ese recurso, no por `Writes`.

### Punto de vigilancia: rendimiento tras panes

Medido con `bench_runtime_probe.py --count --control`, 15 pares, todos los árboles en Release con la
misma configuración (`-O3`, ThinLTO, `TELAR_DIAGNOSTICS=OFF`, `TELAR_BUILD_GUI=OFF`, mismo Ghostty;
un árbol con la GUI añade el plugin de Qt a cada unidad y no vale para comparar).

- Regresión encontrada y arreglada: con `ReapExited` en lugar de `collectExited`, ThinLTO inlineaba
  `refreshPane` (terminal y nvim, unos 8,5 KB) en `Runtime::publish`: full +1,19 % de instrucciones
  (1/15, p 0.000). `[[gnu::noinline]]` en sus declaraciones la deja en +0,28 %. El atributo va en la
  declaración: en la definición fuera de clase, tras `requires`, clang lo descarta sin avisar.
- Residuo aceptado por el usuario: HEAD contra la base `ff7c07b20`, full instrucciones 1.0038 (2/15,
  p 0.004, unas 3,5 k por frame), ciclos 1.0044 (p 0.25); sparse 1.0015 a 1.0075 según el intento;
  bulk, scroll y delayed-ack no separan del control. El código de `f738311fb` con el arreglo solo
  difiere de `61cb70c50` en `publish` +128 B, `Panes::type` +80 B, `requestOf` +64 B,
  `BracketedPaste::body` +48 B, `paneEvent` +48 B y `observe` −28 B (asignación de registros, un salto);
  causa no establecida (colocación o instrucciones del kernel).
- En la medida final de la fase 7 se compara todo contra la base. Si el residuo crece en agents o
  workspaces, se investiga entonces con un build `TELAR_DIAGNOSTICS=ON` (eventos de lectura y pasadas
  de `publish` por frame).

Del coordinador, para cerrar el Refactor de panes (hecho):
1. Aplastar los commits WIP en un único commit de refactor con mensaje real
   (`--fixup` + `GIT_SEQUENCE_EDITOR=: git rebase -i --autosquash`). Ese commit compila y pasa
   `runtime.resources.panes`.
2. Regla del ancestro común en los métodos de `Panes`: lo que usa una sola entrada va al `.cpp`
   de esa entrada (send_input, resize, read_text, search_text, stream_graphics…), y
   `resources::Panes` expone solo lo que llaman otros recursos o varias entradas. Abajo va la lista
   de métodos públicos de Panes con quién llama a cada uno. Leer `panes/send_input` debe
   explicar send_input.
3. Medir `read_pty_output` y el anuncio de PtyServiced con runtime-probe contra la base
   (`bench_runtime_probe.py --baseline … --candidate …`) al cerrar panes. Si hay regresión, se
   para y se le dan los números.

### Métodos públicos de `resources::Panes` y quién los llama

Lo que usaba una sola entrada salió de `Panes`: `read_text`, `search_text`, `stream_frames`,
`stream_graphics`, `configure_shell_prompt`, `configure_terminal` (colores y escritorio),
`resize` (SetPaneViewport), `send_input` (PaneInput, PaneCommand, RunPaneCommand) y
`read_pty_output` llevan su lógica en su módulo. Las búsquedas en la tabla (`requirePane`,
`requireTerminal`, sus variantes con generación) viven en `state/memory`, junto a la tabla.

| Método | Llamadores |
| --- | --- |
| `launch`, `launchEditor`, `launchExplorer` | workspaces (abrir, crear pestaña/raíz/explorador), sesión guardada (restaurar) |
| `attach` | workspaces (abrir, crear) |
| `release` | clientes (al escribir a un cliente que se va), `detach` |
| `detachAll` | workspaces (vistas vacías, pestaña vacía), clientes (`dropClient`), `detach` |
| `remove` | workspaces (crear, `closeExited`) |
| `admitInput`, `flushInput` | `send_input`, `read_pty_output`, `configure_terminal`, agents (interrumpir), clipboard (CompleteClipboardDesktop), `refresh_context`, sesión guardada |
| `type`, `typedSize`, `controlByte`, `refuseFullQueue`, `encoded_key_bytes` | `send_input`, `sendText` |
| `sendText` | agents (SendPaneText) |
| `failOutput` | `read_pty_output`, `refresh_context` |
| `stopReading` | `read_pty_output` (deja el poller de `Panes` encapsulado) |
| `refreshDesktop` | `configure_terminal`, `release` |
| `flushEditor`, `failEditor`, `editorRequest`, `closeEditorOutput`, `closeEditorErrors`, `followMoves` | editor (Nvim*), files (ChangeFiles), review |
| `readTheme` (estático) | workspaces (ReadPaneTheme, que necesita `ownerColors`) |
| `controlPolicy` | clipboard |

Queda en `Panes` con un solo llamador, como deuda de su dueño:
- `detach` (DetachPane): necesita `RuntimeModel` entero (`release`/`detachAll` escriben paneles,
  workspaces y clientes). Sale con workspaces.
- `resize` (PaneResize): escribe la concesión de geometría del workspace. Sale con workspaces.
- `copySelection`, `pasteClipboard`: son de clipboard (casillas de la deuda).
- open, verify_descent, execute_command: los implementa `WorkspaceService`; salen con workspaces.

Después del Refactor: la deuda de arriba (editor configure con la opción A), y luego agents y
workspaces.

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

### Fase 6

- La sesión guardada se queda en la composición (tick, collect, finish): `state/disk` está por
  encima de los recursos y la composición es quien ve a todos los dueños.
- clients entrega lo que leen otros (clipboard, procesos del monitor, límites):
  `clients/deliver_clipboard|deliver_processes|deliver_limits`. clipboard, monitor y limits están
  por debajo de clients y no pueden escribir clientes.
- `agents/sample_processes` (muestras de procesos del monitor) vive en agents: necesita saber si
  un agente trabaja en el pane, y monitor está por debajo de agents.
- Las ejecuciones (`ExecuteCommand`) viven en `workspaces/executions`, no en panes.
- El gate de los informes diferidos (`DeferredReports::evaluate`) y el rol del cliente corren en
  `Composition::admit`, el gancho que `dispatch::Loop` llama antes de cada request.
- `Composition::stop` despide a los clientes, guarda la sesión y manda SIGTERM a los panes: es el
  final del bucle, no una entrada.

- Regla 6, lo que queda fuera de `DiskResult`: los constructores que abren el disco
  (`history::Database`, `review::sessions::Database`, `FileStore`, `FileStore::setAside`) siguen
  lanzando: son el arranque, que falla entero o deja el historial sin base, como antes.
  `Provision::resolve` no falla (sin configuración propia, Neovim arranca sin ninguna);
  `FileStore::observe` ya devolvía el errno. `review::Sessions`, el único dueño de review.db, no
  es plantilla sobre el concept: lee cada resultado con `value()` y `observe` responde el código.
  Cambian dos respuestas: sin memoria en una petición de historial se responde `resource_limit`
  (antes "historial no disponible"), y un fallo de sistema en un worker `internal` con su
  operación (antes `invalid_request` "Background request failed").
- Refinamientos de la regla 11 (con test en `tools/tests/test_cpp_modules.py`): lo que comparten
  varios recursos vive encima de `resources/`; un módulo generado (la tabla) se queda donde lo pone
  su generador; la composición (`ancestor_rule.composition`, `src/runtime/server`) no coloca lo que
  importa; la declaración de una entrada se queda en `resources/<r>/<e>` la importe quien la
  importe (completion/complete_words usa `DeliverWords::shell`), aunque sigue sujeta a la regla de
  la interfaz pública entre recursos.

### Mensajes que cambian de recurso respecto al brief

Criterio (coordinador): una entrada va al recurso cuyo estado escribe y cuyo dominio es su lógica.
Si la lógica es de otro dominio y al final solo toca un pane, se queda allí y llama a panes por su
interfaz pública.

| Mensaje | Brief | Ahora | Por qué |
|---|---|---|---|
| CopySelection | clipboard/copy | panes/copy | Lee la selección del terminal del pane; lo que escribe del cliente va por la sesión que pide |
| PastePaneClipboard | clipboard/paste | panes/paste | Escribe la entrada del pane (admisión, modo bracketed); la política del portapapeles la llama |
| CompleteClipboardDesktop | clipboard/paste | panes/paste | Completa la lectura pendiente del control de portapapeles del terminal del pane |
| KeepExplorer | files/open_explorer | panes/keep_explorer | Guarda las ventanas y el directorio del explorador, que viven en el pane |
| SendPaneText | panes/send_input | agents/send_text | La lógica es de agents (presupuesto de prompts, agente bloqueado, quién lo manda); escribe en el pane por `resources::panes::Terminals` |
| OpenPane, CreatePane | panes/open | workspaces/open_pane | Colocar un pane en un tab es lógica de workspaces y escribe su layout (`RuntimeModel`); lanza por `resources::Panes` |
| CreateExplorerPane | files/open_explorer | workspaces/open_explorer | Igual: coloca el explorador en un tab (uno por tab) |
| DetachPane | panes/detach | workspaces/detach_pane | `Panes::detach` escribe el modelo entero (geometría y vistas del workspace) |
| PaneResize | panes/resize | workspaces/resize_pane | Escribe la concesión de geometría del workspace; `panes/resize` se queda SetPaneViewport |
| LaunchWorktree, ForgetWorktree | worktrees/launch, worktrees/forget | workspaces/launch_worktree | Abren y cierran un workspace; worktrees está por debajo de workspaces (agents lo importa), así que el registro del worktree cambia por `resources::worktrees::Checkouts` |
| ExecutionRequest | panes/execute_command | workspaces/execute_command (+ workspaces/read_execution para sus tuberías) | `ExecutionService` abre y cierra el workspace de administración en `model.workspaces`, estado de workspaces; las tuberías van en otra entrada porque su Access no tiene cliente que pide |

Se quedan en su recurso aunque tocan panes: `files/hold_changes` (ChangeFiles) y
`files/release_held_changes`. Su lógica es de ficheros (seguir movimientos, retener cambios) y
`Moves`/`HeldChanges` son de files. Avisan a los editores por `resources::panes::Editors`
(`panes.cppm`), una vista que el loop presta con el recurso y la tabla, como `resources::Clients`.

- `completion/build_prompt` lee la pantalla de un terminal por `resources::panes::Screens`
  (`panes.cppm`): leer texto del terminal escribe el terminal (dispone sus filas), que es de panes.
  La lógica (montar el prompt, decidir si se pide) es de completion.
- agents (Refactor): `resources::Agents` (dueño agents, lugar memory) ya no recibe `RuntimeModel`:
  lee `PaneStore`, `WorkspaceStore`, `AgentManifests` y `runtime::Worktrees` (`Reads`). Escribe en
  un terminal por `resources::panes::Terminals` (el recurso y la tabla, dos campos que tbc presta
  por separado, como los de `RuntimeModel`). El worktree externo que nombra un informe de progreso
  se registra por `resources::worktrees::Checkouts` (tabla de worktrees y revisión de workspaces).
- workspaces (Refactor): `RuntimeModel` (dueño workspaces) es el layout de los workspaces con las
  tablas donde coloca panes: `resources::Panes::launch`, `attach`, `detachAll` y `remove` lo toman
  entero, así que solo una entrada de workspaces lo escribe; las de panes toman su tabla
  (`state::memory::Panes`). `ClientLayouts` también es de workspaces. `resources::Clients::sessions()`
  da la tabla de sesiones a quien responde, adjunta y avisa a sus clientes (workspaces); lo que una
  sesión guarda de otro recurso lo escribe ese recurso.
- ReadPaneTheme se queda en `panes/configure_terminal`: `ownerColors` (los colores del dueño de la
  geometría de un workspace) baja a `state/memory`, junto a las tablas de workspaces y clientes que
  lee. RequestPaneFocus y CompletePaneFocus (`workspaces/focus_pane`) llaman a
  `resources::Clients::requestFocus`/`completeFocus`.
- `state::memory::events::AgentReported`: `agents/report` lo anuncia; lo oyen
  `files/note_agent_touches` (lo que toca una herramienta, `Passes<TouchNote>` al servicio de
  ficheros) y `review/note_writes` (sin `run`: `reviewWrite` es la orquestación de review, que el
  Runtime atiende hasta workspaces).
- `agents/observe_panes` corre `InputSent`; `PtyServiced` lo sigue atendiendo el Runtime
  (`observations_`, las observaciones de cada pane), en el camino caliente: sale en la fase 6.
- `state::memory::events::ClientUnreachable`: un recurso que no puede mandar a un cliente ni el
  fallo de su request lo anuncia; `clients/drop_unreachable` lo escucha. Soltar un cliente sigue en
  el Runtime (`dropClient` desconecta sus ejecuciones y panes) hasta la fase 6.
- Para que files llame a panes, `resources/panes` baja en el orden de capas, justo encima de
  `resources/clients`. Deja de importar `editor.provision`: quien abre un editor
  (`launchEditor`) le pasa el entorno de `resources::editor::nvimEnvironment`, que antes ponía
  panes si venía vacío.
- dispatch gana `OnPassed<M...>` y `Passes<M>`. Una entrada del loop que toma una request la pasa,
  ahora o más tarde, a la entrada de los workers que la declara con `OnPassed`. El worker la
  encuentra con `Entries::passed`. No cuenta como entrada de la request, que sigue teniendo una.

- Copiar y pegar del portapapeles son entradas de panes (`panes/copy`, `panes/paste`), no de
  clipboard: leen el terminal y escriben la entrada del pane, que solo panes escribe, y panes ya
  llama a la política de clipboard (`Clipboard::configure`, `eligible`); al revés sería un ciclo de
  targets. El grant `Calls<ConcurrentMemory>` presta el asignador del runtime al lector de texto.
- Las entradas `OnInterval` corren en cada pasada de `publish` (como lo que sustituyen), después de
  recoger los procesos que salieron y antes de `reap_exited`, y el loop no duerme más que el
  intervalo más corto.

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

## Fase 2: history

- `src/runtime/sqlite/` (commit previo): `SqliteConnection` (antes `Database`), `Statement`,
  `Transaction`, `WriteScope`; lo usan history, review y agents.
- `resources/history/database/` (antes `history/store`) con `index/`, `matcher/`, `match_pool/`,
  `redaction/`, `directory_keys/` debajo, privados (fuera de `public_modules`).
- `resources::History` (`resources/history/history.cppm`, interfaz pública): lo que era
  `BackgroundService` (base de datos opcional, señal de cambios, contadores). `execute<Entry>`
  corre la entrada con `dispatch::Entry::run(world, …)`, que construye su `Access`.
- Las 8 entradas de `Thread::history` declaran `Access<Writes<history::Database>>` y un `run` por
  mensaje en `<e>.cpp`. `Database` declara `owner = "history"`, `place = Place::disk`.
- `Access` guarda referencias (`lend<Grant>()` devuelve `T&`): tbc rechaza desreferenciar un
  puntero sin probar no nulo, y una referencia no puede serlo.
- `BackgroundService` queda en core como adaptador de los workers: decodifica y despacha con
  `dispatch::Entries` (un módulo de `resources/history` no puede importar la tabla generada, que
  depende de él). Se va con core en la fase 6.

Pendiente de history, con motivo:
- `watch` (`WatchHistory`) y la publicación de cambios (`deliverHistoryChanges`) escriben la sesión
  del cliente, que vive en core hasta la fase 3 (clients): siguen en `Runtime`.
- `record_command` (`OnEvent<CommandFinished>`) nace con los eventos en la fase 5; hoy
  `BackgroundPool::recordHistory` sigue entregando el evento.
- `ReportAgentCommand` lo atiende `History::recordAgentCommand` desde el adaptador; su entrada
  es de agents (fase 5).
- Regla 6 del brief (disco detrás de un concept, errores en `Result<>`): **obligatoria en la fase 6**
  (ver allí). Hoy los métodos de `Database` lanzan `RequestError`/`SystemError` desde el envoltorio
  SQLite y `History::execute` los convierte en la respuesta de fallo en un solo sitio.
- `Reads<Database>` en las consultas: query, query_workspaces y query_stats declaran
  `Writes<Database>`. Sus métodos cambian el estado del carril lector (conexión lectora, índice,
  filas, claves); hacerlos `const` exige `mutable`, y tbc lo rechaza (`tbc-mutable-member`:
  `Database` es `[[tbc::sync]]` y una `const&` promete inmutabilidad compartida entre hilos). Lo
  honesto es separar el estado del lector en `history::Reader` (`Writes<Reader>` +
  `Reads<Database>`); pendiente. read_output y choose_entry escriben de verdad: `readOutput` llama
  a `upgrade()` (migra el esquema y limpia la primera vez) y `choose` anota la elección.
- Requests de hilos de fondo: `Runtime::request<Entry, Message>` envía al worker toda entrada de
  `Thread::history`/`Thread::workers` para la que `Runtime` ya no tiene `handle`, con el
  `RequestContext` común (`persistent_client` por rol). Borrados los 11 `handle` de history que
  solo hacían `submitBackground`. Cada recurso que migre borra los suyos.
- La regla 12 pasa a modo `warn` con `ancestor_rule.mode` mientras el código se mueve (si no, el
  commit "mover" no puede pasar el checker, porque los namespaces cambian en "renombrar").

## Fase 3: clients (hecho)

- `core/model` → `state/memory` (dominio bajo `resources/`). `state/memory/clients`: `ClientSession`,
  `Attachment`, `SentDocuments`, `PendingClipboard`, `requireClient` y la tabla
  `state::memory::Clients` (clase sobre `SlotStore`, `owner = "clients"`, `Place::memory`).
- `resources::Clients` (`resources/clients/clients.cppm`, interfaz pública): lo que era
  `ClientControl` (incluye `requestFocus`/`completeFocus`, que workspaces llamará en la fase 5).
- Entradas attach, detach, list, notify, run_command con `Access` y `run`. `Runtime::request`
  ejecuta toda entrada de `Thread::loop` que declare `run`, con un `Lender` que presta cada grant
  (`Writes<state::memory::Clients>` → `clients_`, `RequestingClient<ClientSession>` → el cliente de
  la request). Cada recurso que migre añade sus grants al `Lender` y borra sus `handle`.
- Transición: los ficheros de core que nombran un cliente llevan
  `namespace telar::runtime { using namespace state::memory; }` (local al fichero). Se va con core.
- `.gitignore` ignoraba toda carpeta `state/`; ahora solo `/state/` (la de la raíz).
- `client_control_test.cpp` sigue en `core/tests`: también conduce el `Runtime`.

## Fase 3: shutdown y limits (hecho)

- shutdown: `state::memory::Shutdown` (antes `RuntimeModel::stopping`); `stop` lo escribe. Un
  solo commit: no había código que mover ni renombrar.
- limits: `resources::Limits` (antes `LimitService`, con `NotificationText`) y
  `state::memory::Limits` (antes `RuntimeLimits`). Entradas query y report.
- **`run` recibe cada grant como argumento propio**, en el orden del `Access`
  (`Writes<T>` → `T&`, `Reads<T>` → `const T&`, `Calls<R>` → `R&`, `RequestingClient<S>` → `S&`).
  `Access` queda como declaración. Motivo: tbc (`tbc-invalidated-borrow`) rechaza pasar a una
  llamada dos préstamos mutables obtenidos por métodos del mismo objeto (`access.write<A>()`,
  `access.client<B>()`), y un bloque `tbc::unsafe` no lo apaga; como en Rust, se desestructura.
  `dispatch::Entry::run` presta en una tupla y llama con `std::apply` (todo en línea).
  `Entry::runs_with<World, Args...>` dice si una entrada corre con lo que un mundo presta.
- El `Lender` de `Runtime` tiene una sobrecarga restringida por grant (un grant que no presta no
  es viable; un `static_assert` rompía la comprobación de las entradas de otros hilos).
- `telar_add_entry` toma `<e>.cpp` al configurar: tras crear uno, tocar el CMakeLists del recurso.
- Visto una vez: el build murió con "Segmentation fault" (sin fichero); al repetir, limpio.

## Fase 3: monitor y clipboard (hecho)

- monitor: `resources::Monitor<Processes, Host>` (antes `MonitorService`), dueño de sus colas.
  Entradas query y control_process con `Writes<Monitor<…>>` + `RequestingClient`.
- clipboard: `resources::Clipboard` (antes `ClipboardService`, de client_delivery, con sus dos
  ayudantes de envío), `resources::HostClipboard<Reader>` (antes `RuntimeClipboardService`),
  `resources::HostClipboardReader`, `resources::clipboard::AttachmentStaging` (bajo el recurso).
- read y stage_attachment: `Writes<HostClipboard<>>`/`Writes<AttachmentStaging>`,
  `Reads<state::memory::Clients>` (expire solo lee las sesiones para ver si el dueño de una
  transferencia sigue ahí) y `RequestingClient`. `read`/`stage` reciben la sesión en vez del id.
- **Pendiente para la fase 5**: copy, paste (y CompleteClipboardDesktop) siguen como
  `Runtime::handle`: escriben panes (`panes_.copySelection`, `pasteClipboard`, `flushInput`,
  `media_`) y su entrada necesita `Calls<resources::Panes>`, que no existe hasta la fase 5.
  `expire_pending` (OnInterval) sigue en `Runtime::publish` hasta que nazca OnInterval en la
  composición (fase 6).

## Fase 4: files

- `src/runtime/files` → `resources/files` (módulos debajo del recurso; `service/` es
  `files.cppm`). Renombres: `FileService`→`resources::Files`, `FileContent`→`files::Content`,
  `DirectoryReader`→`files::Directory`, `FileMoves`/`FileMove`→`files::Moves`/`files::Move`,
  `FileChanger`→`files::Changer` (carpeta `operations`→`changer`), `RepositoryReader`→
  `files::Repository`, `TouchIndex`→`files::Touches`, carpeta `entry`→`identity`.
- Checker, regla 12: un módulo solo de funciones (`files/identity`) no declara tipo principal.
- **Hilos de fondo por entradas**: `WorkerLane<Resource>` (core, junto a `HistoryReadLane`)
  decodifica, busca la entrada en la tabla y llama a `Entry::run(resource, msg, reply, context)`;
  sustituye al `switch` por tag de `FileService::process`. Lo usarán search, completion y editor.
  `RequestContext::cancellation()` sustituye las dos copias del `atomic never`.
- `Place::shared`: estado que se sincroniza solo y cualquier hilo toma (`files::Touches`: lo anota
  el hilo de observación, lo responde el worker). `Calls<R>` sobre un recurso que declara `place`
  se comprueba por ese place (worktrees/list llama a `resources::Files` en su worker); sin place,
  solo desde el loop.
- Borrados 12 `Runtime::handle` que solo hacían `submitBackground` (files y QueryWorktrees).
- **Pendiente**: ChangeFiles tiene una parte en el loop (avisa a los editores de los movimientos,
  `held_changes_`) que sigue como `Runtime::handle`; open_explorer abre panes: ambas esperan
  a `resources::Panes`.
- `files-bench` pasa por `WorkerLane`, como el runtime. Ojo: `build.sh` (`src/runtime/all`) no
  construye las sondas de `src/runtime/tools`; la verificación de fase construye también `all`.

## Fase 4: search

- `src/runtime/paths` → `resources/search` (`query_task`→`path_index`, `text_search`), y
  `PathService` (de media_service) → `search/paths`. Renombres: `PathService`→`search::Paths`,
  `FileTextSearch`→`search::TextSearch`; el índice de rutas pasa a `telar::runtime::resources::search`.
- find_paths corre en el **loop** (el brief no fija hilo; el handler ya hacía allí `tryQuery` y
  encolaba): `Writes<search::Paths<…>>` + `RequestingClient`. El pool expone `paths()` en vez de
  `tryPaths`, y su `submit` ya no conoce FindPaths.
- find_text corre en el worker del editor, que presta `Writes<search::TextSearch>`;
  `EditorService::process` corre la entrada con `runWorkerEntry` y si no, abre el editor (hasta
  que editor/open_from_pane tenga su `run`).
- `WorkerLane` y `runWorkerEntry` pasan a un módulo de core propio, `telar.runtime.server.worker_lane`.
- Fuera de alcance, preexistente: `ninja all` falla en el moc de `src/gui/tests/quick_test.cpp`
  (sin tocar en esta rama). La verificación construye `src/runtime/tools/all src/runtime/tests/all`.

## Fase 4: review

- `src/runtime/review` → `resources/review` (con tests, fixtures y la herramienta de fixtures; las
  rutas del flags generado, el reviewer de Pi, la CLI, la GUI, el spec del editor y las
  integraciones siguen). Carpetas: `service`→`sessions`, `store`→`database` (el brief: review.db
  privada en `review/database/`), `diff`→`change_set`. Renombres: `ReviewService`→`review::Sessions`,
  `ReviewWorker`→`review::Worker`, `ReviewStore`→`review::Database`, `FlagsConfiguration`→
  `review::Flags` (el `Flags` privado de las sesiones pasa a `KnownFlags`); el resto a
  `resources::review` con su nombre.
- Refactor pendiente (en la lista de deuda): todas sus entradas pasan por la orquestación del
  Runtime (`askReview` reúne worktrees, agents y evidencia de los panes; `reviewed` entrega a
  editores, ventanas y al pane del agente), que necesita las interfaces de agents y panes.
- Regla 11 avisa de que `database` y `flags` solo los importa `sessions`: se queda como pide el
  brief (`review/database/`) y se revisa cuando las entradas usen la base directamente.

## Fase 4: editor

- `workspaces/editors` → `resources/editor/remote_editor`, `nvim/provision` → `resources/editor/provision`
  (con sus tests). `nvim/` se queda: lo usan state/memory (NvimBody), panes y editor.
  Renombres: `NvimProvision`→`editor::Provision`, `RemoteEditor`→`editor::RemoteEditor`; `NvimHost`,
  `pinnedNeovim`, `nvimEnvironment`, `mirrorNvimConfiguration`… pasan a `resources::editor`.
- open_from_pane corre en el worker del editor por `WorkerLane<EditorService>`: `RemoteEditor`
  (owner `editor`, place disk) se presta como `Writes<editor::RemoteEditor>`. `EditorService` queda
  en core como estado del hilo del editor (presta también `search::TextSearch`, de otro recurso):
  es composición, y se va con ella en la fase 6. El paso del loop de OpenEditor (buscar editores
  candidatos en la pestaña) sigue en el Runtime hasta Panes.
- send_input, navigate, answer_prompts, list_buffers y open pasan por `PaneService::editorRequest`
  (poller y cierre del pane): esperan a la interfaz de panes (fase 5).
- **Pregunta abierta (configure)**: la regla 3 prohíbe estado de disco en una entrada del loop, y
  NvimConfiguration escribe la configuración en disco en el loop a propósito: la GUI la manda al
  conectar y puede abrir un editor justo después; en un worker, Neovim podría arrancar antes de que
  esté escrita. Sigue en el Runtime; **bloqueada**: la decide el usuario (en la lista de deuda).

## Fase 4: worktrees

- `workspaces/worktrees` (sonda git) → `resources/worktrees/git_probe`; la detección sale de
  client_control a `resources/worktrees/detection`. Renombres: `WorktreeGitProbe`→`worktrees::GitProbe`,
  `WorktreeDetectionService`→`worktrees::Detection`; el resto de nombres de la sonda pasa a
  `resources::worktrees`.
- La tabla `Worktrees` (state/memory) declara owner `worktrees` y lleva su propia revisión, como
  `ClientLayouts::revision()` y `Agents::revision()`: `registerEntry`, `remove` y `changed()` la
  avanzan. `RuntimeModel::workspaceRevision()` = `workspace_revision` + la de los worktrees, y la
  leen todos los que leían `workspace_revision`. Así quien cambia solo worktrees no escribe el
  contador de workspaces.
- `resources::Worktrees` (owner `worktrees`) guarda el sondeo (observe/observed), el refresco de
  comandos y workspaces cerrados, y la detección. add corre por su entrada (`Writes<Worktrees>`,
  `Reads<WorkspaceStore>`, `Reads<PaneStore>`, `RequestingClient`).
- launch y forget siguen en `WorktreeService` (sin sondeo ni registro): abren y cierran workspaces y
  panes, que tienen interfaz pública en la fase 5. **Desviación**: el brief hace nacer la interfaz
  de panes en la fase 4; abrir un pane hoy pasa por `WorkspaceService`/`PaneService`, plantillas
  del Runtime sobre el poller y el historial, y sacarlas es el trabajo de panes y workspaces.
  open_explorer, launch, forget y el paso del loop de suggest_command esperan a esa interfaz.

## Fase 4: completion

- `terminal/shell_completion` → `completion/shell_words`, `suggestions` → `completion/suggestions`
  (sacado de background_executor), `shell_integration/words` → `completion/words`. Renombres:
  `WordService`→`completion::Words`, `ShellCompletionService`→`completion::ShellWords`,
  `SuggestionService`→`completion::Suggestions`, `SuggestionEngine`→`suggestions::Generator`.
- `resources::Completion` (owner `completion`, place memory) guarda las palabras, las del shell y
  las remotas, y el PATH; `completeWords`/`requestSpec` salen del Runtime. RequestCommandSpec corre
  por su entrada (`Writes<Completion>`, `Reads<PaneStore>`, `RequestingClient`).
- CompleteWords y el reparto de lo encontrado (OnFinished) siguen en el Runtime: una petición de
  shell soltada para hacer sitio puede ser de otro cliente y responderla puede soltar a ese
  cliente, y soltar clientes es del Runtime hasta que sea un evento (fase 5/6).
- tbc: las peticiones comparten `names` (shared_ptr) del panel, así que `Completion` etiqueta sus
  campos y los paneles con `lt::a` (como un `Completion<'a>` de Rust).
- suggest_command corre en su worker por `WorkerLane<Suggestions>`, que presta
  `Writes<suggestions::Generator>`; `WorkerLane` reenvía `idle`/`stop` si el recurso los tiene.
  `Generator` no declara place: es el proceso del agente, ni memoria del loop ni disco. El paso
  del loop (leer la pantalla y montar el prompt) sigue en el Runtime hasta Panes.

## Verificación de la fase 4

- `tools/cpp build dev -- --target src/runtime/all src/cli/all src/runtime/tools/all src/runtime/tests/all`: limpio.
- `ctest -L '^(runtime|cli)\.' -j8`: 1051/1052 (pasan ya `machines-launch-cli-tests` y
  `machine-setup-cli-tests`). Falla a ratos `server-cli-tests`: el `RuntimeStop` final de
  checkpoint-probe ve cerrarse la conexión antes de `RuntimeStopping`. **Preexistente**: con los
  binarios de la base (handshake + seed + stop, 30 veces) falla 2/30; en la rama 1/30.
- Flaky bajo `-j8` que pasan solos: `runtime_wire.deferred_report_answered`,
  `runtime_wire.blocked_agent_refuses_prompt`, `runtime.nvim.review.review`, `nvim_pane_wire.*`.

## Verificación de la fase 3

- `tools/cpp build dev src/runtime/all src/cli/all`: limpio.
- `ctest -L '^(runtime|cli)\.'`: 1050/1052; fallan `machines-launch-cli-tests` y
  `machine-setup-cli-tests`, los mismos que fallaban antes del refactor (base).

## Fase 6, obligatorio además de borrar core/

- Regla 6 del brief: cada estado de disco detrás de un concept (`HistoryDatabase`, la base de
  review…) con los errores de I/O en la firma (`Result<…>`), no como excepciones.

## Siguiente

1. La deuda de la lista del principio, un commit por recurso.
2. agents y workspaces (CommandFinished).

## Verificación de la fase 1

- Build `src/runtime/all src/cli/all`: OK. Checker: OK (50 avisos de la regla 11).
  `tools/tests/test_cpp_modules.py`: OK.
- `-L '^(runtime|cli)\.' -j8`: 1048/1052. Fallan las 2 preexistentes de `machines`, y
  `runtime.core.shell_blocks.bash_lines_without_bracketed_paste_run_as_one` y `server-cli-tests`,
  que pasan 3/3 aisladas (intermitentes bajo carga).
- Visto en la fase 2: `runtime.review.diff.patchesApply` dio SegFault una vez bajo `-j8`; pasa 5/5
  aislado y su dominio no depende de lo cambiado. Investigar si se repite.
