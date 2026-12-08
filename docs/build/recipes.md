# Recipes

Each recipe lists every place a change touches and what tells you when you missed one. A step
marked **compiler**, **checker** or **test** fails by itself if you skip it; a step marked
**silent** does not, so it is yours to remember.

## Add a request and its reply to the protocol

On the runtime's side a request touches `lib/wire`, the folder of one resource and, for a reply
that is new, its lane. The history's
`QueryHistoryWorkspaces` and `HistoryWorkspaces` are the worked example: follow them through the
tree with `git grep -n HistoryWorkspaces`; their entry is `resources/history/query_workspaces`.

1. **The tags.** Add the request to `ClientTag` and the reply to `ServerTag` in
   `lib/wire/vocabulary/vocabulary-messages.cppm`, each with a value no other tag has, and their
   names to `clientTagName` and `serverTagName` in the same file.
   *compiler*: a tag without a name, or two tags with one value, do not compile.
2. **The messages.** Declare both structs and their `MessageSchema` in the module of their
   family, `lib/wire/<family>/<family>.cppm`. A codec or limit the schema names must be
   exported by `lib/wire/vocabulary/vocabulary.cppm`. *compiler*.
3. **The schema.** A new message is a new schema. In `lib/client/client.cppm` give
   `handshake::schema_id` its next value, add the schema to `handshake::Dialect` and
   `dialect_schemas`, and add a case for the request to `handshake::since`. *silent* for
   `since`: without the case the window sends the request to runtimes that do not know it.
4. **The contract.** Copy the last `src/cli/tests/contracts/api_schema_<schema>.json` to the
   new schema's name and add the two tags; add a row for the schema to `known_schemas` in
   `lib/client/tests/wire_schema_test.cpp`. *test*: `exec-runtime-offline-tests` fails for a
   schema without a published contract and `lib.client.wire_schema` for one without a row.
   Never edit the file or the row of a published schema.
5. **The entry.** In the resource that owns the state the request reads or changes, add the
   folder `resources/<resource>/<entry>/` with its declaration, `<entry>.cppm`, whose triggers
   name the request (`OnRequest<Request>`, or `OnRequest<dispatch::Control<Request>>` for one
   that makes its client a control client), and `telar_add_entry(<resource> <entry>)` to the
   resource's `CMakeLists.txt`. The rest is "Add an entry to a resource" below. *compiler*: a
   tag the wire names with no entry, or with two, does not compile (`covers_every_request`).
   An entry off the loop runs on the worker of its resource (`BackgroundPool::submit`).
6. **The reply's lane.** Add the reply's tag to `deliveryLane` in
   `src/runtime/transport/connection/connection.cppm`: `management` for a reply, in order with
   the others, or the lane of what it must overtake. *compiler*: a message without a lane does
   not compile. A request whose reply already exists skips this step.
7. **The literals.** `git grep -n '<previous schema>'` finds the tools and guides that spell
   the schema: `src/cli/tools/check_*.py`, `src/cli/exec-runtime.md`,
   `src/runtime/control-queries.md`. *test* for the tools, *silent* for the guides.
8. **A test through the owner's interface**: the entry or the resource's state for what it
   answers, in `resources/<resource>/tests/`, and a real runtime over its socket (`RuntimeHost`
   and `ProtocolPeer` in `src/runtime/server/tests/`) for what a client sees.

A client then sends it: the CLI with `ControlSession::exchange<Reply>(Request{})`, the window
with `session.link.ask(request)` or `sendRegistered` from a use case of `application`. A reply
the window takes joins `messages` in `Session::consume` (`application-session.cpp`) and one it
has no use for joins `ignored` beside it. *compiler*: a message in neither does not compile.

## Add an entry to a resource

`docs/build/runtime-architecture.md` says what each part of a declaration means;
`resources/panes/send_input` (a request that announces) and `resources/panes/read_pty_output` (a
descriptor) are worked examples.

1. **The folder.** `resources/<resource>/<entry>/<entry>.cppm` is the module
   `telar.runtime.resources.<resource>.<entry>`; it exports in
   `telar::runtime::resources::<resource>` a struct named for the entry in PascalCase. The name is
   a verb and its object, read with the resource as a phrase (`panes/send_input`). *checker*
   (rules 1 and 12).
2. **The declaration.** `Triggers`, `thread` and `Access`, and `Announces` when it announces.
   Its `run` takes the grants in the order of `Access`, then what the trigger gives: the
   message, the source and its event, or nothing. Its body goes in `<entry>.cpp`, or in the
   interface for a template or a hot path (`lib/tbc/README.md`, "Interface bodies").
   *compiler*: an entry on the loop that borrows a disk state, one off it that borrows memory,
   or one that writes a state another resource owns, does not compile.
3. **The table.** `telar_add_entry(<resource> <entry>)` in the resource's `CMakeLists.txt`.
   *compiler* for a request; *silent* for the other triggers: an entry left out never runs.
4. **What it borrows.** A state or a resource no entry borrowed before is lent by the
   composition, a `lend` overload of its `Lender` in `src/runtime/server/composition/`.
   *compiler*: a grant nobody lends does not compile.
5. **What the trigger needs.**
   - `OnReadable<Source>`: the code that watches the descriptor takes its token from the
     poller, `Poller::template token<Source>(identity)`.
   - `OnInterval<ms, Phase>`: nothing; `run` may return how soon it runs again.
   - `OnEvent<Event>`: the entry that announces the fact names it in `Announces` and calls its
     announcer; an event that is new is a past-tense struct beside the state it describes.
   - `OnPassed<Request>`: the entry of the loop that takes the request borrows
     `Passes<Request>` and calls it.
   - Off the loop, a disk state's operations return `dispatch::DiskResult<T>` and the entry is a
     template on its concept (rule 6 of `runtime-architecture.md`).
6. **Where helpers go.** A module only this entry imports lives in its folder; one several
   entries of the resource import, in the resource's folder; one several resources import, above
   `resources/`. *checker* (rule 11), which names the folder.
7. **A test** in `resources/<resource>/tests/`, through the entry or the resource's state.

## Add a use case to the window

`workbench::dragDivider` is the worked example.

1. Declare it in the partition of its feature, `src/gui/application/application-<feature>.cppm`,
   in `telar::gui::application::<feature>`, and define it in `application-<feature>.cpp`. It
   takes `Session&` and borrows the fields it works on.
2. It owns the whole change: what it mutates, what it invalidates and what it retains. The Qt
   layer passes what a person did, in the window's own units, and calls nothing else.
3. A request it waits for goes out with `session.link.ask(request)`, and it records the wait
   from the id it gets back.
4. Call it from the controller in `src/gui/ui/app/`, which then refreshes what it shows.
5. Test it in `src/gui/application/tests/` with `TestSession` and a `Transport` of
   `session_fixture`: drive the use case, then check what went out on the wire and what the
   session shows.

## Move or rename a domain

```sh
tools/move-cpp-domain.py runtime http=traffic/http
python3 tools/check-cpp-modules.py
```

The tool renames the modules in every importer, the CMake target, alias and `DEPS`, the CTest
label and the paths. The checker then names what is left to decide by hand. A folder that now
holds other domains needs `EXCLUDE` in its `telar_add_domain`; `tools/move-cpp-domain.py --seal
<folder>` gives it one entry of `public_modules`, and `--fix-deps` makes every domain depend on
what it imports. A relative path in a CMake file or a script, and the name of a test program a
test spells, are not rewritten: build and run the domain's tests to find them.
