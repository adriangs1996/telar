module telar.runtime.resources.agents.observe_panes;

namespace telar::runtime::resources::agents {

  void ObservePanes::run(resources::Agents& agents, const state::memory::events::InputSent& event) {
    agents.observeInput(event.pane, event.bytes);
  }

}
