module telar.runtime.resources.editor.find_editors;

import std;
import telar.sys.process;
import telar.base.ds;
import telar.base.editors;

namespace telar::runtime::resources::editor {

  tbc::ref_a<Pane> FindEditors::from(tbc::ref_a<PaneStore> panes, const telar::OpenEditor& request) {
    const auto* source = request.pane_generation == 0 ? panes.find(request.pane_id) : findPane(panes, {.id = request.pane_id, .generation = request.pane_generation});
    if (source == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Could not request editor reuse"};
    }

    if (source->exit_status || source->close_requested) {
      throw RequestError{FailureCode::pane_exited, "Could not request editor reuse"};
    }

    return *source;
  }

  void FindEditors::candidates(const PaneStore& panes, const ProcessInspector& inspector, const Pane& source, std::string_view editor_name, RequestContext& context) {
    const auto editor = identifyEditor(editor_name);

    if (editor == EditorKind::unsupported) {
      return;
    }

    for (const auto* stored : panes.items()) {
      const auto pane = asTerminal(stored);
      if (!pane || pane->core.exit_status || pane->core.close_requested || pane->core.location.workspace.id != source.location.workspace.id || pane->core.location.tab_id != source.location.tab_id || identifyEditor(pane->core.process_cache.identified.name.view()) != editor) {
        continue;
      }

      [[tbc::unsafe("tcgetpgrp takes the descriptor the pane's process owns and reads no memory")]] const auto group = ::tcgetpgrp(pane->body.process->descriptor());
      const auto process = group > 0 ? inspector.identity(group) : ds::none;
      if (process && context.editor_candidate_count < context.editor_candidates.size()) {
        context.editor_candidates.atMut(context.editor_candidate_count++) = {.pane = pane->core.id, .generation = pane->core.generation, .process = *process};
      }
    }
  }

}
