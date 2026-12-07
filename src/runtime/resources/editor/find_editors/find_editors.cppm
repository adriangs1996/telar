export module telar.runtime.resources.editor.find_editors;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.process_probe;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.workers.background_executor;
import telar.wire.editor;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::editor {

  // Finds, in the tab of the pane an OpenEditor comes from, the editors it may open the file in,
  // and passes the request on to open_from_pane on the editor's worker, which takes one at a time.
  struct FindEditors {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::OpenEditor>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<PaneStore>, dispatch::Reads<ProcessInspector>, dispatch::Passes<telar::OpenEditor>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Pass>
    [[tbc::generic]] inline static void run(const PaneStore& panes, const ProcessInspector& inspector, Pass& pass, state::memory::ClientSession& client, const telar::OpenEditor& request) {
      const auto& source = from(panes, request);

      if (pass.busy()) {
        throw RequestError{FailureCode::resource_limit, "Could not request editor reuse"};
      }

      RequestContext context;

      candidates(panes, inspector, source, request.editor, context);
      pass(client, request, context);
      client.editor_source = source.id;
      client.editor_generation = source.generation;
    }

    // The pane the request comes from, live. Generation 0 names whatever generation the pane
    // has, as an editor asked from a client that predates generations does.
    static tbc::ref_a<Pane> from(tbc::ref_a<PaneStore> panes, const telar::OpenEditor& request);

    // An editor to reuse is the program in the foreground of a terminal of the source's tab.
    static void candidates(const PaneStore& panes, const ProcessInspector& inspector, const Pane& source, std::string_view editor, RequestContext& context);
  };

}
