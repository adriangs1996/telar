module telar.runtime.resources.panes.keep_explorer;

namespace telar::runtime::resources::panes {

  void KeepExplorer::run(state::memory::Panes& panes, const state::memory::ClientSession& /*client*/, const telar::KeepExplorer& request) {
    auto explorer = requireExplorer(panes, request.pane_id);

    explorer.body.keep(request.layout);
    if (const auto& current = request.layout.windows[request.layout.current]; current.machine.empty() && !current.root.empty()) {
      explorer.core.cwd.assign(current.root);
    }

    ++explorer.core.cwd_revision;
  }

}
