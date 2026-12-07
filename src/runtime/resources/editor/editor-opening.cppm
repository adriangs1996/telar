export module telar.runtime.resources.editor:opening;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // The editor's worker answered client `client`'s CreateNvimPane: what it prepared (Prepared,
  // handed back), or why it refused, lent while the loop takes it.
  struct Answered {
    std::uint64_t client = 0;
    std::span<const Byte> payload;
  };

  // The editor panes asked for whose Neovim the editor's worker is preparing: a copy of each
  // request, kept on the loop until the worker hands it back, in the order they were asked.
  class Opening {
  public:
    static constexpr std::string_view owner = "editor";
    static constexpr dispatch::Place place = dispatch::Place::memory;
    // More than a person opens at once: past it a request is refused.
    static constexpr std::size_t capacity = 16;

    // A request of a client, kept whole.
    struct Kept {
      std::uint64_t client = 0;
      std::uint64_t request_id = 0;
      TabLocation location{};
      bool new_tab = false;
      TerminalSize size{};
      ds::String<ConcurrentMemory> cwd;
      ds::Vec<ds::String<ConcurrentMemory>, ConcurrentMemory> files;
      std::uint32_t line = 0;
      std::uint32_t column = 0;

      // The request `kept` holds again, its files viewed in `names`.
      [[nodiscard]] static tbc::val_a<CreateNvimPane> request(tbc::ref_a<Kept> kept, tbc::mut_a<ds::Array<std::string_view, max_nvim_files>> names);
    };

    explicit Opening(ConcurrentMemory& memory);

    void keep(std::uint64_t client, const CreateNvimPane& request);

    // The request `request_id` of `client`, no longer kept; none when it is not.
    [[nodiscard]] ds::Option<Kept> take(std::uint64_t client, std::uint64_t request_id);

    // A client that left opens nothing.
    void forget(std::uint64_t client) noexcept;

  private:
    ConcurrentMemory& memory_;
    ds::Vec<Kept, ConcurrentMemory> kept_;
  };

}
