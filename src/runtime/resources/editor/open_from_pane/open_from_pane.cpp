module telar.runtime.resources.editor.open_from_pane;

namespace telar::runtime::resources::editor {

  void OpenFromPane::run(RemoteEditor& editor, const telar::OpenEditor& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    editor.open(request, context, reply);
  }

}
