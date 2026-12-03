module telar.runtime.traffic.tap.protocol;

import telar.sys.socket;
import telar.platform.error;
import telar.platform.net;
import telar.base.ds;

namespace telar::runtime::plugins {

  tbc::val_a<std::span<const Byte>> Protocol::encodeExchange(tbc::val_a<std::span<Byte>> output, ExchangeIdentity identity, const CapturedExchange& exchange, std::size_t part_limit) {
    FrameWriter writer{output};

    writeExchange(writer, identity, exchange, part_limit);
    return writer.finish();
  }

  std::size_t Protocol::exchangeBytes(const CapturedExchange& exchange) {
    FrameSize size;

    writeExchange(size, ExchangeIdentity(), exchange);
    return size.finish();
  }

  ExchangeView Protocol::decodeExchange(std::span<const Byte> input) {
    FrameReader reader{input};

    reader.require(FrameKind::exchange);
    ExchangeView exchange;

    exchange.identity.id = reader.integer<std::uint64_t>();
    exchange.identity.generation = reader.integer<std::uint64_t>();
    exchange.protocol = reader.tag(ExchangeProtocol::upgraded);
    exchange.key.connection = reader.integer<std::uint64_t>();
    exchange.key.stream = reader.integer<std::uint32_t>();
    exchange.host = reader.text();
    exchange.method = reader.text();
    exchange.target = reader.text();
    exchange.started_at_ms = reader.timestamp();
    exchange.request = readHalf(reader);
    exchange.response = readHalf(reader);
    reader.finish();
    return exchange;
  }

  tbc::val_a<std::span<const Byte>> Protocol::encodeEffects(tbc::val_a<std::span<Byte>> output, std::uint64_t event_id, const EffectBatch& batch) {
    if (batch.count > Limits::effects) {
      throw EncodingError{"Tap returned too many effects"};
    }

    FrameWriter writer{output};

    writer.tag(FrameKind::effects);
    writer.integer(event_id);
    writer.integer(batch.count);
    for (const auto& notification : std::span{batch.notifications}.first(batch.count)) {
      writer.tag(EffectKind::notification);
      writer.tag(notification.level);
      writer.integer(notification.duration_ms);
      writer.text(notification.title);
      writer.text(notification.message);
    }

    return writer.finish();
  }

  EffectReply Protocol::decodeEffects(std::span<const Byte> input) {
    FrameReader reader{input};

    reader.require(FrameKind::effects);
    EffectReply result;

    result.event_id = reader.integer<std::uint64_t>();
    result.batch.count = reader.integer<Byte>();
    if (result.batch.count > Limits::effects) {
      throw EncodingError{"Tap returned too many effects"};
    }

    for (auto& notification : result.batch.notifications.viewMut().first(result.batch.count)) {
      reader.require(EffectKind::notification);
      notification.level = reader.tag(NotificationLevel::failure);
      notification.duration_ms = reader.integer<std::uint32_t>();
      notification.title = reader.text();
      notification.message = reader.text();
    }

    reader.finish();
    return result;
  }

  tbc::val_a<std::span<const Byte>> Protocol::encodeError(tbc::val_a<std::span<Byte>> output, std::uint64_t event_id, std::string_view message) {
    FrameWriter writer{output};

    writer.tag(FrameKind::error);
    writer.integer(event_id);
    writer.text(message.substr(0, Limits::error_bytes));
    return writer.finish();
  }

  ErrorReply Protocol::decodeError(std::span<const Byte> input) {
    FrameReader reader{input};

    reader.require(FrameKind::error);
    const ErrorReply reply{.event_id = reader.integer<std::uint64_t>(), .message = reader.text()};

    reader.finish();
    return reply;
  }

  template <FrameOutput Output>
  void Protocol::writeExchange(Output& writer, ExchangeIdentity identity, const CapturedExchange& exchange, std::size_t part_limit) {
    if (!exchange.request && !exchange.response) {
      throw EncodingError{"Cannot encode an empty capture"};
    }

    const auto* representative = exchange.request ? &exchange.request.get() : &exchange.response.get();

    writer.tag(FrameKind::exchange);
    writer.integer(identity.id);
    writer.integer(identity.generation);
    writer.tag(exchangeProtocol(representative->protocol));
    writer.integer(representative->key.connection);
    writer.integer(representative->key.stream);
    writer.text(representative->host());
    writer.text(representative->method());
    writer.text(representative->target());
    writer.timestamp(representative->started_at_ms);
    writeHalf(writer, exchange.request ? &exchange.request.get() : nullptr, part_limit);
    writeHalf(writer, exchange.response ? &exchange.response.get() : nullptr, part_limit);
  }

  ExchangeProtocol Protocol::exchangeProtocol(CaptureProtocol protocol) {
    switch (protocol) {
    case CaptureProtocol::http1:
      return ExchangeProtocol::http11;
    case CaptureProtocol::http2:
      return ExchangeProtocol::h2;
    case CaptureProtocol::upgraded:
      return ExchangeProtocol::upgraded;
    }

    throw EncodingError{"Unknown captured protocol"};
  }

  template <FrameOutput Output>
  void Protocol::writeHalf(Output& writer, const CaptureHalf* half, std::size_t part_limit) {
    writer.boolean(half != nullptr);
    if (half == nullptr) {
      return;
    }

    writer.bytes(half->head.bytes().first(std::min(half->head.size(), part_limit)));
    writer.bytes(half->body.bytes().first(std::min(half->body.size(), part_limit)));
    writer.text(half->encoding());
    writer.boolean(half->body_decoded);
    writer.boolean(half->head.truncated || half->head.size() > part_limit);
    writer.boolean(half->body.truncated || half->body.size() > part_limit);
    writer.integer(half->status_code);
    writer.tag(half->outcome);
    writer.timestamp(half->finished_at_ms);
  }

  tbc::val_a<ds::Option<HalfView>> Protocol::readHalf(FrameReader& reader) {
    if (!reader.boolean()) {
      return ds::none;
    }

    HalfView half;

    half.head = reader.bytes();
    half.body = reader.bytes();
    half.encoding = reader.text();
    half.decoded = reader.boolean();
    half.head_truncated = reader.boolean();
    half.body_truncated = reader.boolean();
    half.status_code = reader.integer<std::uint16_t>();
    half.outcome = reader.tag(CaptureOutcome::reset);
    half.finished_at_ms = reader.timestamp();
    return half;
  }

  bool ServiceSpec::allows(Capability capability) const noexcept {
    return authorized() && declared.contains(capability) && granted.contains(capability);
  }

  bool ServiceSpec::authorized() const noexcept {
    return !permission || permission->load(std::memory_order_acquire);
  }

  bool ServiceSpec::traffic() const noexcept {
    return std::ranges::any_of(traffic_capabilities, [&](Capability capability) {
      return allows(capability);
    });
  }

  bool ServiceSpec::stillAuthorized(Capabilities current) const noexcept {
    return current.containsAll(declared.intersection(granted));
  }

}

namespace telar::runtime::traffic {

  FileDescriptor connect(std::string_view path) {
    sockaddr_un address{};
    if (path.empty() || path.front() != '/' || path.size() >= sizeof(address.sun_path) || path.contains('\0')) {
      throw std::invalid_argument{"Invalid traffic endpoint"};
    }

    std::ranges::copy(path, std::begin(address.sun_path));
    address.sun_family = AF_UNIX;
    // The permission bits of the socket's group and of others, which a private socket leaves clear.
    constexpr mode_t shared_permissions = 0077;
    struct stat before{};
    // sun_path holds path, shorter than it and free of NUL, and the zeroed bytes after it end it.
    [[tbc::unsafe("sun_path is NUL-terminated, and lstat fills before, a struct stat of this frame")]] const bool described = ::lstat(std::data(address.sun_path), &before) == 0;
    if (!described || !S_ISSOCK(before.st_mode) || (before.st_mode & shared_permissions) != 0) {
      throw SystemError{"Traffic endpoint must be a private socket", EACCES};
    }

    [[tbc::unsafe("socket takes three integers and reads no memory")]] FileDescriptor socket{::socket(AF_UNIX, SOCK_STREAM, 0)};
    if (!socket) {
      throw SystemError{"Create traffic connection"};
    }

    setCloseOnExec(socket.get());
    suppressSocketSignals(socket.get());
    [[tbc::unsafe("connect reads sizeof(address) bytes of address, a sockaddr_un its family names")]] const bool connected = ::connect(socket.get(), reinterpret_cast<const sockaddr*>(&address), sizeof(address)) == 0; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the socket API passes every address family as a sockaddr
    if (!connected) {
      throw SystemError{"Connect traffic endpoint"};
    }

    struct stat after{};
    const auto credentials = peerCredentials(socket.get());
    [[tbc::unsafe("sun_path is still NUL-terminated, and lstat fills after, a struct stat of this frame")]] const bool same = credentials && credentials->user == before.st_uid && (::geteuid() == 0 || credentials->user == ::geteuid()) && ::lstat(std::data(address.sun_path), &after) == 0 && before.st_dev == after.st_dev && before.st_ino == after.st_ino;
    if (!same) {
      throw SystemError{"Traffic endpoint identity changed", EACCES};
    }

    return socket;
  }

  void sendAll(int socket, std::span<const Byte> bytes) {
    while (!bytes.empty()) {
      [[tbc::unsafe("send reads at most bytes.size() bytes of bytes")]] const auto count = ::send(socket, bytes.data(), bytes.size(), 0);
      if (count < 0 && sys::lastError() == EINTR) {
        continue;
      }

      if (count <= 0) {
        throw SystemError{"Send traffic frame"};
      }

      bytes = bytes.subspan(static_cast<std::size_t>(count));
    }
  }

}
