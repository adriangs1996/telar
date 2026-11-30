module telar.runtime.traffic.capture;

import telar.native.pcap;
import telar.sys.socket;
import telar.sys.process;
import telar.platform.error;
import telar.platform.net;
import telar.runtime.traffic.tap.protocol;
import telar.base.ds;
import telar.wire.vocabulary;

namespace telar::runtime::traffic {
  namespace {

    // poll's events that end the data channel, and pcap's flag of a running interface, as unsigned
    // values: flags are tested with unsigned bitwise operations.
    constexpr auto channel_closed = static_cast<unsigned>(POLLHUP) | static_cast<unsigned>(POLLERR) | static_cast<unsigned>(POLLNVAL);
    constexpr auto interface_up = static_cast<bpf_u_int32>(PCAP_IF_UP);

    // The deleter of a device's handle.
    [[tbc::unsafe("handle is one pcap_create opened, which the device owns alone and closes once")]] void closeHandle(pcap_t* handle) noexcept {
      pcap_close(handle);
    }

  }

  void KernelDrops::observe(Sample& previous, std::uint32_t buffer, std::uint32_t interface) noexcept {
    // libpcap counters are cumulative within one capture handle and can wrap.
    // A reopened handle gets a fresh Sample; the session total stays intact.
    const auto delta = std::uint64_t{(buffer - previous.buffer)} + (interface - previous.interface);
    constexpr auto maximum = std::numeric_limits<std::uint64_t>::max();

    total_ = delta > maximum - total_ ? maximum : total_ + delta;
    previous = {.buffer = buffer, .interface = interface};
  }

  std::uint64_t KernelDrops::count() const noexcept {
    return total_;
  }

  Capture::Device::Device(pcap_t* value, std::string_view interface, std::uint32_t identity)
      : handle(value, &closeHandle),
        index(identity) {
    name.assign(interface);
  }

  Capture::Channel::Channel(ErasingAllocator<Memory>& memory, FileDescriptor descriptor)
      : socket(std::move(descriptor)),
        output(memory) {
    output.resize(Limits::frame_bytes + Protocol::prefix_bytes);
    randomBytes(std::as_writable_bytes(std::span{&session, 1}));
  }

  Capture::Capture(Memory& memory, FileDescriptor socket)
      : memory_(memory),
        channel_(memory_, std::move(socket)) {}

  void Capture::live() {
    if (::geteuid() != 0) {
      throw std::invalid_argument{"Live interface capture requires the privileged capture helper"};
    }

    greet(Role::live_capture);
    const Signals signals;
    auto discovery = std::chrono::steady_clock::time_point::min();

    while (!Signals::stopped()) {
      const auto now = std::chrono::steady_clock::now();
      if (discovery == std::chrono::steady_clock::time_point::min() || now - discovery >= std::chrono::seconds{1}) {
        discover();
        statistics();
        discovery = now;
      }

      ds::Array<pollfd, Limits::interfaces + 1> descriptors{};

      descriptors.atMut(0) = {.fd = channel_.socket.get(), .events = POLLIN, .revents = 0};
      for (std::size_t index = 0; index < devices_.size(); ++index) {
        [[tbc::unsafe("a device owns its handle, open until the device closes")]] {
          descriptors.atMut(index + 1) = {.fd = devices_[index] ? pcap_get_selectable_fd(devices_[index]->handle.get()) : -1, .events = POLLIN, .revents = 0};
        }
      }

      constexpr int poll_ms = 100;
      [[tbc::unsafe("poll reads and writes descriptors.size() pollfd values of descriptors")]] const auto ready = ::poll(descriptors.dataMut(), descriptors.size(), poll_ms);
      if (ready < 0 && sys::lastError() != EINTR) {
        throw SystemError{"Poll packet capture"};
      }

      if ((static_cast<unsigned>(descriptors[0].revents) & channel_closed) != 0) {
        return;
      }

      drainControl();
      for (std::size_t slot = 0; slot < devices_.size(); ++slot) {
        if (devices_[slot] && !drain(slot)) {
          close(slot);
        }
      }
    }
  }

  void Capture::offline(const char* path) {
    ds::Array<char, PCAP_ERRBUF_SIZE> error{};
    [[tbc::unsafe("offline's precondition: path is NUL-terminated; pcap_open_offline writes at most PCAP_ERRBUF_SIZE bytes, error's size, into error, and file closes the handle it opened once")]] const std::unique_ptr<pcap_t, decltype(&pcap_close)> file{pcap_open_offline(path, error.dataMut()), &pcap_close};
    if (!file) {
      throw std::runtime_error{error.data()};
    }

    greet(Role::offline_capture);
    channel_.offline = true;
    for (;;) {
      pcap_pkthdr* header = nullptr;
      const u_char* bytes = nullptr;
      [[tbc::unsafe("file owns its open handle, and pcap_next_ex writes the packet's header and bytes pointers into these locals")]] const auto result = pcap_next_ex(file.get(), &header, &bytes);
      if (result == PCAP_ERROR_BREAK) {
        return;
      }

      if (result < 0) {
        [[tbc::unsafe("pcap_geterr's text, NUL-terminated, lives in the handle file owns, and runtime_error copies it")]] {
          throw std::runtime_error{pcap_geterr(file.get())};
        }
      }

      if (result > 0) {
        [[tbc::unsafe("file owns its open handle, and pcap_next_ex returned header and bytes, its caplen bytes, valid until its next call")]] {
          channel_.packet(static_cast<std::uint32_t>(pcap_datalink(file.get())), *header, bytes, "offline", 0);
        }
      }

      drainControl();
    }
  }

  Capture::Signals::Signals() {
    [[tbc::unsafe("sigemptyset and sigaddset write selected_, a sigset_t of this object")]] {
      sigemptyset(&selected_);
      sigaddset(&selected_, SIGTERM);
      sigaddset(&selected_, SIGINT);
    }

    [[tbc::unsafe("pthread_sigmask reads selected_ and writes previous_, sigset_t fields of this object")]] const auto result = pthread_sigmask(SIG_BLOCK, &selected_, &previous_);
    if (result != 0) {
      throw SystemError{"Block capture shutdown signals", result};
    }
  }

  Capture::Signals::~Signals() {
    [[tbc::unsafe("pthread_sigmask reads previous_, the mask the constructor saved, and writes no old mask")]] {
      pthread_sigmask(SIG_SETMASK, &previous_, nullptr);
    }
  }

  bool Capture::Signals::stopped() noexcept {
    sigset_t pending{};
    [[tbc::unsafe("sigpending writes pending, a sigset_t of this frame, and sigismember reads it")]] const bool stopped = ::sigpending(&pending) == 0 && ((sigismember(&pending, SIGTERM) != 0) || (sigismember(&pending, SIGINT) != 0));

    return stopped;
  }

  void Capture::greet(Role role) {
    ds::Array<Byte, Protocol::greeting_bytes> output{};

    sendAll(channel_.socket.get(), Protocol::greeting(output.viewMut(), role));
    setNonblocking(channel_.socket.get());
  }

  void Capture::drainControl() {
    ds::Array<Byte, Limits::metadata_bytes> bytes; // NOLINT(cppcoreguidelines-pro-type-member-init): offline capture drains after every packet, and recv writes what is read
    [[tbc::unsafe("recv writes at most bytes.size() bytes into bytes")]] const auto count = ::recv(channel_.socket.get(), bytes.dataMut(), bytes.size(), MSG_DONTWAIT);
    if (count == 0 || (count < 0 && !socketWouldBlock(sys::lastError()))) {
      throw SystemError{"Traffic runtime disconnected", ECONNRESET};
    }
  }

  void Capture::Channel::emit(Event event) {
    event.session = session;
    event.sequence = ++sequence;
    event.offline = offline;
    event.capture_drops = dropped;
    event.kernel_drops = kernel_drops.count();
    // One mutable borrow of the frame: the payload is encoded past its prefix, then the prefix written.
    const auto frame = output.viewMut();
    const auto payload = Protocol::encode(frame.subspan(Protocol::prefix_bytes), event);
    const auto prefix = Protocol::prefix(payload.size());

    std::ranges::copy(prefix, frame.begin());

    // Once any part of a frame is written it must finish, or close the channel.
    // Only a wholly unsent frame may be dropped under capture backpressure.
    const auto bytes = std::span<const Byte>{frame}.first(prefix.size() + payload.size());
    [[tbc::unsafe("send reads at most bytes.size() bytes of bytes, a prefix of the frame")]] const auto count = ::send(socket.get(), bytes.data(), bytes.size(), 0);
    if (count < 0 && socketWouldBlock(sys::lastError())) {
      ++dropped;
      return;
    }

    if (count < 0 && sys::lastError() == EINTR) {
      ++dropped;
      return;
    }

    if (count <= 0) {
      throw SystemError{"Publish captured packet"};
    }

    auto remaining = bytes.subspan(static_cast<std::size_t>(count));
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{1};

    while (!remaining.empty()) {
      pollfd descriptor{.fd = socket.get(), .events = POLLOUT, .revents = 0};
      constexpr int write_poll_ms = 20;

      [[tbc::unsafe("poll reads and writes descriptor, one pollfd of this frame")]] {
        ::poll(&descriptor, 1, write_poll_ms);
      }

      [[tbc::unsafe("send reads at most remaining.size() bytes of remaining, a subspan of the frame")]] const auto written = ::send(socket.get(), remaining.data(), remaining.size(), 0);
      if (written > 0) {
        remaining = remaining.subspan(static_cast<std::size_t>(written));
      } else if (written == 0 || !socketWouldBlock(sys::lastError())) {
        throw SystemError{"Publish partial capture frame"};
      }

      if (std::chrono::steady_clock::now() >= deadline) {
        throw SystemError{"Capture data channel stalled", ETIMEDOUT};
      }
    }
  }

  void Capture::Channel::notice(Kind kind, std::string_view interface, std::string_view message, std::uint32_t index) {
    emit(Event{.kind = kind, .interface_index = index, .interface = interface, .bytes = byteView(message)});
  }

  void Capture::discover() {
    pcap_if_t* raw = nullptr;
    ds::Array<char, PCAP_ERRBUF_SIZE> error{};
    [[tbc::unsafe("pcap_findalldevs writes the list's head into raw and at most PCAP_ERRBUF_SIZE bytes, error's size, into error")]] const auto found = pcap_findalldevs(&raw, error.dataMut());
    if (found < 0) {
      throw std::runtime_error{error.data()};
    }

    [[tbc::unsafe("interfaces frees the list pcap_findalldevs returned, once")]] const std::unique_ptr<pcap_if_t, decltype(&pcap_freealldevs)> interfaces{raw, &pcap_freealldevs};

    for (auto& device : devices_.viewMut()) {
      if (device) {
        device.getMut().seen = false;
      }
    }

    for (const auto* interface = raw; interface != nullptr; interface = interface->next) {
      const std::string_view name{interface->name};
      [[tbc::unsafe("pcap_findalldevs ends each interface's name with a NUL")]] const auto index = ::if_nametoindex(interface->name);
      if ((interface->flags & interface_up) == 0 || name.size() > Limits::interface_bytes || index == 0) {
        continue;
      }

      if (!keep(name, index)) {
        attach(*interface, index);
      }
    }

    for (std::size_t slot = 0; slot < devices_.size(); ++slot) {
      if (devices_[slot] && !devices_[slot]->seen) {
        close(slot);
      }
    }
  }

  bool Capture::keep(std::string_view name, std::uint32_t index) {
    const auto devices = devices_.view();
    const auto existing = std::ranges::find_if(devices, [&](const auto& device) {
      return device && device->name.view() == name;
    });
    if (existing == devices.end()) {
      return false;
    }

    const auto slot = static_cast<std::size_t>(existing - devices.begin());

    if ((*existing)->index == index) {
      devices_.atMut(slot).getMut().seen = true;
      return true;
    }

    close(slot);
    return false;
  }

  void Capture::attach(const pcap_if_t& interface, std::uint32_t index) {
    const std::string_view name{interface.name};
    ds::Array<char, PCAP_ERRBUF_SIZE> error{};
    const auto devices = devices_.view();
    const auto free = std::ranges::find_if(devices, [](const auto& device) {
      return !device;
    });
    if (free == devices.end()) {
      channel_.notice(Kind::interface_error, name, "Capture interface limit reached", index);
      return;
    }

    auto& slot = devices_.atMut(static_cast<std::size_t>(free - devices.begin()));

    [[tbc::unsafe("pcap_findalldevs ends the interface's name with a NUL, and pcap_create writes at most PCAP_ERRBUF_SIZE bytes, error's size, into error")]] pcap_t* handle = pcap_create(interface.name, error.dataMut());
    if (handle == nullptr) {
      channel_.notice(Kind::interface_error, name, error.data(), index);
      return;
    }

    slot.emplace(handle, name, index);
    auto& capture = slot.getMut();
    constexpr int read_timeout_ms = 50;
    constexpr int kernel_buffer_bytes = 1024 * 1024;

    [[tbc::unsafe("handle is the open handle slot owns, pcap_setnonblock writes at most PCAP_ERRBUF_SIZE bytes, error's size, into error, and pcap_geterr's NUL-terminated text lives in the handle until slot closes it, after notice sends it")]] {
      if (pcap_set_snaplen(handle, Limits::packet_bytes) != 0 || pcap_set_promisc(handle, 0) != 0 || pcap_set_timeout(handle, read_timeout_ms) != 0 || pcap_set_buffer_size(handle, kernel_buffer_bytes) != 0 || pcap_set_immediate_mode(handle, 1) != 0 || pcap_activate(handle) < 0 || pcap_setnonblock(handle, 1, error.dataMut()) != 0) {
        channel_.notice(Kind::interface_error, name, pcap_geterr(handle), index);
        slot.reset();
        return;
      }
    }

    [[tbc::unsafe("pcap_findalldevs ends the interface's name with a NUL")]] const auto current = ::if_nametoindex(interface.name);
    if (current != index) {
      channel_.notice(Kind::interface_error, name, "Interface changed during capture activation", index);
      slot.reset();
      return;
    }

    capture.seen = true;
    channel_.notice(Kind::interface_open, name, {}, index);
  }

  bool Capture::drain(std::size_t slot) {
    constexpr std::size_t batch_packets = 64;
    auto* handle = devices_[slot]->handle.get();
    const auto name = devices_[slot]->name;
    const auto index = devices_[slot]->index;
    [[tbc::unsafe("the device in slot owns handle, open until the device closes")]] const auto link_type = static_cast<std::uint32_t>(pcap_datalink(handle));

    for (std::size_t round = 0; round < batch_packets; ++round) {
      pcap_pkthdr* header = nullptr;
      const u_char* bytes = nullptr;
      [[tbc::unsafe("the device in slot owns handle, and pcap_next_ex writes the packet's header and bytes pointers into these locals")]] const auto result = pcap_next_ex(handle, &header, &bytes);
      if (result == 0) {
        return true;
      }

      if (result < 0) {
        [[tbc::unsafe("pcap_geterr's NUL-terminated text lives in handle, which stays open while notice sends it")]] {
          channel_.notice(Kind::interface_error, name.view(), pcap_geterr(handle), index);
        }

        return false;
      }

      [[tbc::unsafe("pcap_next_ex returned header and bytes, its caplen bytes, valid until its next call on handle")]] {
        channel_.packet(link_type, *header, bytes, name.view(), index);
      }
    }

    return true;
  }

  void Capture::Channel::packet(std::uint32_t link_type, const pcap_pkthdr& header, const u_char* bytes, std::string_view interface, std::uint32_t index) {
    constexpr std::uint64_t micros_per_second = 1000000;
    const auto captured = std::min<std::size_t>(header.caplen, Limits::packet_bytes);

    [[tbc::unsafe("packet's precondition: bytes holds header.caplen bytes, and captured is at most that")]] const Event event{
        .kind = Kind::packet,
        .timestamp_us = (static_cast<std::uint64_t>(header.ts.tv_sec) * micros_per_second) + static_cast<std::uint64_t>(header.ts.tv_usec),
        .interface_index = index,
        .link_type = link_type,
        .original_bytes = header.len,
        .interface = interface,
        .bytes = {bytes, captured},
    };

    emit(event);
  }

  void Capture::statistics() {
    for (auto& device : devices_.viewMut()) {
      if (device) {
        sample(channel_.kernel_drops, device.getMut());
      }
    }

    channel_.emit(Event{.kind = Kind::statistics});
  }

  void Capture::sample(KernelDrops& drops, Device& device) noexcept {
    pcap_stat value{};
    [[tbc::unsafe("the device owns its open handle, and pcap_stats writes value, a pcap_stat of this frame")]] const auto read = pcap_stats(device.handle.get(), &value);
    if (read == 0) {
      drops.observe(device.drops, value.ps_drop, value.ps_ifdrop);
    }
  }

  void Capture::close(std::size_t slot) {
    sample(channel_.kernel_drops, devices_.atMut(slot).getMut());
    const auto name = devices_[slot]->name;
    const auto index = devices_[slot]->index;

    channel_.notice(Kind::interface_closed, name.view(), {}, index);
    devices_.atMut(slot).reset();
  }

  EventFrame::EventFrame(ConcurrentMemory& memory, std::size_t size)
      : bytes(memory, size) {}

}
