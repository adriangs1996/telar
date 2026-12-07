module telar.runtime.resources.editor.configure;

import telar.wire.runtime;

namespace telar::runtime::resources::editor {

  void Configure::run(Provision& provision, const telar::NvimConfiguration& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    provision.configure(request.files);
    reply.send(RequestCompleted{.request_id = request.request_id});
  }

}
