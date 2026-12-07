export module telar.runtime.resources.editor.list_buffers;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Lists and previews an editor's buffers.
  struct ListBuffers {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimBuffers, telar::NvimList, telar::NvimPreview>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
