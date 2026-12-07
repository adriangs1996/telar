export module telar.runtime.resources.files.read_and_write;

import telar.runtime.dispatch;
import telar.runtime.resources.files.content;
import telar.runtime.resources.files.changer;
import telar.runtime.resources.files.directory;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Reads and writes a file.
  struct ReadAndWrite {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ReadFile, telar::WriteFile, telar::EndFileWrite>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Content>, dispatch::Writes<Changer>, dispatch::Writes<Directory>>;

    static void run(Content& content, Changer& changer, Directory& directory, const telar::ReadFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
    static void run(Content& content, Changer& changer, Directory& directory, const telar::WriteFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
    static void run(Content& content, Changer& changer, Directory& directory, const telar::EndFileWrite& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

}
