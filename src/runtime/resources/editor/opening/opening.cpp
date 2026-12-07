module telar.runtime.resources.editor.opening;

namespace telar::runtime::resources::editor {

  tbc::val_a<CreateNvimPane> Opening::Kept::request(tbc::ref_a<Kept> kept, tbc::mut_a<ds::Array<std::string_view, max_nvim_files>> names) {
    for (std::size_t index = 0; index < kept.files.size(); ++index) {
      names.atMut(index) = kept.files[index].view();
    }

    return {.request_id = kept.request_id, .location = kept.location, .new_tab = kept.new_tab, .size = kept.size, .cwd = kept.cwd.view(), .files = names.view().first(kept.files.size()), .line = kept.line, .column = kept.column};
  }

  Opening::Opening(ConcurrentMemory& memory)
      : memory_(memory),
        kept_(memory) {}

  void Opening::keep(std::uint64_t client, const CreateNvimPane& request) {
    if (kept_.size() == capacity) {
      throw RequestError{FailureCode::resource_limit, "Too many editors are being opened"};
    }

    if (request.files.size() > max_nvim_files) {
      throw RequestError{FailureCode::invalid_request, "Too many files to edit"};
    }

    Kept kept{.client = client, .request_id = request.request_id, .location = request.location, .new_tab = request.new_tab, .size = request.size, .cwd = {memory_, request.cwd}, .files = ds::Vec<ds::String<ConcurrentMemory>, ConcurrentMemory>{memory_}, .line = request.line, .column = request.column};

    for (const auto file : request.files) {
      kept.files.push({memory_, file});
    }

    kept_.push(std::move(kept));
  }

  ds::Option<Opening::Kept> Opening::take(std::uint64_t client, std::uint64_t request_id) {
    for (std::size_t index = 0; index < kept_.size(); ++index) {
      if (kept_[index].client == client && kept_[index].request_id == request_id) {
        return kept_.remove(index);
      }
    }

    return ds::none;
  }

  void Opening::forget(std::uint64_t client) noexcept {
    for (std::size_t index = kept_.size(); index > 0; --index) {
      if (kept_[index - 1].client == client) {
        static_cast<void>(kept_.remove(index - 1));
      }
    }
  }

}
