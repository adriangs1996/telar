export module telar.runtime.terminal.graphics.pane_media.file_input;

import std;
import telar.tbc;

import telar.base.memory.allocators;
import telar.vocabulary;
import telar.platform.primitives;
import telar.runtime.terminal.kitty;
import telar.base.ds;

// Interface: graphics/atomic_frame.cppm
export {
  namespace telar::runtime {

    enum class GraphicsInputMedium : std::uint8_t {
      shared_memory,
      file,
    };

    struct AtomicFrameKey {
      std::uint32_t image_id;
      std::uint32_t placement_id;

      bool operator==(const AtomicFrameKey&) const noexcept = default;
    };

    struct AtomicFrameControl {
      AtomicFrameKey key;
      GraphicsInputMedium medium;
      std::uint32_t width;
      std::uint32_t height;
      std::uint8_t depth;
      std::size_t byte_count;

      static ds::Option<AtomicFrameControl> parse(std::string_view text) noexcept;
    };

    struct AtomicFrame {
      std::size_t start;
      std::size_t end;
      std::size_t command_start;
      std::size_t command_end;
      std::string_view encoded_name;
      AtomicFrameControl control;
      bool cursor_wrapped;

      static ds::Option<AtomicFrame> at(std::string_view bytes, std::size_t start) noexcept;

      static ds::Option<AtomicFrame> find(std::string_view bytes, std::size_t from) noexcept;

      static constexpr std::string_view prefix = "\x1b[?2026h\x1b[H\x1b_G";
      static constexpr std::string_view suffix = "\x1b\\\x1b[?2026l";
      static constexpr std::string_view cursor_save = "\x1b"
                                                      "7";
      static constexpr std::string_view cursor_restore = "\x1b"
                                                         "8";
      static constexpr std::string_view introducer = "\x1b_G";
      static constexpr std::string_view command_terminator = "\x1b\\";
    };

    struct AtomicFrameView {
      std::span<const std::uint8_t> bytes;
      std::size_t command_start;
      std::size_t command_end;
      std::string_view encoded_name;
      AtomicFrameControl control;
    };

    struct AtomicFrameResource {
      std::string_view encoded_name;
      std::size_t byte_count;
      std::size_t limit;
      GraphicsInputMedium medium;
    };

  }
}

// Interface: graphics/kitty_file_control.cppm
export {
  namespace telar::runtime {

    struct KittyFileRange {
      std::uint64_t offset = 0;
      ds::Option<std::uint64_t> size;
      bool temporary = false;

      static ds::Option<KittyFileRange> parse(std::string_view control) noexcept;
    };

  }
}

// Interface: graphics/file_input.cppm
export {
  namespace telar::runtime {

    // What GraphicsFileInput writes to: the bytes it passes through and the chunks it reads from
    // files. One indirect call per run of bytes or chunk.
    class MediaInputSink {
    public:
      virtual void ingest(std::span<const std::uint8_t> bytes) = 0;
      virtual void ingestEncodedChunk(std::span<const std::uint8_t> bytes) = 0;

    protected:
      MediaInputSink() = default;
      MediaInputSink(const MediaInputSink&) = default;
      MediaInputSink& operator=(const MediaInputSink&) = default;
      MediaInputSink(MediaInputSink&&) = default;
      MediaInputSink& operator=(MediaInputSink&&) = default;
      ~MediaInputSink() = default;
    };

    class GraphicsFileInput {
    public:
      static void feed(std::span<const std::uint8_t> bytes, std::size_t storage_limit, MediaInputSink& sink);

      // The native control parser owns this complete, non-query APC. Its
      // terminator is separate, so inspect the frame without copying its payload.
      static void frame(std::span<const std::uint8_t> bytes, std::string_view ending, std::size_t storage_limit, MediaInputSink& sink);

    private:
      struct Command {
        std::size_t start;
        std::string_view control;
        std::string_view path;
      };

      static tbc::val_a<ds::Option<Command>> nextCommand(tbc::val_a<std::string_view> text, std::size_t& search_from) noexcept;

      struct Transmission {
        std::string_view control;
        std::string_view path;
        KittyFileRange range;
        std::size_t limit;
      };

      static bool forward(const Transmission& request, MediaInputSink& sink);
      // Forwards a frame that transmits a file; false leaves the frame to pass through.
      static bool forwardFrame(std::span<const std::uint8_t> bytes, std::size_t storage_limit, MediaInputSink& sink);
      // Reads a batch, or its first chunk when the whole batch cannot be read; false when neither can.
      static bool readBatch(const GraphicsChildFile& file, std::span<std::uint8_t>& batch, std::uint64_t offset) noexcept;

      static tbc::val_a<std::span<const std::uint8_t>> encodeChunk(tbc::val_a<std::span<char>> chunk, std::string_view control, std::span<const std::uint8_t> raw, bool more);

      static constexpr std::string_view introducer = "\x1b_G";
      static constexpr std::string_view terminator = "\x1b\\";
      static constexpr std::size_t control_capacity = 512;
      static constexpr std::size_t raw_chunk_bytes = 3072;
      static constexpr std::size_t chunks_per_read = 16;
      static constexpr std::size_t encoded_chunk_bytes = 4096;
      static constexpr std::size_t chunk_capacity = introducer.size() + control_capacity + 9 + encoded_chunk_bytes + terminator.size();
    };

  }
}

// Interface: graphics/image_allocation.cppm
export {
  namespace telar::runtime {

    class ImageAllocation {
    public:
      explicit ImageAllocation(MediaAllocator<ConcurrentMemory>& memory, std::size_t byte_count) noexcept;

      ~ImageAllocation();

      void reset() noexcept;

      ImageAllocation(const ImageAllocation&) = delete;
      ImageAllocation& operator=(const ImageAllocation&) = delete;
      ImageAllocation(ImageAllocation&&) = delete;
      ImageAllocation& operator=(ImageAllocation&&) = delete;

      explicit operator bool() const noexcept;

      bool adopt(MappedRegion& mapping) noexcept;

      [[nodiscard]] std::span<const std::uint8_t> placeholder() const noexcept;

      void release() noexcept;

    private:
      static constexpr std::size_t placeholder_bytes = 1;
      MediaAllocator<ConcurrentMemory>& memory_;
      std::uint8_t* placeholder_ = nullptr;
      std::size_t reserved_bytes_ = 0;
    };

  }
}

// Interface: graphics/media_batch.cppm
export {
  namespace telar::runtime {

    class MediaBatch { // NOLINT(cppcoreguidelines-pro-type-member-init): append writes the bytes an event covers before it is read, so zeroing 64 KiB per batch is work no read needs
    public:
      static constexpr std::size_t byte_capacity = std::size_t{64} * 1024;
      static constexpr std::size_t event_capacity = 64;

      struct Output {
        std::size_t offset;
        std::size_t length;
      };

      using Event = std::variant<Output, TerminalSize>;

      bool append(std::span<const Byte> bytes) noexcept;

      bool resize(TerminalSize size) noexcept;

      void clear() noexcept;

      [[nodiscard]] std::span<const Event> events() const noexcept;

      [[nodiscard]] std::span<const Byte> bytes(Output output) const noexcept;

      [[nodiscard]] std::size_t byteCount() const noexcept;

      [[nodiscard]] bool hasReadCapacity(std::size_t bytes) const noexcept;

      // The terminal resets before it reads this batch.
      constexpr void requestReset() noexcept {
        reset_before_ = true;
      }

      [[nodiscard]] constexpr bool resetBefore() const noexcept {
        return reset_before_;
      }

      // The batch holds Kitty graphics.
      constexpr void noteKitty(bool kitty) noexcept {
        kitty_ = kitty_ || kitty;
      }

      [[nodiscard]] constexpr bool kitty() const noexcept {
        return kitty_;
      }

    private:
      ds::Array<Byte, byte_capacity> bytes_;
      ds::Array<Event, event_capacity> events_;
      std::size_t byte_count_ = 0;
      std::size_t event_count_ = 0;
      bool reset_before_ = false;
      bool kitty_ = false;
    };

  }
}
