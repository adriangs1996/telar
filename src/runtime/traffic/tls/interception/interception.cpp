module;
#include "telar_platform/trace_macro.hpp"

module telar.runtime.traffic.tls.interception;

import telar.sys.socket;
import telar.tls;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    constexpr unsigned byte_bits = 8;

    // A 16-bit big-endian number, as TLS writes its lengths and kinds.
    std::size_t bigEndian16(std::span<const std::uint8_t> bytes) noexcept {
      return (std::size_t{bytes[0]} << byte_bits) | std::size_t{bytes[1]};
    }

    // A 24-bit big-endian number, as TLS writes a handshake's length.
    std::size_t bigEndian24(std::span<const std::uint8_t> bytes) noexcept {
      return (std::size_t{bytes[0]} << (2 * byte_bits)) | bigEndian16(bytes.subspan(1));
    }

    // The length a record header declares, or nothing when it heads no handshake record within bounds.
    ds::Option<std::size_t> handshakeRecordLength(std::span<const std::uint8_t> header, std::uint8_t handshake_record, std::size_t maximum) noexcept {
      constexpr std::uint8_t tls_major_version = 3;
      const auto length = bigEndian16(header.subspan(3));
      if (header[0] != handshake_record || header[1] != tls_major_version || length == 0 || length > maximum) {
        return ds::none;
      }

      return length;
    }

  }

  // User-provided, so that allocating an offer leaves its 64 KiB unwritten until a hello is copied in.
  AlpnOffer::AlpnOffer() noexcept {} // NOLINT(modernize-use-equals-default,cppcoreguidelines-pro-type-member-init): peek and parse write the bytes before they are read

  auto AlpnOffer::peek(int socket) noexcept -> Read {
    [[tbc::unsafe("recv writes at most bytes_.size() bytes into bytes_")]] const auto count = ::recv(socket, bytes_.dataMut(), bytes_.size(), MSG_PEEK);
    if (count <= 0) {
      return count < 0 && socketWouldBlock(sys::lastError()) ? Read::pending : Read::ended;
    }

    tls_ = bytes_[0] == handshake_record;
    if (!tls_) {
      return Read::complete;
    }

    const auto available = static_cast<std::size_t>(count);
    std::size_t cursor = 0;
    std::size_t collected = 0;
    // One mutable borrow of the bytes: the records are read from it and their bodies gathered at its
    // front, as Rust's copy_within does.
    const std::span<std::uint8_t> buffer = bytes_.viewMut();

    while (cursor < available) {
      if (available - cursor < record_header_bytes) {
        return incomplete(available);
      }

      const auto length = handshakeRecordLength(buffer.subspan(cursor, record_header_bytes), handshake_record, maximum_record_bytes);
      if (!length) {
        return Read::complete;
      }

      if (available - cursor - record_header_bytes < *length) {
        return incomplete(available);
      }

      // The body moves toward the front, ahead of where the copy reads.
      std::ranges::copy(buffer.subspan(cursor + record_header_bytes, *length), buffer.subspan(collected).begin());
      collected += *length;
      cursor += record_header_bytes + *length;
      if (collected >= 4) {
        const auto expected = bigEndian24(buffer.subspan(1));
        if (expected > maximum_hello_bytes - 4 || buffer[0] != client_hello) {
          return Read::complete;
        }

        if (collected >= expected + 4) {
          parseStored(expected + 4);
          return Read::complete;
        }
      }
    }

    return incomplete(available);
  }

  void AlpnOffer::parse(std::span<const std::uint8_t> handshake) noexcept {
    if (handshake.size() > bytes_.size()) {
      parseStored(0);
      return;
    }

    std::ranges::copy(handshake, bytes_.viewMut().begin());
    parseStored(handshake.size());
  }

  bool AlpnOffer::tls() const noexcept {
    return tls_;
  }

  bool AlpnOffer::valid() const noexcept {
    return valid_;
  }

  bool AlpnOffer::encrypted() const noexcept {
    return encrypted_;
  }

  std::string_view AlpnOffer::serverName() const noexcept {
    return server_name_.view();
  }

  std::span<const std::uint8_t> AlpnOffer::encoded() const noexcept {
    return std::span{bytes_}.subspan(protocols_offset_, protocols_size_);
  }

  void AlpnOffer::parseStored(std::size_t size) noexcept {
    const auto handshake = std::span<const std::uint8_t>{bytes_}.first(size);

    protocols_offset_ = 0;
    protocols_size_ = 0;
    valid_ = false;
    encrypted_ = false;
    server_name_ = {};
    Cursor record{handshake};
    if (record.byte() != client_hello) {
      return;
    }

    const auto declared = record.take(handshake_length_bytes);
    if (declared.size() != 3 || bigEndian24(declared) != record.remaining()) {
      return;
    }

    record.take(version_bytes + random_bytes);
    record.take(record.byte());
    const auto ciphers = record.word();
    if (ciphers == 0 || ciphers % 2 != 0) {
      return;
    }

    record.take(ciphers);
    record.take(record.byte());
    if (record.failed()) {
      return;
    }

    if (record.empty()) {
      valid_ = true;
      return;
    }

    const auto extension_bytes = record.take(record.word());

    if (record.failed() || !record.empty()) {
      return;
    }

    // The record is empty past the extensions, so they end the handshake.
    const auto extensions = readExtensions(extension_bytes, handshake.size() - extension_bytes.size(), server_name_);

    protocols_offset_ = extensions.protocols_offset;
    protocols_size_ = extensions.protocols_size;
    encrypted_ = extensions.encrypted;
    valid_ = extensions.valid;
  }

  auto AlpnOffer::readExtensions(std::span<const std::uint8_t> extension_bytes, std::size_t offset, FixedText<ProxyHostname::maximum_bytes>& name) noexcept -> Extensions {
    Extensions result;
    bool seen_alpn = false;
    bool seen_name = false;
    Cursor extensions{extension_bytes};

    while (!extensions.empty()) {
      const auto kind = extensions.word();
      const auto body = extensions.take(extensions.word());

      if (extensions.failed()) {
        return result;
      }

      if (kind == alpn_extension) {
        if (seen_alpn || !protocols(body)) {
          return result;
        }

        seen_alpn = true;
        // The body ends where the unread extensions begin.
        result.protocols_offset = offset + (extension_bytes.size() - extensions.remaining() - body.size()) + 2;
        result.protocols_size = body.size() - 2;
      } else if (kind == server_name_extension) {
        if (seen_name || !serverName(body, name)) {
          return result;
        }

        seen_name = true;
      } else if (kind == encrypted_hello_extension) {
        result.encrypted = true;
      }
    }

    result.valid = true;
    return result;
  }

  AlpnOffer::Cursor::Cursor(std::span<const std::uint8_t> bytes) noexcept
      : bytes_(bytes) {}

  std::span<const std::uint8_t> AlpnOffer::Cursor::take(std::size_t count) noexcept {
    if (count > bytes_.size()) {
      failed_ = true;
      bytes_ = {};
      return {};
    }

    const auto result = bytes_.first(count);

    bytes_ = bytes_.subspan(count);
    return result;
  }

  std::uint8_t AlpnOffer::Cursor::byte() noexcept {
    const auto value = take(1);

    return value.empty() ? 0 : value.front();
  }

  std::uint16_t AlpnOffer::Cursor::word() noexcept {
    const auto value = take(2);

    return value.empty() ? 0 : static_cast<std::uint16_t>(bigEndian16(value));
  }

  bool AlpnOffer::Cursor::failed() const noexcept {
    return failed_;
  }

  bool AlpnOffer::Cursor::empty() const noexcept {
    return bytes_.empty();
  }

  std::size_t AlpnOffer::Cursor::remaining() const noexcept {
    return bytes_.size();
  }

  auto AlpnOffer::incomplete(std::size_t count) const noexcept -> Read {
    return count == bytes_.size() ? Read::complete : Read::pending;
  }

  bool AlpnOffer::serverName(std::span<const std::uint8_t> extension, FixedText<ProxyHostname::maximum_bytes>& name) noexcept { // NOLINT(bugprone-exception-escape): assign throws only past the capacity validTarget keeps the host within
    Cursor names{extension};
    const auto length = names.word();
    if (names.failed() || length != names.remaining()) {
      return false;
    }

    while (!names.empty()) {
      const auto type = names.byte();
      const auto value = names.take(names.word());

      if (names.failed()) {
        return false;
      }

      if (type == 0) {
        const auto host = textView(value);
        if (!name.view().empty() || !ProxyHostname::validTarget(host)) {
          return false;
        }

        name.assign(host);
      }
    }

    return true;
  }

  bool AlpnOffer::protocols(std::span<const std::uint8_t> extension) noexcept {
    Cursor names{extension};
    const auto declared = names.word();
    if (names.failed() || declared == 0 || declared != names.remaining()) {
      return false;
    }

    while (!names.empty()) {
      const auto length = names.byte();

      names.take(length);
      if (names.failed() || length == 0) {
        return false;
      }
    }

    return true;
  }

  bool AlpnSelection::assign(std::span<const unsigned char> protocol) noexcept {
    if (protocol.size() > name_.size()) {
      return false;
    }

    std::ranges::copy(protocol, name_.viewMut().begin());
    length_ = static_cast<unsigned char>(protocol.size());
    return true;
  }

  std::span<const unsigned char> AlpnSelection::protocol() const noexcept {
    return std::span{name_}.first(length_);
  }

  int AlpnSelection::select(SSL* connection, const unsigned char** selected, unsigned char* length, const unsigned char* offered, unsigned offered_length, [[maybe_unused]] void* argument) noexcept { // NOLINT(readability-function-size): OpenSSL's ALPN callback takes six parameters
    [[tbc::unsafe("only child connections carry this callback, and initialize sets each one's app data to its session's selection, which outlives the connection")]] const auto* selection = static_cast<const AlpnSelection*>(SSL_get_app_data(connection));
    if (selection == nullptr || selection->length_ == 0) {
      return SSL_TLSEXT_ERR_NOACK;
    }

#pragma clang unsafe_buffer_usage begin
    // OpenSSL hands the offer as a pointer and its length.
    [[tbc::unsafe("OpenSSL's ALPN callback hands offered as the client's protocol list, offered_length bytes it keeps through the call")]] std::span<const unsigned char> names{offered, offered_length};
#pragma clang unsafe_buffer_usage end

    while (!names.empty()) {
      const auto size = names.front();

      names = names.subspan(1);
      if (size > names.size()) {
        return SSL_TLSEXT_ERR_ALERT_FATAL;
      }

      if (std::ranges::equal(names.first(size), selection->protocol())) {
        // OpenSSL keeps the name by address while the selection, the connection's app data, lives.
        [[tbc::unsafe("OpenSSL's ALPN select callback hands out and outlen, where it reads the choice back, never null")]] {
          *selected = tbc::raw(selection->name_.data());
          *length = selection->length_;
        }

        return SSL_TLSEXT_ERR_OK;
      }

      names = names.subspan(size);
    }

    return SSL_TLSEXT_ERR_ALERT_FATAL;
  }

  TlsTrustStore::TlsTrustStore(ConcurrentMemory& memory, const TlsLibrary& library) {
    requireTls(library.uses(memory), "TLS trust allocator does not match its library");
    [[tbc::unsafe("X509_STORE_new takes no argument, and store_ owns what it returns")]] {
      store_.reset(X509_STORE_new());
    }

    requireTls(store_ != nullptr, "Allocate TLS trust store");
  }

  void TlsTrustStore::addDer(std::span<const unsigned char> encoded) {
    requireTls(!encoded.empty() && encoded.size() <= maximum_certificate_bytes, "Invalid TLS root certificate size");
    const auto* position = encoded.data();
    [[tbc::unsafe("d2i_X509 reads at most encoded.size() bytes from position, encoded's start, and certificate owns what it returns")]] TlsCertificate certificate{d2i_X509(nullptr, &position, static_cast<long>(encoded.size()))}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(certificate != nullptr && position == std::to_address(encoded.end()), "Decode TLS root certificate");
    [[tbc::unsafe("certificate is the live X509 decoded above, checked non-null")]] {
      add(certificate.get());
    }
  }

  void TlsTrustStore::add(X509* certificate) {
    [[tbc::unsafe("now owns the time ASN1_TIME_set allocates and frees it once with ASN1_TIME_free")]] TlsHandle<ASN1_TIME, ASN1_TIME_free> now{ASN1_TIME_set(nullptr, std::time(nullptr))}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep

    requireTls(now != nullptr, "Read TLS trust validation time");
    [[tbc::unsafe("certificate is a live X509 by the precondition, and now is checked non-null")]] const int expiration = ASN1_TIME_compare(X509_get0_notAfter(certificate), now.get());

    requireTls(expiration != -2, "Invalid TLS root expiration");
    if (expiration < 0) {
      return;
    }

    // A copy of the store's object list, taken under its lock; get0 handed out the store's own list.
    [[tbc::unsafe("store_ is the live store this object owns, and objects owns the copy get1 returns")]] const TlsObjects objects{X509_STORE_get1_objects(store_.get())};

    requireTls(objects != nullptr, "Read TLS trust anchors");
    for (int index = 0; index < sk_X509_OBJECT_num(objects.get()); ++index) {
      const auto* object = sk_X509_OBJECT_value(objects.get(), index);
      [[tbc::unsafe("index is below the list's count, so object is one of its live objects")]] const auto type = X509_OBJECT_get_type(object);
      if (type != X509_LU_X509) {
        continue;
      }

      [[tbc::unsafe("object holds a certificate, checked above, which the list keeps alive, and certificate is a live X509 by the precondition")]] const bool same = X509_cmp(X509_OBJECT_get0_X509(object), certificate) == 0;
      if (same) {
        return;
      }
    }

    [[tbc::unsafe("store_ is the live store this object owns, and X509_STORE_add_cert takes its own reference to certificate, a live X509 by the precondition")]] const auto added = X509_STORE_add_cert(store_.get(), certificate);

    requireTls(added == 1, "Add TLS trust anchor");
    ++count_;
  }

  X509_STORE* TlsTrustStore::native() const noexcept {
    return store_.get();
  }

  std::size_t TlsTrustStore::count() const noexcept {
    return count_;
  }

  TlsContexts::TlsContexts(ConcurrentMemory& memory, const TlsLibrary& library, const TlsTrustStore& trust) {
    requireTls(library.uses(memory), "TLS contexts allocator does not match its library");
    [[tbc::unsafe("SSL_CTX_new takes the static methods OpenSSL returns, and origin_ and child_ own the contexts it makes")]] {
      origin_.reset(SSL_CTX_new(TLS_client_method()));
      child_.reset(SSL_CTX_new(TLS_server_method()));
    }

    requireTls(origin_ != nullptr && child_ != nullptr, "Allocate TLS contexts");
    [[tbc::unsafe("origin_ and child_ are the live contexts this object owns, checked non-null above; the trust store outlives them, and select has the signature OpenSSL's ALPN callback takes")]] {
      for (auto* context : {origin_.get(), child_.get()}) {
        requireTls(SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION) == 1, "Set TLS minimum version");
        // A TCP half-close ends only the receiving direction. HTTP framing
        // determines whether that EOF truncates an unfinished message.
        SSL_CTX_set_options(context, SSL_OP_NO_COMPRESSION | SSL_OP_NO_RENEGOTIATION | SSL_OP_IGNORE_UNEXPECTED_EOF);
        SSL_CTX_set_mode(context, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
        SSL_CTX_set_session_cache_mode(context, SSL_SESS_CACHE_OFF);
      }

      SSL_CTX_set_verify(origin_.get(), SSL_VERIFY_PEER, nullptr);
      requireTls(SSL_CTX_set1_verify_cert_store(origin_.get(), trust.native()) == 1, "Set TLS origin trust");
      requireTls(SSL_CTX_set_num_tickets(child_.get(), 0) == 1, "Disable TLS session tickets");
      SSL_CTX_set_alpn_select_cb(child_.get(), &AlpnSelection::select, nullptr);
    }
  }

  SSL_CTX* TlsContexts::origin() const noexcept {
    return origin_.get();
  }

  SSL_CTX* TlsContexts::child() const noexcept {
    return child_.get();
  }

  TlsSession::TlsSession(tbc::ref_a<TlsContexts> contexts, tbc::val_a<std::shared_ptr<const CertificateAuthority>> authority, TunnelRoute route, tbc::mut_a<ConcurrentMemory> memory, tbc::val_a<ds::Box<AlpnOffer, ConcurrentMemory>> offer)
      : contexts_(contexts),
        authority_(std::move(authority)),
        sockets_(route.sockets),
        offered_(offer.hasValue()),
        offer_(offer ? std::move(offer) : ds::makeBox<AlpnOffer>(memory)) {
    requireTls(authority_ != nullptr, "TLS authority is unavailable");
    requireTls(TlsHostname::valid(route.hostname), "Invalid TLS session hostname");
    hostname_.assign(route.hostname);
  }

  TlsSession::~TlsSession() {
    [[tbc::unsafe("each connection is shut down only when the session owns it, checked non-null")]] {
      if (child_) {
        SSL_shutdown(child_.get());
      }

      if (origin_) {
        SSL_shutdown(origin_.get());
      }
    }
  }

  auto TlsSession::advance() noexcept -> State {
    TELAR_TRACE("tls.advanceHandshake");
    try {
      if (state_ == State::initialize) {
        initialize();
      }

      if (state_ == State::offer && !offerProtocols()) {
        return state_;
      }

      if (state_ == State::origin && handshake(origin_.get(), origin_waiting_)) {
        mirrorProtocol();
        state_ = State::child;
        failure_ = Failure::child_handshake;
      }

      if (state_ == State::child && handshake(child_.get(), child_waiting_)) {
        state_ = State::established;
        failure_ = Failure::none;
      }
    } catch (...) {
      state_ = State::failed;
    }

    return state_;
  }

  bool TlsSession::offerProtocols() {
    if (!offered_) {
      const auto now = std::chrono::steady_clock::now();
      if (now < offer_after_) {
        return false;
      }

      const auto read = offer_.getMut().peek(sockets_.child);
      if (read == AlpnOffer::Read::pending) {
        offer_after_ = now + std::chrono::milliseconds{2};
        return false;
      }

      failure_ = Failure::client_hello;
      requireTls(read == AlpnOffer::Read::complete, "Read TLS ClientHello");
    }

    const auto names = offer_->encoded();

    failure_ = Failure::origin_handshake;
    // OpenSSL copies the protocols, so the offer is done with.
    [[tbc::unsafe("origin_ is open since initialize, and SSL_set_alpn_protos copies names.size() bytes of names")]] const auto offered = SSL_set_alpn_protos(origin_.get(), names.data(), static_cast<unsigned>(names.size()));

    requireTls(offered == 0, "Set TLS origin ALPN offer");
    offer_.reset();
    state_ = State::origin;
    return true;
  }

  auto TlsSession::state() const noexcept -> State {
    return state_;
  }

  auto TlsSession::failure() const noexcept -> Failure {
    return state_ == State::failed ? failure_ : Failure::none;
  }

  StreamReadiness TlsSession::waiting(TlsSide side) const noexcept {
    if (side == TlsSide::child && state_ == State::offer) {
      return offer_after_ == std::chrono::steady_clock::time_point{} ? StreamReadiness::readable : StreamReadiness::none;
    }

    if (side == TlsSide::child) {
      return state_ == State::child ? child_waiting_ : StreamReadiness::none;
    }

    return state_ == State::origin ? origin_waiting_ : StreamReadiness::none;
  }

  ds::Option<std::chrono::steady_clock::time_point> TlsSession::deadline() const noexcept {
    return state_ == State::offer && offer_after_ != std::chrono::steady_clock::time_point{} ? ds::Option{offer_after_} : ds::none;
  }

  HttpProtocol TlsSession::protocol() const noexcept {
    const auto selected = selection_.protocol();
    if (selected.size() == 2 && selected[0] == 'h' && selected[1] == '2') {
      return HttpProtocol::http2;
    }

    constexpr std::string_view http11 = "http/1.1";

    return std::ranges::equal(selected, http11) ? HttpProtocol::http11 : HttpProtocol::other;
  }

  bool TlsSession::unnegotiated() const noexcept {
    return selection_.protocol().empty();
  }

  auto& TlsSession::input(TlsSide side) noexcept {
    return side == TlsSide::child ? child_input_ : origin_input_;
  }

  StreamResult TlsSession::read(TlsSide side, std::span<std::uint8_t> destination) noexcept {
    auto& buffer = input(side);
    if (!buffer.empty()) {
      return {.state = StreamResult::State::data, .bytes = buffer.copyTo(destination)};
    }

    return readNative(side, destination);
  }

  StreamResult TlsSession::write(TlsSide side, std::span<const std::uint8_t> bytes) noexcept {
    if (state_ != State::established) {
      return {.state = StreamResult::State::failed};
    }

    [[tbc::unsafe("ERR_clear_error takes no argument and clears this thread's error queue")]] {
      ERR_clear_error();
    }

    std::size_t sent = 0;
    auto* connection = endpoint(side);
    [[tbc::unsafe("an established session's connections are open, and SSL_write_ex reads at most bytes.size() bytes of bytes and writes sent")]] const int result = SSL_write_ex(connection, bytes.data(), bytes.size(), &sent);

    return result == 1 ? StreamResult{.state = StreamResult::State::data, .bytes = sent} : ioFailure(connection, result);
  }

  StreamResult TlsSession::peek(TlsSide side, std::span<std::uint8_t> destination) noexcept {
    const auto visible = peekView(side, destination.size());

    std::ranges::copy(visible.bytes, destination.begin());

    return {.state = visible.state, .bytes = visible.bytes.size(), .waiting = visible.waiting};
  }

  StreamView TlsSession::peekView(TlsSide side, std::size_t maximum) noexcept {
    return input(side).peek([&](std::span<std::uint8_t> destination) noexcept {
      return readNative(side, destination);
    },
        maximum);
  }

  void TlsSession::consume(TlsSide side, std::size_t count) noexcept {
    input(side).consume(count);
  }

  bool TlsSession::buffered(TlsSide side) const noexcept {
    const auto& buffer = side == TlsSide::child ? child_input_ : origin_input_;
    [[tbc::unsafe("SSL_pending is read only once the session is established, when its connections are open")]] const bool buffered = state_ == State::established && (!buffer.empty() || SSL_pending(endpoint(side)) > 0);

    return buffered;
  }

  void TlsSession::halfClose(TlsSide side) noexcept {
    [[tbc::unsafe("shutdown takes a descriptor and a flag, and reads no memory")]] {
      ::shutdown(side == TlsSide::child ? sockets_.child : sockets_.origin, SHUT_WR);
    }
  }

  StreamResult TlsSession::readNative(TlsSide side, std::span<std::uint8_t> destination) noexcept {
    if (state_ != State::established) {
      return {.state = StreamResult::State::failed};
    }

    [[tbc::unsafe("ERR_clear_error takes no argument and clears this thread's error queue")]] {
      ERR_clear_error();
    }

    std::size_t received = 0;
    auto* connection = endpoint(side);
    [[tbc::unsafe("an established session's connections are open, and SSL_read_ex writes at most destination.size() bytes into destination and writes received")]] const int result = SSL_read_ex(connection, destination.data(), destination.size(), &received);

    return result == 1 ? StreamResult{.state = StreamResult::State::data, .bytes = received} : ioFailure(connection, result);
  }

  void TlsSession::initialize() {
    failure_ = Failure::context;
    [[tbc::unsafe("contexts_ owns both contexts, live while it outlives the session, and origin_ and child_ own the connections SSL_new makes")]] {
      origin_.reset(SSL_new(contexts_.origin()));
      child_.reset(SSL_new(contexts_.child()));
    }

    requireTls(origin_ != nullptr && child_ != nullptr, "Allocate TLS connections");
    // The selection is a field of the session, which does not move and drops the connections first.
    [[tbc::unsafe("origin_ and child_ are the connections the session owns, checked non-null above, and selection_ outlives child_")]] {
      requireTls(SSL_set_fd(origin_.get(), sockets_.origin) == 1 && SSL_set_fd(child_.get(), sockets_.child) == 1, "Attach TLS sockets");
      SSL_set_connect_state(origin_.get());
      SSL_set_accept_state(child_.get());
      SSL_set_app_data(child_.get(), &selection_);
    }

    ds::Array<char, ProxyHostname::maximum_bytes + 1> terminated{};

    std::copy(hostname_.view().begin(), hostname_.view().end(), terminated.dataMut());
    [[tbc::unsafe("terminated starts zeroed and holds a hostname of at most maximum_bytes, one byte short of its size, so it ends with a NUL; origin_ is open, checked above")]] {
      if (TlsHostname::numeric(hostname_.view())) {
        requireTls(X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(origin_.get()), terminated.data()) == 1, "Set TLS origin IP verification");
      } else {
        requireTls(SSL_set1_dnsname(origin_.get(), terminated.data()) == 1, "Set TLS origin hostname verification");
        requireTls(SSL_set_tlsext_host_name(origin_.get(), terminated.data()) == 1, "Set TLS origin server name");
      }
    }

    failure_ = Failure::mint;
    const auto leaf = authority_->mint(hostname_.view());

    [[tbc::unsafe("child_ is open, checked above, and each call takes its own reference to the certificate or key, which leaf and the authority keep alive meanwhile")]] {
      requireTls(SSL_use_certificate(child_.get(), leaf.certificate.get()) == 1 && SSL_use_PrivateKey(child_.get(), leaf.key.get()) == 1 && SSL_add1_chain_cert(child_.get(), authority_->certificate()) == 1, "Configure TLS child certificate");
    }

    state_ = State::offer;
  }

  bool TlsSession::handshake(SSL* connection, StreamReadiness& waiting) {
    [[tbc::unsafe("ERR_clear_error takes no argument and clears this thread's error queue")]] {
      ERR_clear_error();
    }

    [[tbc::unsafe("advance passes one of the session's connections, which initialize opened")]] const int result = SSL_do_handshake(connection);
    if (result == 1) {
      waiting = StreamReadiness::none;
      return true;
    }

    const auto failure = ioFailure(connection, result);

    requireTls(failure.state == StreamResult::State::blocked, "TLS handshake failed");
    waiting = failure.waiting;
    return false;
  }

  void TlsSession::mirrorProtocol() {
    const unsigned char* selected = nullptr;
    unsigned length = 0;

    [[tbc::unsafe("origin_ is open since initialize, and SSL_get0_alpn_selected writes selected and length, locals of this frame")]] {
      SSL_get0_alpn_selected(origin_.get(), &selected, &length);
    }

#pragma clang unsafe_buffer_usage begin
    // OpenSSL hands the selection as a pointer and its length.
    const std::span<const unsigned char> protocol{selected, length};
#pragma clang unsafe_buffer_usage end

    requireTls(selection_.assign(protocol), "Invalid TLS origin ALPN selection");
  }

  StreamResult TlsSession::ioFailure(SSL* connection, int result) noexcept {
    [[tbc::unsafe("the session passes one of its connections, which initialize opened, with the result of its last call")]] const auto error = SSL_get_error(connection, result);

    switch (error) {
    case SSL_ERROR_WANT_READ:
      return {.state = StreamResult::State::blocked, .bytes = 0, .waiting = StreamReadiness::readable};
    case SSL_ERROR_WANT_WRITE:
      return {.state = StreamResult::State::blocked, .bytes = 0, .waiting = StreamReadiness::writable};
    case SSL_ERROR_ZERO_RETURN:
      return {.state = StreamResult::State::ended};
    default:
      return {.state = StreamResult::State::failed};
    }
  }

  SSL* TlsSession::endpoint(TlsSide side) const noexcept {
    return side == TlsSide::child ? child_.get() : origin_.get();
  }

  TlsInterception::TlsInterception(tbc::ref_a<TlsContexts> contexts, tbc::val_a<std::shared_ptr<const CertificateAuthority>> authority) noexcept
      : contexts_(contexts),
        replacement_(std::move(authority)) {}

  tbc::val_a<ds::Box<TlsSession, ConcurrentMemory>> TlsInterception::open(tbc::mut_a<ConcurrentMemory> memory, TunnelSockets sockets, std::string_view hostname, tbc::val_a<ds::Box<AlpnOffer, ConcurrentMemory>> offer) const {
    requireTls(!suspended_.load(std::memory_order_acquire), "TLS authority synchronization is in progress");
    return ds::makeBox<TlsSession>(memory, contexts_, snapshot(), TunnelRoute{.sockets = sockets, .hostname = hostname}, memory, std::move(offer));
  }

  tbc::val_a<ds::Box<TlsSession, ConcurrentMemory>> TlsInterception::open(tbc::mut_a<ConcurrentMemory> memory, TunnelSockets sockets, std::string_view hostname) const {
    return open(memory, sockets, hostname, ds::Box<AlpnOffer, ConcurrentMemory>{});
  }

  tbc::val_a<std::shared_ptr<const CertificateAuthority>> TlsInterception::snapshot() const noexcept {
    const std::scoped_lock lock{mutex_};

    return replacement_;
  }

  void TlsInterception::replace(tbc::val_a<std::shared_ptr<const CertificateAuthority>> authority) noexcept {
    const std::scoped_lock lock{mutex_};

    replacement_.swap(authority);
  }

  void TlsInterception::suspend(bool value) noexcept {
    suspended_.store(value, std::memory_order_release);
  }

  bool TlsInterception::suspended() const noexcept {
    return suspended_.load(std::memory_order_acquire);
  }

  TlsStream::TlsStream(TlsSession& session, TlsSide side) noexcept
      : session_(session),
        side_(side) {}

  StreamResult TlsStream::read(std::span<std::uint8_t> destination) noexcept {
    return session_.read(side_, destination);
  }

  StreamResult TlsStream::peek(std::span<std::uint8_t> destination) noexcept {
    return session_.peek(side_, destination);
  }

  StreamView TlsStream::peekView(std::size_t maximum) noexcept {
    return session_.peekView(side_, maximum);
  }

  void TlsStream::consume(std::size_t count) noexcept {
    session_.consume(side_, count);
  }

  StreamResult TlsStream::write(std::span<const std::uint8_t> bytes) noexcept {
    return session_.write(side_, bytes);
  }

  void TlsStream::halfClose() noexcept {
    session_.halfClose(side_);
  }

}
