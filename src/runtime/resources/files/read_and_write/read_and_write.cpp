module telar.runtime.resources.files.read_and_write;

import std;

namespace telar::runtime::resources::files {

  void ReadAndWrite::run(Content& content, Changer& /*changer*/, Directory& /*directory*/, const telar::ReadFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    content.read(request, reply);
  }

  void ReadAndWrite::run(Content& /*content*/, Changer& changer, Directory& /*directory*/, const telar::WriteFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    changer.write(request, reply);
  }

  void ReadAndWrite::run(Content& /*content*/, Changer& changer, Directory& directory, const telar::EndFileWrite& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    // What is below a directory changes without the directory changing: no size stands.
    directory.forget();
    changer.end(request, reply);
  }

}
