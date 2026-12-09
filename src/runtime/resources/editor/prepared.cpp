module telar.runtime.resources.editor;

namespace telar::runtime::resources::editor {

  namespace {

    constexpr std::size_t id_bytes = 8;
    constexpr std::size_t length_bytes = 4;
    constexpr unsigned byte_bits = std::numeric_limits<Byte>::digits;

    // `value` in its `out.size()` low bytes, the least significant first.
    void put(std::span<Byte> out, std::uint64_t value) noexcept {
      for (auto& byte : out) {
        byte = static_cast<Byte>(value);
        value >>= byte_bits;
      }
    }

    std::uint64_t get(std::span<const Byte> bytes) noexcept {
      std::uint64_t value = 0;

      for (std::size_t index = bytes.size(); index > 0; --index) {
        value = (value << byte_bits) | static_cast<std::uint64_t>(bytes[index - 1]);
      }

      return value;
    }

  }

  void Prepared::write(EncodedReply<ConcurrentMemory>& reply) const {
    const auto bytes = reply.handBack(id_bytes + length_bytes + program.size() + init.size());

    put(bytes.first(id_bytes), request_id);
    put(bytes.subspan(id_bytes, length_bytes), program.size());
    std::ranges::copy(byteView(program), bytes.subspan(id_bytes + length_bytes).begin());
    std::ranges::copy(byteView(init), bytes.subspan(id_bytes + length_bytes + program.size()).begin());
  }

  ds::Option<Prepared> Prepared::read(std::span<const Byte> bytes) noexcept {
    if (bytes.size() < id_bytes + length_bytes) {
      return ds::none;
    }

    const auto length = get(bytes.subspan(id_bytes, length_bytes));
    const auto rest = bytes.subspan(id_bytes + length_bytes);

    if (rest.size() < length) {
      return ds::none;
    }

    return Prepared{.request_id = get(bytes.first(id_bytes)), .program = textView(rest.first(length)), .init = textView(rest.subspan(length))};
  }

}
