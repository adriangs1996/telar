// The flags of a change set's files: predicates of telar's (flags.lua) and of the configuration's
// `runtime.review.flags`, run over each file in a Lua machine made for the call and dropped after
// it, so no closure of the configuration outlives it.
export module telar.runtime.resources.review.sessions.flags;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.resources.review.sessions.change_set;

export namespace telar::runtime::resources::review::sessions {

  // The configuration the flags come from.
  struct Flags {
    // config.lua, empty for none.
    std::string_view source;
    // Where its local modules are.
    std::string_view directory;
    // The profile selected.
    std::string_view profile;
  };

  // Writes, for each file of `set` in its order, the names of the flags raised on it separated by
  // spaces, and a newline. A predicate that fails, or a configuration that does not load, raises
  // nothing.
  void flagFiles(ConcurrentMemory& memory, const ChangeSet& set, const Flags& configuration, ds::String<ConcurrentMemory>& out);

}
