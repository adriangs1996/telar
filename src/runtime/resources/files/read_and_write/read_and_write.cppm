export module telar.runtime.resources.files.read_and_write;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Reads and writes a file.
  struct ReadAndWrite {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ReadFile, telar::WriteFile, telar::EndFileWrite>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
