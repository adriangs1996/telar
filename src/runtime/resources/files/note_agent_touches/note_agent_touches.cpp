module telar.runtime.resources.files.note_agent_touches;

namespace telar::runtime::resources::files {

  std::uint64_t NoteAgentTouches::now() noexcept {
    return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::seconds>(std::chrono::system_clock::now().time_since_epoch()).count());
  }

}
