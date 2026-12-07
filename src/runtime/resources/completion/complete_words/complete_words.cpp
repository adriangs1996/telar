module telar.runtime.resources.completion.complete_words;

import std;

namespace telar::runtime::resources::completion {

  void CompleteWords::run(tbc::holds<resources::Completion&, tbc::lt::a> completion, tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const telar::RequestCommandSpec& request) {
    completion.requestSpec(panes, client, request);
  }

}
