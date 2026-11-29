export module telar.platform.thread;

import std;

import telar.platform.error;

// Interface: telar_platform/start_thread.cppm
export {
  namespace telar::runtime {

    // A thread running `body`, whose failure to start is the SystemError every other system call
    // reports. Its owner joins it before anything the body touches goes away. It stays in the
    // interface because it is a template over the caller's body.
    template <typename Body>
    [[tbc::generic]] inline std::jthread startThread(const char* operation, Body&& body) {
      try {
        return std::jthread{std::forward<Body>(body)};
      } catch (const std::system_error& error) {
        throw SystemError{operation, error.code().value()};
      }
    }

  }
}

// Interface: telar_platform/thread_identity.cppm
export {
  namespace telar::runtime {

    std::uint64_t currentThreadId() noexcept;

  }
}

// Interface: telar_platform/thread_name.cppm
export {
  namespace telar::runtime {

    // A thread's name: a constant text, which the compiler reads up to its NUL, so one that has
    // none does not compile.
    class ThreadName {
    public:
      consteval ThreadName(const char* text) // NOLINT(cppcoreguidelines-explicit-constructor,misc-explicit-constructor,google-explicit-constructor,hicpp-explicit-conversions): a literal converts to it
          : text_(text) {
        static_cast<void>(std::string_view{text});
      }

      [[nodiscard]] constexpr const char* text() const noexcept {
        return text_;
      }

    private:
      const char* text_;
    };

    void setThreadName(ThreadName name) noexcept;

  }
}
