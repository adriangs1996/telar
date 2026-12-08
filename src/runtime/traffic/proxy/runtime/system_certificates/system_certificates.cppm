export module telar.runtime.traffic.proxy.runtime.system_certificates;

import std;
import telar.base.ds;

#ifdef __linux__
// Interface: platform/linux/system_certificates.cppm
export {
  namespace telar::runtime {

    class SystemCertificates {
      struct FreeEncoded {
        void operator()(unsigned char* bytes) const noexcept;
      };

      // telar links its own OpenSSL, whose default bundle path matches only some
      // distributions. These are the bundles Go's crypto/x509 looks for, in order.
      static constexpr ds::Array bundles{
          "/etc/ssl/certs/ca-certificates.crt",                // Debian, Ubuntu, Gentoo and others
          "/etc/pki/tls/certs/ca-bundle.crt",                  // Fedora, RHEL 6
          "/etc/ssl/ca-bundle.pem",                            // openSUSE
          "/etc/pki/tls/cacert.pem",                           // OpenELEC
          "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", // CentOS, RHEL 7
          "/etc/ssl/cert.pem",                                 // Alpine
      };

      static const char* bundle() noexcept;

      // Reads the bundle and hands each certificate to `consume`, which calls the caller's consumer at `target`.
      static void readBundle(void* target, void (*consume)(void*, std::span<const std::uint8_t>));

    public:
      // Stays generic over the caller's consumer, which the reader calls through a function pointer.
      template <typename Consumer>
      [[tbc::generic]] inline static void read(Consumer consume) {
        readBundle(std::addressof(consume), [](void* target, std::span<const std::uint8_t> bytes) {
          [[tbc::unsafe("readBundle hands this function only the target read passed it, the address of a live Consumer")]] {
            (*static_cast<Consumer*>(target))(bytes);
          }
        });
      }
    };

  }
}

#endif

#ifdef __APPLE__
// Interface: platform/macos/system_certificates.cppm
export {
  namespace telar::runtime {

    class SystemCertificates {
    public:
      // Stays generic over the caller's consumer, which the reader calls through a function pointer.
      // Takes the consumer itself, as the lambdas callers pass build it in place.
      template <typename Consumer>
      [[tbc::generic]] inline static void read(Consumer consume) {
        const auto sink = [](void* target, std::span<const std::uint8_t> bytes) {
          [[tbc::unsafe("readKeychain hands this function only the target read passed it, the address of a live Consumer")]] {
            (*static_cast<Consumer*>(target))(bytes);
          }
        };

        for (const auto* const path : keychains) {
          [[tbc::unsafe("path is one of keychains' string literals")]] {
            readKeychain(path, std::addressof(consume), sink);
          }
        }
      }

    private:
      // Reads one keychain and hands each certificate to `consume`, which calls the caller's consumer at `target`.
      [[tbc::unchecked("path is a NUL-terminated string")]] static void readKeychain(const char* path, void* target, void (*consume)(void*, std::span<const std::uint8_t>));

      static constexpr ds::Array<const char*, 2> keychains{
          "/System/Library/Keychains/SystemRootCertificates.keychain",
          "/Library/Keychains/System.keychain",
      };
    };

  }
}

#endif

// Interface: platform/system_certificates.cppm
export {
#ifdef __APPLE__
#else
#endif
}
