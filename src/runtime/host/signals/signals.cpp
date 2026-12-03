module telar.runtime.host.signals;

import telar.platform.error;
import telar.platform.fs;
import telar.sys.posix;
import telar.base.ds;

namespace telar::runtime {

  CompletionSignal::CompletionSignal() {
    ds::Array<int, 2> descriptors{};
    [[tbc::unsafe("pipe writes two descriptors into descriptors, an array of two ints")]] const bool created = ::pipe(descriptors.dataMut()) == 0;
    if (!created) {
      throw SystemError{"Create completion pipe"};
    }

    reader_ = FileDescriptor{descriptors[0]};
    writer_ = FileDescriptor{descriptors[1]};
    setCloseOnExec(reader_.get());
    setCloseOnExec(writer_.get());
    setNonblocking(reader_.get());
    setNonblocking(writer_.get());
  }

  void CompletionSignal::notify() noexcept {
    const ds::Array<std::uint8_t, 1> byte{1};

    // writeDescriptor retries on EINTR and gives up on any other failure, a full pipe included.
    writeDescriptor(writer_.get(), byte);
  }

  void CompletionSignal::drain() noexcept {
    // Each notification writes one byte; a drain reads them in batches.
    constexpr std::size_t drain_bytes = 64;
    ds::Array<std::uint8_t, drain_bytes> bytes{};

    [[tbc::unsafe("read writes at most bytes.size() bytes into bytes")]] {
      while (::read(reader_.get(), bytes.dataMut(), bytes.size()) > 0) {
      }
    }
  }

  bool CompletionSignal::consume() noexcept {
    std::uint8_t byte = 0;
    ssize_t count = -1;

    [[tbc::unsafe("read writes at most sizeof(byte) bytes into byte, a local of that size")]] {
      count = ::read(reader_.get(), &byte, sizeof(byte));
      while (count < 0 && sys::lastError() == EINTR) {
        count = ::read(reader_.get(), &byte, sizeof(byte));
      }
    }

    return count == sizeof(byte);
  }

  int CompletionSignal::descriptor() const noexcept {
    return reader_.get();
  }

  void CancellationSignal::request() noexcept {
    requested_.store(true, std::memory_order_relaxed);
    wake_.notify();
  }

  bool CancellationSignal::requested() const noexcept {
    return requested_.load(std::memory_order_relaxed);
  }

  int CancellationSignal::descriptor() const noexcept {
    return wake_.descriptor();
  }

}
