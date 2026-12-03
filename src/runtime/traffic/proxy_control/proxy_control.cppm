export module telar.runtime.traffic.proxy_control;

import std;

import telar.runtime.traffic.redirect.ingress;
import telar.tls;
import telar.vocabulary;
import telar.base.ds;

export {
  namespace telar::runtime::traffic::control {

    // A proxy's authority: whether it signs, whether the system trusts it, its fingerprints and,
    // when asked, its certificate.
    struct AuthorityStatus {
      // The hexadecimal digits of a SHA-1 and of a SHA-256 digest.
      static constexpr std::size_t sha1_digits = 40;
      static constexpr std::size_t sha256_digits = 64;

      bool active = false;
      bool accepting = false;
      proxy_trust::Status trust = proxy_trust::Status::absent;
      ds::Array<char, sha1_digits> fingerprint_sha1{};
      ds::Array<char, sha256_digits> fingerprint_sha256{};
      ds::Array<Byte, PemDocument::maximum_bytes> certificate{};
      std::size_t certificate_bytes = 0;
    };

    // What the backend asks of the proxy, from the control service's worker while the runtime's
    // thread runs the proxy, as a Rust `trait ProxyControl: Send + Sync` would be asked through a
    // `&dyn ProxyControl`.
    //
    // Send and Sync, as Rust's `unsafe impl` would say: an implementation promises that each method
    // here may run on any thread beside every other use of the object, and argues it where it
    // overrides them (ProxyRuntime). No check reads that promise.
    class [[tbc::shared]] [[tbc::send]] [[tbc::sync]] ProxyControl {
    public:
      virtual ~ProxyControl() = default;

      // The port the proxy listens on; none while it does not run.
      [[nodiscard]] virtual ds::Option<std::uint16_t> proxyPort() const noexcept = 0;
      [[nodiscard]] virtual redirect::MonitorState redirectStatus() const noexcept = 0;
      virtual void stopRedirect() noexcept = 0;
      [[nodiscard]] virtual AuthorityStatus authorityStatus(bool include_certificate) const = 0;
      virtual void manageAuthority(proxy_trust::Action action, proxy_trust::TrustCommandRunner& executor) = 0;

    protected:
      ProxyControl() = default;
      ProxyControl(const ProxyControl&) = default;
      ProxyControl(ProxyControl&&) = default;
      ProxyControl& operator=(const ProxyControl&) = default;
      ProxyControl& operator=(ProxyControl&&) = default;
    };

  }
}
