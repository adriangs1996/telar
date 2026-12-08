export module telar.runtime.resources.editor:prepared;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // What Prepare hands back: the request it prepared, the program and telar's own init.lua, as
  // `request id (8) | program length (4) | program | init`.
  struct Prepared {
    std::uint64_t request_id = 0;
    std::string_view program;
    std::string_view init;

    void write(EncodedReply<ConcurrentMemory>& reply) const;

    // Views `bytes`, what the worker handed back; none when they do not hold one.
    [[nodiscard]] static ds::Option<Prepared> read(std::span<const Byte> bytes) noexcept;
  };

}
