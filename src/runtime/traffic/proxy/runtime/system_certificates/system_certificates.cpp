module telar.runtime.traffic.proxy.runtime.system_certificates;

import telar.tbc;
import telar.sys.posix;
import telar.tls;
import telar.platform.error;
#ifdef __APPLE__
import telar.runtime.host.frameworks;
#endif

#ifdef __linux__
namespace telar::runtime {

  [[tbc::unsafe("bytes is the buffer i2d_X509 allocated, which its unique_ptr frees once, and only when not null")]] void SystemCertificates::FreeEncoded::operator()(unsigned char* bytes) const noexcept {
    OPENSSL_free(bytes);
  }

  const char* SystemCertificates::bundle() noexcept {
    [[tbc::unsafe("X509_get_default_cert_file_env returns a constant C string, and getenv returns null or a NUL-terminated value whose first byte is read only when not null")]] {
      const auto* path = std::getenv(X509_get_default_cert_file_env());
      if (path != nullptr && path[0] != '\0') {
        return path;
      }
    }

    for (const auto* candidate : bundles) {
      [[tbc::unsafe("candidate is one of bundles' string literals")]] const bool readable = ::access(candidate, R_OK) == 0;
      if (readable) {
        return candidate;
      }
    }

    return bundles.back();
  }

  void SystemCertificates::readBundle(void* target, void (*consume)(void*, std::span<const std::uint8_t>)) {
    if (consume == nullptr) {
      return;
    }

    const auto* path = bundle();
    [[tbc::unsafe("bundle returns a NUL-terminated path, and file owns the BIO BIO_new_file returns, which BIO_free frees once")]] const std::unique_ptr<BIO, decltype(&BIO_free)> file{BIO_new_file(path, "r"), &BIO_free};
    if (!file) {
      throw SystemError{"Open system certificate bundle", EACCES};
    }

    std::size_t count = 0;

    for (;;) {
      [[tbc::unsafe("file is the live BIO it owns, and certificate owns the X509 PEM_read_bio_X509_AUX returns, which X509_free frees once")]] const std::unique_ptr<X509, decltype(&X509_free)> certificate{PEM_read_bio_X509_AUX(file.get(), nullptr, nullptr, nullptr), &X509_free};
      if (!certificate) {
        [[tbc::unsafe("file is the live BIO it owns")]] const bool ended = BIO_eof(file.get()) != 0;
        if (!ended || count == 0) {
          throw SystemError{"Read system certificate bundle", EINVAL};
        }

        [[tbc::unsafe("ERR_clear_error takes no argument and clears this thread's error queue")]] {
          ERR_clear_error();
        }

        return;
      }

      ++count;
      [[tbc::unsafe("certificate is the live X509 it owns")]] const bool rejected = X509_check_trust(certificate.get(), X509_TRUST_SSL_SERVER, 0) == X509_TRUST_REJECTED;
      if (rejected) {
        continue;
      }

      unsigned char* encoded = nullptr;
      [[tbc::unsafe("certificate is the live X509 it owns, and i2d_X509 allocates encoded, length bytes, which bytes frees")]] const auto length = i2d_X509(certificate.get(), &encoded);
      const std::unique_ptr<unsigned char, FreeEncoded> bytes{encoded};
      if (length <= 0 || encoded == nullptr) {
        throw SystemError{"Encode system certificate", EINVAL};
      }

      [[tbc::unsafe("i2d_X509 wrote length bytes at encoded, which bytes owns past consume")]] const std::span<const std::uint8_t> der{bytes.get(), static_cast<std::size_t>(length)};

      consume(target, der);
    }
  }

}

#endif

#ifdef __APPLE__
namespace telar::runtime {
  namespace {
    using Resource = std::unique_ptr<const void, decltype(&CFRelease)>;
  }

  void SystemCertificates::readKeychain(const char* path, void* target, void (*consume)(void*, std::span<const std::uint8_t>)) {
    if (consume == nullptr) {
      return;
    }

    SecKeychainRef opened = nullptr;
    // SecKeychain is deprecated with no successor that opens a given keychain file; the
    // trust-settings API that replaces it reads which roots are trusted, not what a keychain holds.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [[tbc::unsafe("readKeychain's precondition: path is terminated; SecKeychainOpen writes opened, a reference the caller must CFRelease")]] const auto opening = SecKeychainOpen(path, &opened);
#pragma clang diagnostic pop
    if (opening != errSecSuccess) {
      throw SystemError{"Open system certificate keychain", EACCES};
    }

    [[tbc::unsafe("keychain owns the reference SecKeychainOpen returned, and CFRelease, its deleter, drops it once")]] const Resource keychain{opened, &CFRelease};
    // CFArrayCreate takes its values through a mutable pointer, though it only reads them.
    ds::Array<const void*, 1> search_items{opened};
    [[tbc::unsafe("CFArrayCreate reads search_items.size() values, retained by kCFTypeArrayCallBacks, and follows the Create rule: search owns the array, which CFRelease drops once")]] const Resource search{CFArrayCreate(kCFAllocatorDefault, search_items.dataMut(), static_cast<CFIndex>(search_items.size()), &kCFTypeArrayCallBacks), &CFRelease};
    if (!search) {
      throw std::bad_alloc{};
    }

    constexpr std::size_t query_fields = 5;
    ds::Array<const void*, query_fields> keys{kSecClass, kSecMatchSearchList, kSecMatchLimit, kSecReturnRef, kSecUseAuthenticationUI};
    ds::Array<const void*, query_fields> values{kSecClassCertificate, search.get(), kSecMatchLimitAll, kCFBooleanTrue, kSecUseAuthenticationUISkip};
    [[tbc::unsafe("CFDictionaryCreate reads keys.size() keys and as many values, both arrays of that size, retained by the CF type callbacks, and follows the Create rule: query owns the dictionary, which CFRelease drops once")]] const Resource query{CFDictionaryCreate(kCFAllocatorDefault, keys.dataMut(), values.dataMut(), static_cast<CFIndex>(keys.size()), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks), &CFRelease};
    if (!query) {
      throw std::bad_alloc{};
    }

    CFTypeRef matched = nullptr;
    [[tbc::unsafe("query owns the CFDictionary CFDictionaryCreate returned, and SecItemCopyMatching writes matched, a reference the caller owns by the Copy rule")]] const auto status = SecItemCopyMatching(static_cast<CFDictionaryRef>(query.get()), &matched);
    [[tbc::unsafe("result owns the reference SecItemCopyMatching returned, null or not, and CFRelease, its deleter, drops it once")]] const Resource result{matched, &CFRelease};

    if (status == errSecItemNotFound) {
      return;
    }

    [[tbc::unsafe("result is checked non-null first, and a live CF object has a type CFGetTypeID reads")]] const bool listed = status == errSecSuccess && result && CFGetTypeID(result.get()) == CFArrayGetTypeID();
    if (!listed) {
      throw SystemError{"Read system certificate keychain", EIO};
    }

    [[tbc::unsafe("result is a CFArray, checked above, which result owns until the function returns")]] const auto* const certificates = static_cast<CFArrayRef>(result.get());
    [[tbc::unsafe("certificates is the live CFArray result owns")]] const auto count = CFArrayGetCount(certificates);

    for (CFIndex index = 0; index < count; ++index) {
      [[tbc::unsafe("index is below the array's count, and by the Get rule the item stays the array's, live while result is")]] const auto* const item = CFArrayGetValueAtIndex(certificates, index);
      [[tbc::unsafe("item is checked non-null first, and a live CF object has a type CFGetTypeID reads")]] const bool certificate_item = item != nullptr && CFGetTypeID(item) == SecCertificateGetTypeID();
      if (!certificate_item) {
        throw SystemError{"Invalid system certificate entry", EINVAL};
      }

      [[tbc::unsafe("item is a SecCertificate, checked above, and SecCertificateCopyData only reads it, so casting away its const is sound")]] auto* const certificate = static_cast<SecCertificateRef>(tbc::raw(const_cast<void*>(item))); // NOLINT(cppcoreguidelines-pro-type-const-cast): CFArray hands its objects out as const void*, and Security takes a certificate as a mutable reference
      [[tbc::unsafe("SecCertificateCopyData follows the Copy rule: encoded owns the CFData it returns, which CFRelease drops once")]] const Resource encoded{SecCertificateCopyData(certificate), &CFRelease};
      if (!encoded) {
        throw std::bad_alloc{};
      }

      [[tbc::unsafe("SecCertificateCopyData returns a CFData, which encoded owns")]] const auto* const data = static_cast<CFDataRef>(encoded.get());
      // CFData hands its bytes over as a pointer and a length.
#pragma clang unsafe_buffer_usage begin
      [[tbc::unsafe("CFDataGetBytePtr points at CFDataGetLength bytes, which live as long as data, owned by encoded past consume")]] const std::span<const std::uint8_t> bytes{CFDataGetBytePtr(data), static_cast<std::size_t>(CFDataGetLength(data))};
#pragma clang unsafe_buffer_usage end

      consume(target, bytes);
    }
  }

}

#endif
