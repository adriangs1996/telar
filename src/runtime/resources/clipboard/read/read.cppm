export module telar.runtime.resources.clipboard.read;

import telar.runtime.dispatch;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Reads the runtime's clipboard.
  struct Read {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ReadRuntimeClipboard>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
