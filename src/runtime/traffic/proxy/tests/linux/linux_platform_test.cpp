#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#if (defined(__APPLE__))
#include <cerrno>
#endif
#if (defined(__APPLE__))
#include <CoreFoundation/CoreFoundation.h>
#endif
#if (defined(__APPLE__))
#include <Security/Security.h>
#endif
#if (!(defined(__APPLE__)))
#include <cstdlib>
#endif
#if (!(defined(__APPLE__)))
#include <openssl/err.h>
#endif
#if (!(defined(__APPLE__)))
#include <openssl/pem.h>
#endif
#if (!(defined(__APPLE__)))
#include <openssl/x509.h>
#endif
#include <arpa/inet.h>
#include <cstddef>
#include <netinet/in.h>
#include <sys/socket.h>
#if (defined(__APPLE__))
#include <libproc.h>
#endif
#if (!(defined(__APPLE__)))
#include <dirent.h>
#endif
#include <cstdlib>
#include <ctime>
#include <limits.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <sys/prctl.h>

import std;
import telar.platform.primitives;
import telar.testing;
import telar.runtime.host.proc_file;
import telar.runtime.host.process_probe;
import telar.runtime.traffic.proxy.runtime.system_certificates;
import telar.runtime.traffic.redirect.socket_owners;
import telar.platform.fs;
import telar.tls;
import telar.config.runtime;
import telar.platform.net;
import telar.runtime.traffic.redirect.ingress;
import telar.runtime.traffic.redirect.pf_rules;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  namespace {

    void processIdentity() {
      ProcessInspector inspector;
      const auto identity = inspector.identity(::getpid());
      check(identity && identity->parent == ::getppid() && identity->process_group == ::getpgrp());
      check(inspector.directory(::getpid()).view().starts_with('/'));
      ProcessInspector foreign{builtinManifests(), static_cast<uid_t>(::geteuid() + 1)};
      check(!foreign.identity(::getpid()));

      int descriptors[2];
      check(::socketpair(AF_UNIX, SOCK_STREAM, 0, descriptors) == 0);
      const FileDescriptor first{descriptors[0]};
      const FileDescriptor second{descriptors[1]};
      check(inspector.peer(first.get()) == identity);
      const auto original_name = inspector.name(::getpid());
      constexpr std::string_view unusual_name = "a ) b ( c";
      check(::prctl(PR_SET_NAME, unusual_name.data()) == 0);
      check(inspector.name(::getpid()).view() == unusual_name);
      check(inspector.identity(::getpid()) == identity);
      ds::Array<char, 16> restored_name{};
      std::ranges::copy(original_name.view(), restored_name.viewMut().begin());
      check(::prctl(PR_SET_NAME, restored_name.data()) == 0);
      check(!ProcStat::parse("1 (broken)"));
    }

    redirect::Target socketEndpoint(int descriptor, bool peer) {
      sockaddr_storage address{};
      socklen_t length = sizeof(address);
      check((peer ? ::getpeername(descriptor, reinterpret_cast<sockaddr*>(&address), &length) : ::getsockname(descriptor, reinterpret_cast<sockaddr*>(&address), &length)) == 0);
      redirect::Target target;
      [[tbc::unsafe("address is a sockaddr_storage of this frame, whose start a sockaddr may alias, and the call above wrote an IP address of length bytes, within its size, into it")]] {
        target.endpoint = *NetworkAddress::copy(reinterpret_cast<const sockaddr*>(&address), length);
      }
      ds::Array<char, INET6_ADDRSTRLEN> host{};
      if (address.ss_family == AF_INET) {
        const auto& v4 = reinterpret_cast<const sockaddr_in&>(address);
        check(::inet_ntop(AF_INET, &v4.sin_addr, host.dataMut(), host.size()) != nullptr);
        target.port = ntohs(v4.sin_port);
      } else {
        const auto& v6 = reinterpret_cast<const sockaddr_in6&>(address);
        check(::inet_ntop(AF_INET6, &v6.sin6_addr, host.dataMut(), host.size()) != nullptr);
        target.port = ntohs(v6.sin6_port);
      }
      target.endpoint.setPort(target.port);
      target.host.assign(host.data());
      return target;
    }

    void socketOwnership(int family) {
      FileDescriptor listener{::socket(family, SOCK_STREAM | SOCK_CLOEXEC, 0)};
      check(static_cast<bool>(listener));
      auto destination = redirect::Target::parse(family == AF_INET ? "127.0.0.1:1" : "[::1]:1");
      destination.endpoint.setPort(0);
      check(::bind(listener.get(), destination.endpoint.address(), destination.endpoint.length) == 0);
      check(::listen(listener.get(), 1) == 0);
      destination = socketEndpoint(listener.get(), false);

      FileDescriptor client{::socket(family, SOCK_STREAM | SOCK_CLOEXEC, 0)};
      check(static_cast<bool>(client));
      check(::connect(client.get(), destination.endpoint.address(), destination.endpoint.length) == 0);
      const FileDescriptor accepted{::accept4(listener.get(), nullptr, nullptr, SOCK_CLOEXEC)};
      check(static_cast<bool>(accepted));
      const redirect::FlowKey flow{socketEndpoint(client.get(), false), socketEndpoint(client.get(), true)};
      const auto identity = ProcessInspector{}.identity(::getpid());
      check(identity.hasValue());
      const ds::Array selected{*identity};
      redirect::SocketOwners owners{::geteuid(), selected};
      const auto owner = owners.find(flow);
      check(owner.complete && owner.process == identity);

      bool found_account = false;
      redirect::visitLinuxTcpSockets([&](const redirect::LinuxTcpSocket& socket) {
        if (socket.matches(flow.source, flow.destination)) {
          check(socket.user == ::geteuid() && socket.inode != 0);
          found_account = true;
        }
        return true;
      });
      check(found_account);
    }

    void systemCertificates() {
      std::size_t count = 0;
      SystemCertificates::read([&](std::span<const std::uint8_t> certificate) {
        const auto* encoded = certificate.data();
        const std::unique_ptr<X509, decltype(&X509_free)> parsed{d2i_X509(nullptr, &encoded, certificate.size()), &X509_free};
        check(static_cast<bool>(parsed) && encoded == certificate.data() + certificate.size());
        ++count;
      });
      check(count > 0);
    }

    void restrictedSystemCertificates() {
      TemporaryDirectory directory{"/tmp/telar-system-trust-XXXXXX"};
      const auto path = std::string{directory.path()} + "/roots.pem";
      auto allowed = CertificatePair::authority("Allowed TLS root", CertificatePair::private_lifetime);
      auto rejected = CertificatePair::authority("Rejected TLS root", CertificatePair::private_lifetime);
      auto other_purpose = CertificatePair::authority("Client-only root", CertificatePair::private_lifetime);
      check(X509_add1_reject_object(rejected.certificate.get(), OBJ_nid2obj(NID_server_auth)) == 1);
      check(X509_add1_trust_object(other_purpose.certificate.get(), OBJ_nid2obj(NID_client_auth)) == 1);
      {
        const TlsBuffer file{BIO_new_file(path.c_str(), "w")};
        check(file != nullptr);
        for (auto* certificate : {allowed.certificate.get(), rejected.certificate.get(), other_purpose.certificate.get()}) {
          check(PEM_write_bio_X509_AUX(file.get(), certificate) == 1);
        }
      }

      const auto* variable = X509_get_default_cert_file_env();
      const auto* previous = std::getenv(variable);
      const auto saved = previous ? ds::Option{std::string{previous}} : ds::none;
      check(::setenv(variable, path.c_str(), 1) == 0);
      std::size_t count = 0;
      SystemCertificates::read([&](std::span<const std::uint8_t> certificate) {
        const auto* bytes = certificate.data();
        const TlsCertificate decoded{d2i_X509(nullptr, &bytes, certificate.size())};
        check(decoded != nullptr && X509_cmp(decoded.get(), allowed.certificate.get()) == 0);
        ++count;
      });
      check(count == 1);
      if (saved) {
        check(::setenv(variable, saved->c_str(), 1) == 0);
      } else {
        check(::unsetenv(variable) == 0);
      }
    }

  }

  const telar::testing::Case case_process_identity{
      "linux_platform.process_identity",
      [] {
        processIdentity();
      },
  };
  const telar::testing::Case case_socket_ownership_a_f_i_n_e_t{
      "linux_platform.socket_ownership_a_f_i_n_e_t",
      [] {
        socketOwnership(AF_INET);
      },
  };
  const telar::testing::Case case_socket_ownership_a_f_i_n_e_t6{
      "linux_platform.socket_ownership_a_f_i_n_e_t6",
      [] {
        socketOwnership(AF_INET6);
      },
  };
  const telar::testing::Case case_system_certificates{
      "linux_platform.system_certificates",
      [] {
        systemCertificates();
      },
  };
  const telar::testing::Case case_restricted_system_certificates{
      "linux_platform.restricted_system_certificates",
      [] {
        restrictedSystemCertificates();
      },
  };

}
