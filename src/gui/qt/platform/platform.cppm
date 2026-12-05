module;
#include "platform/text_input.hpp"
#include "platform/window.hpp"

#ifdef __linux__
struct wl_display;
#endif

export module telar.gui.qt.platform;

import std;
import telar.base.ds;
import telar.gui.foundation.core;
import telar.gui.platform;
#ifdef __linux__
import telar.platform.primitives;
#endif
import telar.tbc;

#ifdef __linux__
namespace telar::gui::platform {

  class WaylandClipboardImageMonitor {
  public:
    WaylandClipboardImageMonitor(ApplicationAllocator& memory, ::wl_display* display);
    ~WaylandClipboardImageMonitor();
    WaylandClipboardImageMonitor(const WaylandClipboardImageMonitor&) = delete;
    WaylandClipboardImageMonitor& operator=(const WaylandClipboardImageMonitor&) = delete;
    WaylandClipboardImageMonitor(WaylandClipboardImageMonitor&&) = delete;
    WaylandClipboardImageMonitor& operator=(WaylandClipboardImageMonitor&&) = delete;

    [[nodiscard]] bool available() const noexcept;
    [[nodiscard]] runtime::FileDescriptor capture();
    [[nodiscard]] bool acceptsLocalSelection(std::uint32_t seat_global) const noexcept;

  private:
    struct Native;
    ds::Box<Native, ApplicationAllocator> native_;
  };

  class XcbClipboardImageMonitor {
  public:
    explicit XcbClipboardImageMonitor(ApplicationAllocator& memory);
    ~XcbClipboardImageMonitor();
    XcbClipboardImageMonitor(const XcbClipboardImageMonitor&) = delete;
    XcbClipboardImageMonitor& operator=(const XcbClipboardImageMonitor&) = delete;
    XcbClipboardImageMonitor(XcbClipboardImageMonitor&&) = delete;
    XcbClipboardImageMonitor& operator=(XcbClipboardImageMonitor&&) = delete;

    void cancel() noexcept;

    [[nodiscard]] ClipboardImageSource capture();

  private:
    struct Native;
    ApplicationAllocator& memory_;
    ds::Box<Native, ApplicationAllocator> native_;
  };

}
#endif

export namespace telar::gui::platform {
  using ::telar::gui::platform::configureGraphics;
  using ::telar::gui::platform::configureKeyRepeat;
  using ::telar::gui::platform::configureWindow;
  using ::telar::gui::platform::defaultTitlebar;
  using ::telar::gui::platform::deliverPendingWindowUpdate;
  using ::telar::gui::platform::isCompositionCancellation;
  using ::telar::gui::platform::layoutTakesOptionForAlt;
  using ::telar::gui::platform::native_composition_events;
  using ::telar::gui::platform::supportsImmediateWindowUpdates;
  using ::telar::gui::platform::usesCommandKey;
  using ::telar::gui::platform::WindowAppearance;
  using ::telar::gui::platform::windowControls;

  class ClipboardImageMonitor {
  public:
#ifdef __linux__
    explicit ClipboardImageMonitor(ApplicationAllocator& memory);
    ~ClipboardImageMonitor();
#else
    explicit ClipboardImageMonitor(ApplicationAllocator& memory) noexcept;
    ~ClipboardImageMonitor() = default;
#endif
    void cancel() noexcept;
    [[tbc::unchecked("called on the GUI thread, which owns the clipboard")]] [[nodiscard]] ClipboardImageSource snapshot();
    ClipboardImageMonitor(const ClipboardImageMonitor&) = delete;
    ClipboardImageMonitor& operator=(const ClipboardImageMonitor&) = delete;
    ClipboardImageMonitor(ClipboardImageMonitor&&) = delete;
    ClipboardImageMonitor& operator=(ClipboardImageMonitor&&) = delete;

  private:
    ApplicationAllocator& memory_;
#ifdef __linux__
    WaylandClipboardImageMonitor native_;
    ds::Option<XcbClipboardImageMonitor> xcb_;
#endif
  };

  // A row dragged out of the window, as the program it is let go on is given it.
  struct DraggedOut {
    // What a program that reads text is given: its path, after its machine when that is another.
    std::string_view text;
    // A file or a directory of the machine the window runs on: its path. Empty for one that is
    // elsewhere.
    std::string_view path;
    // A file or a directory of another machine the system is promised, under this name: it asks
    // for it once the row is let go. Empty for a row that promises none.
    std::string_view promised;
    // What names the promise to whoever writes what it promised.
    std::uint32_t row = 0;
    // Whether what is promised is a directory, which is written as one with what it holds.
    bool directory = false;
  };

  // A file or a directory the system asked for, of a row that promised it: where it wants it,
  // under which name, and the ticket that tells it how writing it ended.
  struct PromisedFile {
    std::uint32_t row = 0;
    std::uint64_t ticket = 0;
    std::string_view directory;
    std::string_view name;
  };

  // The system asked for a promised file. It is called on the thread of the window, and the
  // system then waits until `FileDrag::end` is given the file's ticket.
  using PromiseAsked = ds::Function<void(const PromisedFile& file)>;

#ifdef __APPLE__
  inline constexpr bool file_promises = true;

  // The rows a window gave to the system's drag, with the files they promise: the system asks
  // for a promised file after the drag ended, and is answered for as long as this lives. When
  // it goes, the system is told that the files it still waits for did not arrive.
  class FileDrag {
  public:
    FileDrag();
    ~FileDrag();
    FileDrag(const FileDrag&) = delete;
    FileDrag& operator=(const FileDrag&) = delete;
    FileDrag(FileDrag&&) = delete;
    FileDrag& operator=(FileDrag&&) = delete;

    // Gives the rows to the system's drag, from `window`, where the pointer holds them, in
    // place of the ones it was given before: a promise of those is asked for no more. What the
    // rows are on the pasteboard is made whether a drag begins or not. False when none does: no
    // button is held, or the window is not AppKit's.
    bool give(const QWindow& window, std::span<const DraggedOut> rows, tbc::val_a<PromiseAsked> asked);

    // Tells the system the promised file of `ticket` is whole, or with `failure` why it is not
    // there. A ticket that was told of already, or that no file has, tells nothing.
    void end(std::uint64_t ticket, std::string_view failure);

    // What it holds of AppKit's writers array, which tests inspect through an Objective-C bridge.
    [[nodiscard]] const void* nativeWriters() const noexcept;

  private:
    struct Native;
    // It keeps who the system's requests are given to, which it was given with the rows.
    tbc::val_a<std::unique_ptr<Native>> native_;
  };
#else
  inline constexpr bool file_promises = false;

  // Nothing promises a file here: no row is given to a drag of the system's.
  class FileDrag {
  public:
    [[nodiscard]] static bool give(const QWindow& window, std::span<const DraggedOut> rows, const PromiseAsked& asked) noexcept;

    static void end(std::uint64_t ticket, std::string_view failure) noexcept;
  };
#endif

  struct NativeScrollInput {
    ScrollSample sample;
    double x = 0;
    double y = 0;
    bool valid = false;
  };

#ifdef __APPLE__
  inline constexpr bool native_scroll_events = true;
  [[nodiscard]] ds::Option<NativeScrollInput> nativeScrollInput(std::string_view event_type, const void* message, const QWindow& window) noexcept;
#else
  inline constexpr bool native_scroll_events = false;

  [[nodiscard]] ds::Option<NativeScrollInput> nativeScrollInput(std::string_view event_type, const void* message, const QWindow& window) noexcept;
#endif

}
