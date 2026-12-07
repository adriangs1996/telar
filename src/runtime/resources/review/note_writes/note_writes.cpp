module telar.runtime.resources.review.note_writes;

namespace telar::runtime::resources::review {

  void NoteWrites::run(resources::Review& review, const PaneStore& panes, const state::memory::events::AgentReported& event) {
    review.noteWrite(panes, event.pane, event.event);
  }

}
