module;

module telar.runtime.traffic.proxy.http2_capture_streams;
import telar.base.ds;

namespace telar::runtime {

  ConnectHead::ConnectHead() noexcept = default;

  auto ConnectHead::receive(int socket) noexcept -> Read {
    SocketStream stream{socket};

    return reader_.receive(stream, storage_.bytes(), "\r\n\r\n");
  }

  std::string_view ConnectHead::text() noexcept {
    const auto head = storage_.bytes().first(reader_.length());

    [[tbc::unsafe("char may alias the head's bytes, and the view covers the span's size")]] {
      return {reinterpret_cast<const char*>(head.data()), head.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): char may alias the head's bytes, and no cast-free view reads bytes as text
    }
  }

  void ConnectHead::erase() noexcept {
    eraseSensitive(std::as_writable_bytes(storage_.bytes()));
    reader_.reset();
  }

  ProxyConnectionPolicy::ProxyConnectionPolicy(Time now) noexcept
      : since_(now),
        active_(now) {}

  void ProxyConnectionPolicy::enter(Phase phase, Time now) noexcept {
    if (phase_ != phase) {
      phase_ = phase;
      since_ = now;
    }
  }

  void ProxyConnectionPolicy::touch(Time now) noexcept {
    active_ = now;
  }

  void ProxyConnectionPolicy::exchanges(std::uint32_t count) noexcept {
    exchanges_ = count;
  }

  auto ProxyConnectionPolicy::phase() const noexcept -> Phase {
    return phase_;
  }

  auto ProxyConnectionPolicy::since() const noexcept -> Time {
    return since_;
  }

  auto ProxyConnectionPolicy::active() const noexcept -> Time {
    return active_;
  }

  auto ProxyConnectionPolicy::expired(Time now) const noexcept -> Closure {
    switch (phase_) {
    case Phase::connect_head:
      return now - since_ >= head_timeout ? Closure::head_timeout : Closure::none;
    case Phase::establishing:
      return now - since_ >= establishment_timeout ? Closure::establishment_timeout : Closure::none;
    case Phase::half_closed:
      return now - active_ >= half_closed_timeout ? Closure::half_closed_timeout : Closure::none;
    case Phase::open:
    case Phase::idle:
    case Phase::closing:
      return Closure::none;
    }

    // A phase outside the enumeration has no deadline either.
    return Closure::none;
  }

  bool ProxyConnectionPolicy::evictable(Closure reason, Time now) const noexcept {
    switch (reason) {
    case Closure::evict_head:
      return phase_ == Phase::connect_head && now - since_ >= evictable_head_age;
    case Closure::evict_idle:
      return phase_ == Phase::idle && exchanges_ == 0 && now - active_ >= evictable_idle_age;
    case Closure::evict_silent:
      return phase_ == Phase::open && exchanges_ == 0 && now - active_ >= evictable_silent_age;
    case Closure::none:
    case Closure::head_timeout:
    case Closure::establishment_timeout:
    case Closure::half_closed_timeout:
      return false;
    }

    // A reason outside the enumeration evicts nothing either.
    return false;
  }

  void ProxyCounters::record(ProxyCounter counter, std::uint64_t count) noexcept {
    counters_.atMut(static_cast<std::size_t>(counter)).fetch_add(count, std::memory_order_relaxed);
  }

  std::uint64_t ProxyCounters::read(ProxyCounter counter) const noexcept {
    return counters_[static_cast<std::size_t>(counter)].load(std::memory_order_relaxed);
  }

  auto ProxyCounters::snapshot() const noexcept -> ds::Array<std::uint64_t, capacity> {
    ds::Array<std::uint64_t, capacity> result{};

    for (std::size_t index = 0; index != capacity; ++index) {
      result.atMut(index) = counters_[index].load(std::memory_order_relaxed);
    }

    return result;
  }

  std::uint64_t ProxyMetrics::read(ProxyCounter counter) const noexcept {
    return counters[static_cast<std::size_t>(counter)];
  }
}
