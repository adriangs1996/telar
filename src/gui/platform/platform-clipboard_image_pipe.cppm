export module telar.gui.platform:clipboard_image_pipe;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.gui.foundation.core;
#ifndef __APPLE__
import telar.platform.primitives;
#endif

export {
  namespace telar::gui::platform {

    enum class ClipboardImageError : std::uint8_t {
      no_image,
      changed,
      source_bytes,
      png_bytes,
      pixels,
      invalid_image,
      read_failed,
    };

    // The transfer status shared between the clipboard reader and pipe on Linux.
    class ClipboardImageTransfer {
    public:
      void fail(ClipboardImageError error) noexcept;
      [[nodiscard]] ds::Option<ClipboardImageError> failure() const noexcept;

    private:
      ClipboardImageError error_ = ClipboardImageError::read_failed;
      std::atomic<bool> failed_ = false;
    };

    class ClipboardImageFailure final : public std::exception {
    public:
      explicit ClipboardImageFailure(ClipboardImageError code) noexcept;

      [[nodiscard]] ClipboardImageError code() const noexcept;
      [[nodiscard]] const char* what() const noexcept override;

    private:
      ClipboardImageError code_;
    };

    // Snapshot on the GUI thread; materialize and encode on one joined worker.
    //
    // On macOS the snapshot copies what the pasteboard offers, the paths of its file URLs and the
    // bytes of one image representation, so the worker reads files and decodes bytes the source
    // owns and never reaches the pasteboard, which Apple documents no thread safety for. Elsewhere
    // the source retains native clipboard ownership without retaining a window.
    class ClipboardImageSource {
    public:
#ifdef __APPLE__
      // The source copies what it reads into memory, region `a`.
      [[tbc::unchecked("pasteboard is null or a live NSPasteboard, read on the thread that owns it")]] [[nodiscard]] static tbc::val_a<ClipboardImageSource> copyPasteboard(tbc::mut_a<ApplicationAllocator> memory, void* pasteboard);
#endif
      ~ClipboardImageSource();
      ClipboardImageSource(const ClipboardImageSource&) = delete;
      ClipboardImageSource& operator=(const ClipboardImageSource&) = delete;
      ClipboardImageSource(ClipboardImageSource&& other) noexcept;
#ifdef __APPLE__
      // Not assigned: moving its containers into ones of another allocator would copy, which may throw.
      ClipboardImageSource& operator=(ClipboardImageSource&&) = delete;
#else
      ClipboardImageSource& operator=(ClipboardImageSource&& other) noexcept;
#endif

      // The capture is allocated from memory.
      [[nodiscard]] tbc::val_a<AttachmentCapture<ApplicationAllocator>> read(tbc::mut_a<ApplicationAllocator> memory, ClipboardCaptureRequest request) const;
      // The source keeps what it copies in memory, region `a`.
      [[tbc::unchecked("called on the GUI thread, which owns the clipboard")]] [[nodiscard]] static tbc::val_a<ClipboardImageSource> snapshot(tbc::mut_a<ApplicationAllocator> memory);
#ifndef __APPLE__
      [[nodiscard]] static ClipboardImageSource fromPipe(ApplicationAllocator& memory, runtime::FileDescriptor descriptor, std::shared_ptr<ClipboardImageTransfer> status = {});
#endif

    private:
#ifdef __APPLE__
      explicit ClipboardImageSource(tbc::mut_a<ApplicationAllocator> memory) noexcept;

      tbc::val_a<ds::Vec<ds::String<ApplicationAllocator>, ApplicationAllocator>> paths_;
      tbc::val_a<SensitiveBytes<ApplicationAllocator>> data_;
      // What the representations the snapshot left out report, as the native status codes do.
      std::uint8_t data_failure_ = 0;
#else
      explicit ClipboardImageSource(void* native, std::int64_t revision) noexcept;
      void clear() noexcept;

      void* native_ = nullptr;
      std::int64_t revision_ = 0;
#endif
    };

    struct ClipboardImagePipeLimits {
      std::size_t source_bytes = AttachmentLimits::maximum_source_bytes;
      std::size_t png_bytes = AttachmentLimits::maximum_png_bytes;
    };

    class ClipboardImagePipe {
    public:
      static constexpr std::chrono::milliseconds timeout{5000};

      template <Allocator Memory>
      [[nodiscard]] static tbc::val_a<SensitiveBytes<Memory>> read(tbc::mut_a<Memory> memory, int descriptor, ClipboardImagePipeLimits limits = {});

    private:
      static constexpr std::size_t chunk_bytes = std::size_t{16} * 1024;

      struct Chunk {
        ds::Array<std::byte, chunk_bytes> bytes{};

        Chunk() = default;
        Chunk(const Chunk&) = delete;
        Chunk& operator=(const Chunk&) = delete;
        Chunk(Chunk&&) = delete;
        Chunk& operator=(Chunk&&) = delete;

        ~Chunk();
      };

      [[nodiscard]] static std::chrono::milliseconds now();

      static void waitReadable(int descriptor, std::chrono::milliseconds deadline);
    };

    extern template SensitiveBytes<telar::Memory> ClipboardImagePipe::read<telar::Memory>(telar::Memory& memory, int descriptor, ClipboardImagePipeLimits limits);
    extern template SensitiveBytes<telar::ConcurrentMemory> ClipboardImagePipe::read<telar::ConcurrentMemory>(telar::ConcurrentMemory& memory, int descriptor, ClipboardImagePipeLimits limits);

  }
}

export namespace telar::gui::platform {
  using telar::gui::eraseSensitiveBytes;
  using telar::gui::SensitiveBytes;
}
