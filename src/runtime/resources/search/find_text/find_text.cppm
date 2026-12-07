export module telar.runtime.resources.search.find_text;

import telar.runtime.dispatch;
import telar.wire.editor;

export namespace telar::runtime::resources::search {

  // Finds text in files.
  struct FindText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FindText>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
