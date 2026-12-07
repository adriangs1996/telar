module telar.runtime.resources.editor.prepare;

namespace telar::runtime::resources::editor {

  void Prepare::run(Provision& provision, const telar::CreateNvimPane& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    provision.resolve();
    Prepared{.request_id = request.request_id, .program = provision.program(), .init = provision.ownInit()}.write(reply);
  }

}
