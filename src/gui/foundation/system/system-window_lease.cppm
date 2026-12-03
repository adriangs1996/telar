export module telar.gui.foundation.system:window_lease;

import std;
import telar.sys.posix;
import telar.platform.primitives;
import telar.base.ds;

export {
  namespace telar::gui::inline foundation::inline system {

    class WindowLease {
    public:
      static constexpr unsigned maximum_windows = 64;

      explicit WindowLease(std::string_view endpoint);
      ~WindowLease() = default;
      WindowLease(const WindowLease&) = delete;
      WindowLease& operator=(const WindowLease&) = delete;
      WindowLease(WindowLease&&) = delete;
      WindowLease& operator=(WindowLease&&) = delete;

      [[nodiscard]] unsigned slot() const noexcept;
      [[nodiscard]] std::string_view endpoint() const noexcept;

    private:
      ds::Array<char, PATH_MAX> canonical_endpoint_{};
      std::size_t endpoint_length_ = 0;
      unsigned slot_ = 0;
      runtime::FileDescriptor descriptor_;
    };

  }
}
