# Arquitectura de `src/runtime`

`src/runtime` se corta por **recursos**: un dueño de estado con sus **entradas**. Una entrada
es cualquier cosa que hace correr código de un recurso: una request de un cliente, un
descriptor con datos, una señal, un intervalo, un trabajo de otro hilo que terminó o un hecho
que otro recurso anunció. Leer una entrada es leer su carpeta y subir en línea recta; del lado
del runtime, añadir una request es una carpeta de `resources/`, y una respuesta nueva, además, su
carril en `deliveryLane` (`transport/connection`), que no compila sin él. Lo que toca fuera del
runtime (`lib/wire`, `lib/client`, el contrato) está en [recipes.md](recipes.md).

| Capa | Carpeta | Qué contiene |
|---|---|---|
| dispatch | `src/runtime/dispatch/` | Las declaraciones (disparadores, hilo, `Access`, eventos), la tabla de entradas que escribe el configure (`entry_table`), el bucle (`dispatch::Loop`) y los tokens del poller (`dispatch::Polled`). No conoce ningún recurso por su nombre |
| resources | `src/runtime/resources/<r>/` | Un recurso por carpeta, cada entrada en `<r>/<entrada>/`; sellada en `public_modules` |
| state | `src/runtime/state/memory/`, `state/disk/saved_session/` | Las tablas en memoria que leen varios recursos, con los eventos que describen sus cambios, y la sesión que sobrevive a un reinicio |
| dominios | `terminal/`, `traffic/`, `plugins/`, `agent_observation/`, `shell_events/`, `git/`, `host/`, `transport/`, `workers/`, `diagnostics/`… | Código sin estado de un recurso, usado por varios; cada uno con su nombre |
| server | `src/runtime/server/` | El arranque y la parada del servidor (`main` está en `src/runtime/main.cpp`), la composición (`server/composition`), que construye cada estado y presta a cada entrada lo que declara, y el carril de los workers |

## Una entrada

La declaración es la interfaz del módulo de la entrada, `<entrada>.cppm`: un struct con el
nombre de la entrada en PascalCase en el namespace del recurso.

```cpp
export module telar.runtime.resources.panes.send_input;

export namespace telar::runtime::resources::panes {

  struct SendInput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneInput, telar::PaneCommand, telar::RunPaneCommand>>;
    using Announces = dispatch::Announces<state::memory::events::InputSent>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(…);   // one overload per message
  };

}
```

- `Triggers`: qué la hace correr; puede tener varios.
- `thread`: `Thread::loop` (el bucle), `Thread::workers` (los workers) o `Thread::history` (el
  worker del historial).
- `Access`: lo que la entrada recibe, en el orden de su `run`, cada concesión como argumento
  propio: `Writes<T>` como `T&`, `Reads<T>` como `const T&`, `Calls<R>` como `R&`,
  `Counts<C>` como `C&`, `Passes<M>` como invocable y `RequestingClient<S>` como `S&`. Después
  van el mensaje y, si anuncia, el anunciador. Nada más llega a la entrada.
- `Announces`: los hechos que anuncia, en pasado.
- `run` es el nombre fijo que llama `dispatch`. Su cuerpo va en `<entrada>.cpp`, o en la
  interfaz cuando es plantilla (`[[tbc::generic]]`) o camino caliente.
- `telar_add_entry(<recurso> <entrada>)` en el `CMakeLists.txt` del recurso la añade a la
  tabla.

## Disparadores

| Disparador | Qué la hace correr |
|---|---|
| `OnRequest<Msg...>` | Un cliente manda uno de esos mensajes de `lib/wire`. `Control<Msg>` marca la request que hace de un cliente nuevo un cliente de control |
| `OnPassed<Msg...>` | Una entrada del bucle pasó esa request a los workers (`Passes<Msg>`): su parte corre allí, después de la del bucle |
| `OnReadable<Source>` | Un descriptor de esa fuente tiene datos o sitio para escribir: un PTY, la tubería de Neovim, un socket, las tuberías de una ejecución |
| `OnSignal<SIG>` | El proceso recibió la señal |
| `OnInterval<ms, Phase>` | Trabajo periódico, en su fase de cada vuelta (`gather`, `refresh`, `settle`, `deliver`, `serve`, `start`). El bucle duerme hasta el plazo más cercano, un fold de `min` sobre las entradas y lo que devuelve cada `run` |
| `OnFinished<Result>` | Un trabajo de otro hilo terminó con ese resultado |
| `OnEvent<Event>` | Otro recurso anunció el hecho |

El API del runtime es el subconjunto de entradas con `OnRequest`.

## Reglas

1. **Despacho en compilación.** El tag de una request, el token de un descriptor o la señal
   llevan a un tipo y de ahí a su `run`, sin `virtual`, `std::function` ni tablas de punteros:
   `EntryList::request` se baja a la tabla de saltos del `switch` que sustituye. La tabla
   comprueba con `static_assert` que cada `ClientTag` tiene exactamente una entrada.
2. **El token del poller lleva el id de la fuente.** `EntryList::token<Source>(identidad)`
   da el token con el id que la tabla asigna a cada `OnReadable` y la identidad de lo que vigila;
   `Loop::route` llega desde él a la entrada en compilación.
3. **La clase del estado decide el hilo.** Cada estado declara `place`: `Place::memory` (el
   bucle), `Place::disk` (los workers o el del historial) o `Place::shared` (se sincroniza solo,
   `[[tbc::sync]]`). Una entrada del bucle que pide estado de disco no compila, ni una de un
   worker que pide memoria.
4. **Un dueño por estado; solo el dueño escribe.** `Writes<T>` solo en entradas del recurso que
   nombra `T::owner`. Los demás leen (`Reads<T>`) o llaman a la interfaz pública
   (`Calls<resources::X>`). La excepción es `RequestingClient`: la sesión del cliente que hizo la
   request, que su entrada escribe (una suscripción).
5. **Cruzar recursos.** Se llama a la interfaz pública cuando hace falta una respuesta, y se
   anuncia un evento cuando el otro solo debe enterarse: `panes/send_input` anuncia
   `InputSent` y `agents/observe_panes` lo escucha. Un evento se entrega en el acto, sin cola ni
   copia, con un fold sobre la lista de oyentes de la tabla.
6. **El disco, detrás de un concept.** Cada estado de disco tiene un concept con sus
   operaciones (`history::Storage`, `files::Listing`, `review::sessions::Storage`,
   `state::disk::Storage`…). Cada operación devuelve `dispatch::DiskResult<T>`, un
   `std::expected<T, dispatch::DiskError>`, y `dispatch::onDisk` convierte en él lo que lance el
   trabajo de disco. La entrada es plantilla sobre el concept y devuelve el resultado, que el
   carril de los workers responde como `RequestFailed`.
7. **Regla del ancestro común** (regla 11 del checker). Un módulo vive en la carpeta más
   profunda que contiene a todos los que lo importan. Lo importa una entrada: dentro de ella.
   Varias entradas de un recurso: la carpeta del recurso. Varios recursos: arriba, en `state/`
   si es estado o en su propia carpeta de dominio si es código. Una entrada solo importa de
   otro recurso su interfaz pública, el módulo de la carpeta del recurso (`resources/<r>/<r>.cppm`).
8. **Nombres** (regla 12 del checker; las reglas y su ejemplo están en `docs/code-style.md`,
   sección Naming). Carpeta = módulo = namespace = tipo principal. Un módulo de
   `resources/<r>/<x>/<x>.cppm` se nombra por su ruta, y el checker lo deduce sin pedirlo en
   `docs/build/modules.json`.

`python3 tools/check-cpp-modules.py` comprueba las reglas 7 y 8 de este documento (sus reglas 11 y 12) en modo error; el compilador,
las demás.

## El bucle y la composición

`dispatch::Loop<Table, World>` corre en el hilo del bucle. En cada vuelta entrega cada
descriptor listo a su `OnReadable`, cada señal a su `OnSignal` y cada request a su
`OnRequest`, y corre las entradas `OnInterval` fase a fase. El mundo, la composición de
`server/composition`, es dueño de cada estado y presta a una entrada exactamente las
concesiones que declara (`world.lend<Grant>()`). Una request de otro hilo se manda a su carril
(`server/worker_lane`); su respuesta vuelve al bucle por la fuente `Finished` de `dispatch`.

## Estado

- `state/memory/`: muere con el proceso (PTYs, grid, sesiones de clientes, layouts). Se lee en
  nanosegundos y no falla.
- `state/disk/saved_session/`: la sesión que sobrevive a un reinicio. Cada dueño guarda y
  restaura su registro.
- Lo que no es de varios recursos vive en el suyo: la base del historial en
  `resources/history/database/`, `review.db` en `resources/review/sessions/database/`.
- Proyecciones: lo que se calcula del estado y se manda a los clientes, sin guardarlo.

## Recursos

| Recurso | Interfaz pública | Qué guarda o hace |
|---|---|---|
| `agents` | `resources::Agents` | Los agentes de los panes: registro, observación, títulos, prompts |
| `clients` | `resources::Clients` | Las conexiones: escucha, handshake, sesiones, entrega de respuestas |
| `clipboard` | `resources::Clipboard` | El portapapeles del runtime y los adjuntos que suben los clientes |
| `completion` | `resources::Completion` | Palabras y sugerencias para la línea de comandos |
| `editor` | `resources::editor::Opening`, `Provision` | Neovim en los panes de editor: configuración, apertura, su salida |
| `files` | `resources::Files` | Ficheros de la máquina: listados, cambios, lectura, escritura, movimientos |
| `history` | `resources::History` | El historial de comandos y su base de datos |
| `limits` | `resources::Limits` | Los límites que alcanzaron el runtime y sus clientes |
| `monitor` | `resources::Monitor` | Procesos y métricas de la máquina |
| `panes` | `resources::Panes` | Los panes: PTYs, entrada, salida, frames, texto, búsqueda |
| `review` | `resources::Review` | La revisión de cambios y sus comentarios (`review.db`) |
| `search` | `resources::search::paths`, `text_search` | Búsqueda de rutas y de texto |
| `shutdown` | — | La parada del runtime |
| `workspaces` | `resources::Workspaces` | Workspaces, pestañas, ejecuciones y su git |
| `worktrees` | `resources::Worktrees` | Los worktrees de git que conoce el runtime |

## Recetas

Añadir una request o una entrada: `docs/build/recipes.md`.
