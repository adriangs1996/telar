module;
#include "telar_platform/trace_macro.hpp"

#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

module telar.tls;

import std;
import telar.sys.posix;
import telar.tbc;
import telar.sys.process;
import telar.sys.socket;
import telar.base.memory.sensitive;
import telar.base.text.utf8;
import telar.platform.error;
import telar.platform.fs;
import telar.platform.process;
import telar.base.ds;
import telar.base.text.json;

namespace telar::runtime {
  namespace {

    [[tbc::unsafe("ERR_get_error takes no argument and pops the earliest code of this thread's error queue, 0 when it is empty")]] unsigned long takeTlsError() noexcept {
      return ERR_get_error();
    }

  }

  TlsError::TlsError(const char* operation) noexcept
      : operation_(operation),
        code_(takeTlsError()) {}

  const char* TlsError::what() const noexcept {
    return operation_;
  }

  unsigned long TlsError::code() const noexcept {
    return code_;
  }

  void freeTlsObjects(stack_st_X509_OBJECT* objects) noexcept {
    // OpenSSL's stack macros call the type checks they mark unused.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wused-but-marked-unused"
    [[tbc::unsafe("freeTlsObjects' precondition: objects is null, which OPENSSL_sk_pop_free ignores, or the copy X509_STORE_get1_objects made, whose documented release is pop_free with X509_OBJECT_free, dropping the reference it holds on each object")]] {
      sk_X509_OBJECT_pop_free(objects, X509_OBJECT_free);
    }
#pragma clang diagnostic pop
  }

  void requireTls(bool succeeded, const char* operation) {
    if (!succeeded) {
      throw TlsError{operation};
    }
  }

  bool TlsHostname::numeric(std::string_view host) noexcept {
    if (host.empty() || host.size() >= INET6_ADDRSTRLEN || host.contains('\0')) {
      return false;
    }

    ds::Array<char, INET6_ADDRSTRLEN> text{};

    std::ranges::copy(host, text.viewMut().begin());
    in6_addr address{};

    [[tbc::unsafe("host is shorter than the zeroed text it is copied into, so a NUL ends text, and inet_pton writes at most an in6_addr, address's size, for AF_INET6 and an in_addr for AF_INET")]] {
      return ::inet_pton(AF_INET, text.data(), &address) == 1 || ::inet_pton(AF_INET6, text.data(), &address) == 1;
    }
  }

  bool TlsHostname::valid(std::string_view host) noexcept {
    return ProxyHostname::validTarget(host) || numeric(host);
  }

  PemDocument::PemDocument(EVP_PKEY* key) {
    requireTls(buffer_ != nullptr, "Allocate TLS key encoding");
    requireTls(key != nullptr, "Encode TLS private key");
    [[tbc::unsafe("key, a borrowed EVP_PKEY, and buffer_, the memory BIO, are checked non-null above, and with no cipher PEM_write_bio_PrivateKey reads no password")]] {
      requireTls(PEM_write_bio_PrivateKey(buffer_.get(), key, nullptr, nullptr, 0, nullptr, nullptr) == 1, "Encode TLS private key");
    }

    requireTls(bytes().size() <= maximum_bytes, "TLS private key exceeds its bound");
  }

  PemDocument::PemDocument(X509* certificate) {
    requireTls(buffer_ != nullptr, "Allocate TLS certificate encoding");
    requireTls(certificate != nullptr, "Encode TLS certificate");
    [[tbc::unsafe("certificate, a borrowed X509, and buffer_, the memory BIO, are checked non-null above")]] {
      requireTls(PEM_write_bio_X509(buffer_.get(), certificate) == 1, "Encode TLS certificate");
    }

    requireTls(bytes().size() <= maximum_bytes, "TLS certificate exceeds its bound");
  }

  std::span<const std::uint8_t> PemDocument::bytes() const noexcept {
    char* data = nullptr;
    [[tbc::unsafe("a constructed document's buffer_ is a live memory BIO, and BIO_get_mem_data's macro passes &data through BIO_ctrl's untyped argument, where BIO_CTRL_INFO stores the start of the BIO's bytes and returns their count")]] const auto length = BIO_get_mem_data(buffer_.get(), &data);

#pragma clang unsafe_buffer_usage begin
    [[tbc::unsafe("data holds length bytes of the BIO's memory, which lives and stays unchanged as long as the document the span borrows, and uint8_t may alias char")]] {
      return {reinterpret_cast<const std::uint8_t*>(data), length > 0 ? static_cast<std::size_t>(length) : 0}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): BIO_get_mem_data hands out the bytes as a char pointer and a length
    }
#pragma clang unsafe_buffer_usage end
  }

  void PemDocument::clearBuffer(BIO* buffer) noexcept {
    BUF_MEM* storage = nullptr;

    // buffer is the memory BIO buffer_'s unique_ptr owns and hands here once, non-null.
    [[tbc::unsafe("BIO_get_mem_ptr's macro passes &storage through BIO_ctrl's untyped argument, where a memory BIO stores its BUF_MEM; a BUF_MEM's data holds max bytes, its allocated size; and BIO_free then frees the BIO this deleter owns")]] {
      BIO_get_mem_ptr(buffer, &storage);
      if (storage != nullptr && storage->data != nullptr) {
#pragma clang unsafe_buffer_usage begin
        eraseSensitive(std::as_writable_bytes(std::span{storage->data, storage->max}));
#pragma clang unsafe_buffer_usage end
      }

      BIO_free(buffer);
    }
  }

  CertificatePair CertificatePair::authority(std::string_view name, std::chrono::seconds lifetime) {
    TELAR_TRACE("tls.generateAuthority");
    auto pair = create(name, lifetime);

    [[tbc::unsafe("create checked the pair's key and certificate non-null, X509_get_subject_name returns the name the certificate holds, which X509_set_issuer_name copies, and each extension value is a literal")]] {
      requireTls(X509_set_issuer_name(pair.certificate.get(), X509_get_subject_name(pair.certificate.get())) == 1, "Set authority issuer");
      extension(pair.certificate.get(), NID_basic_constraints, "critical,CA:TRUE");
      extension(pair.certificate.get(), NID_key_usage, "critical,keyCertSign,cRLSign");
      extension(pair.certificate.get(), NID_subject_key_identifier, "hash");
      sign(pair.certificate, pair.key.get());
    }

    return pair;
  }

  CertificatePair CertificatePair::selfSigned(std::string_view name, std::chrono::seconds lifetime) {
    auto pair = create(name, lifetime);

    [[tbc::unsafe("create checked the pair's key and certificate non-null, X509_get_subject_name returns the name the certificate holds, which X509_set_issuer_name copies, and each extension value is a literal")]] {
      requireTls(X509_set_issuer_name(pair.certificate.get(), X509_get_subject_name(pair.certificate.get())) == 1, "Set self-signed issuer");
      extension(pair.certificate.get(), NID_basic_constraints, "critical,CA:FALSE");
      extension(pair.certificate.get(), NID_key_usage, "critical,digitalSignature");
      sign(pair.certificate, pair.key.get());
    }

    return pair;
  }

  CertificatePair CertificatePair::mint(std::string_view hostname) const {
    TELAR_TRACE("tls.mintCertificate");
    requireTls(key != nullptr && certificate != nullptr, "TLS authority is incomplete");
    requireTls(TlsHostname::valid(hostname), "Invalid TLS certificate hostname");
    auto leaf = create(hostname, leaf_lifetime);

    [[tbc::unsafe("create checked the leaf's key and certificate non-null, and this pair's are checked above; X509_get_subject_name returns the name the issuer holds, which X509_set_issuer_name copies, and each extension value is a literal")]] {
      requireTls(X509_set_issuer_name(leaf.certificate.get(), X509_get_subject_name(certificate.get())) == 1, "Set leaf issuer");
      extension(leaf.certificate.get(), NID_basic_constraints, "critical,CA:FALSE");
      extension(leaf.certificate.get(), NID_key_usage, "critical,digitalSignature");
      extension(leaf.certificate.get(), NID_ext_key_usage, "serverAuth");
      // Older persisted authorities may lack a subject key identifier. In that
      // case the issuer name and serial still identify the correct signing CA.
      extension(leaf.certificate.get(), NID_authority_key_identifier, "keyid,issuer", certificate.get());
    }

    const std::string_view prefix = TlsHostname::numeric(hostname) ? "IP:" : "DNS:";
    ds::Array<char, 4 + ProxyHostname::maximum_bytes + 1> alternative{};

    std::ranges::copy(prefix, alternative.viewMut().begin());
    std::ranges::copy(hostname, alternative.viewMut().subspan(prefix.size()).begin());
    [[tbc::unsafe("a valid hostname holds at most ProxyHostname::maximum_bytes, so the prefix and it leave the zeroed alternative's last byte a NUL, and the key and certificates of leaf and this pair are checked non-null above")]] {
      extension(leaf.certificate.get(), NID_subject_alt_name, alternative.data());
      sign(leaf.certificate, key.get());
    }

    return leaf;
  }

  CertificatePair CertificatePair::parse(std::span<const std::uint8_t> key_pem, std::span<const std::uint8_t> certificate_pem) {
    requireTls(!key_pem.empty() && key_pem.size() <= PemDocument::maximum_bytes, "Invalid TLS key size");
    requireTls(!certificate_pem.empty() && certificate_pem.size() <= PemDocument::maximum_bytes, "Invalid TLS certificate size");
    [[tbc::unsafe("BIO_new_mem_buf reads key_pem.size() bytes, bounded above so an int holds them, in place: key_pem outlives key_input, which this call frees, and a read-only BIO never writes them")]] TlsBuffer key_input{BIO_new_mem_buf(key_pem.data(), static_cast<int>(key_pem.size()))};                                                 // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it
    [[tbc::unsafe("BIO_new_mem_buf reads certificate_pem.size() bytes, bounded above so an int holds them, in place: certificate_pem outlives certificate_input, which this call frees, and a read-only BIO never writes them")]] TlsBuffer certificate_input{BIO_new_mem_buf(certificate_pem.data(), static_cast<int>(certificate_pem.size()))}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(key_input != nullptr && certificate_input != nullptr, "Allocate TLS parser");

    CertificatePair pair;

    [[tbc::unsafe("both BIOs are checked non-null, refusePassword declines any password with the signature pem_password_cb takes, and the pair owns the new key and certificate each read returns")]] {
      pair.key.reset(PEM_read_bio_PrivateKey(key_input.get(), nullptr, &refusePassword, nullptr));
      pair.certificate.reset(PEM_read_bio_X509(certificate_input.get(), nullptr, nullptr, nullptr));
    }

    requireTls(pair.key != nullptr && pair.certificate != nullptr, "Decode TLS authority");
    return pair;
  }

  void CertificatePair::validateAuthority(std::string_view name, bool system) const {
    requireTls(key != nullptr && certificate != nullptr, "TLS authority is incomplete");
    [[tbc::unsafe("the pair's key is checked non-null above, and the type name is a literal")]] {
      requireTls(EVP_PKEY_is_a(key.get(), "EC") == 1, "TLS authority requires an EC key");
    }

    constexpr std::size_t group_name_bytes = 80;
    ds::Array<char, group_name_bytes> group{};
    std::size_t length = 0;

    [[tbc::unsafe("EVP_PKEY_get_group_name writes at most group.size() bytes, its NUL included, into group, and on success sets length to the name's size without the NUL, so the view stays inside group")]] {
      requireTls(EVP_PKEY_get_group_name(key.get(), group.dataMut(), group.size(), &length) == 1 && std::string_view{group.dataMut(), length} == "prime256v1", "TLS authority requires a P-256 key");
    }

    [[tbc::unsafe("the pair's key and certificate are checked non-null above, and these checks only read them")]] {
      requireTls(X509_check_private_key(certificate.get(), key.get()) == 1, "TLS authority key does not match its certificate");
      requireTls(X509_verify(certificate.get(), key.get()) == 1, "TLS authority signature is invalid");
      requireTls(X509_check_ca(certificate.get()) > 0, "TLS certificate is not an authority");
    }

    [[tbc::unsafe("time with a null argument writes nothing, and now owns the time ASN1_TIME_set allocates, freed once with ASN1_TIME_free")]] TlsHandle<ASN1_TIME, ASN1_TIME_free> now{ASN1_TIME_set(nullptr, std::time(nullptr))}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(now != nullptr, "Read TLS validation time");
    [[tbc::unsafe("X509_get0_notBefore returns the time the certificate checked non-null above holds, and now is checked non-null")]] const int begins = ASN1_TIME_compare(X509_get0_notBefore(certificate.get()), now.get());
    [[tbc::unsafe("X509_get0_notAfter returns the time the certificate checked non-null above holds, and now is checked non-null")]] const int ends = ASN1_TIME_compare(X509_get0_notAfter(certificate.get()), now.get());

    requireTls(begins >= -1 && begins <= 0 && ends >= 0, "TLS authority is outside its validity period");
    [[tbc::unsafe("i2d_X509 with a null output only measures the encoding of the certificate checked non-null above")]] const auto encoded_length = i2d_X509(certificate.get(), nullptr);

    requireTls(encoded_length > 0 && std::cmp_less_equal(encoded_length, maximum_der_bytes), "TLS authority exceeds its DER bound");

    [[tbc::unsafe("expected owns the name X509_NAME_new allocates, freed once with X509_NAME_free")]] TlsHandle<X509_NAME, X509_NAME_free> expected{X509_NAME_new()}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(expected != nullptr, "Allocate TLS authority name");
    [[tbc::unsafe("expected is checked non-null, and X509_get_subject_name and X509_get_issuer_name return the names the certificate checked non-null above holds")]] {
      setName(expected.get(), name);
      requireTls(X509_NAME_cmp(expected.get(), X509_get_subject_name(certificate.get())) == 0 && X509_NAME_cmp(expected.get(), X509_get_issuer_name(certificate.get())) == 0, "TLS authority name does not match");
    }

    if (system) {
      int days = 0;
      int seconds = 0;

      [[tbc::unsafe("ASN1_TIME_diff writes the two ints it is given, and X509_get0_notBefore and X509_get0_notAfter return the times the certificate checked non-null above holds")]] {
        requireTls(ASN1_TIME_diff(&days, &seconds, X509_get0_notBefore(certificate.get()), X509_get0_notAfter(certificate.get())) == 1 && std::chrono::days{days} + std::chrono::seconds{seconds} <= system_lifetime + backdate, "TLS system authority lifetime is too long");
      }
    }
  }

  CertificatePair CertificatePair::create(std::string_view name, std::chrono::seconds lifetime) {
    [[tbc::unsafe("generator owns the context EVP_PKEY_CTX_new_id allocates, freed once with EVP_PKEY_CTX_free; no engine is passed")]] TlsHandle<EVP_PKEY_CTX, EVP_PKEY_CTX_free> generator{EVP_PKEY_CTX_new_id(EVP_PKEY_EC, nullptr)}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(generator != nullptr, "Allocate TLS key generator");
    [[tbc::unsafe("generator is checked non-null")]] {
      requireTls(EVP_PKEY_keygen_init(generator.get()) == 1 && EVP_PKEY_CTX_set_ec_paramgen_curve_nid(generator.get(), NID_X9_62_prime256v1) == 1, "Configure TLS P-256 key generator");
    }

    EVP_PKEY* generated = nullptr;
    [[tbc::unsafe("generator is checked non-null, and EVP_PKEY_keygen stores in the null generated a new key the caller owns")]] const auto result = EVP_PKEY_keygen(generator.get(), &generated);
    [[tbc::unsafe("the key owns the reference EVP_PKEY_keygen gave generated, and the certificate owns what X509_new allocates")]] CertificatePair pair{.key = TlsKey{generated}, .certificate = TlsCertificate{X509_new()}};

    requireTls(result == 1 && pair.key != nullptr && pair.certificate != nullptr, "Generate TLS key pair");
    constexpr long version_three = 2;

    [[tbc::unsafe("the pair's key and certificate are checked non-null, and X509_set_pubkey stores a copy of the key's public part")]] {
      requireTls(X509_set_version(pair.certificate.get(), version_three) == 1 && X509_set_pubkey(pair.certificate.get(), pair.key.get()) == 1, "Set TLS certificate public key");
    }

    std::uint64_t serial = 0;

    randomBytes(std::as_writable_bytes(std::span{&serial, 1}));
    serial >>= 1U;
    [[tbc::unsafe("X509_get_serialNumber returns the serial the certificate, checked non-null, holds")]] {
      requireTls(ASN1_INTEGER_set_uint64(X509_get_serialNumber(pair.certificate.get()), serial == 0 ? 1 : serial) == 1, "Set TLS certificate serial");
    }

    const auto backdate_seconds = std::chrono::duration_cast<std::chrono::seconds>(backdate).count();

    [[tbc::unsafe("X509_getm_notBefore and X509_getm_notAfter return the times the certificate, checked non-null, holds, and X509_gmtime_adj sets them in place")]] {
      requireTls(X509_gmtime_adj(X509_getm_notBefore(pair.certificate.get()), -backdate_seconds) != nullptr && X509_gmtime_adj(X509_getm_notAfter(pair.certificate.get()), lifetime.count()) != nullptr, "Set TLS certificate validity");
    }

    [[tbc::unsafe("subject owns the name X509_NAME_new allocates, freed once with X509_NAME_free")]] TlsHandle<X509_NAME, X509_NAME_free> subject{X509_NAME_new()}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(subject != nullptr, "Allocate TLS certificate subject");
    [[tbc::unsafe("subject and the certificate are checked non-null, and X509_set_subject_name stores a copy of subject")]] {
      setName(subject.get(), name);
      requireTls(X509_set_subject_name(pair.certificate.get(), subject.get()) == 1, "Set TLS certificate subject");
    }

    return pair;
  }

  void CertificatePair::setName(X509_NAME* destination, std::string_view name) {
    requireTls(!name.empty() && name.size() <= ProxyHostname::maximum_bytes && !name.contains('\0'), "Invalid TLS certificate name");
    [[tbc::unsafe("destination is a live X509_NAME by the precondition, X509_NAME_add_entry_by_NID copies name.size() bytes of name, that size bounded above, and unsigned char may alias char")]] {
      requireTls(X509_NAME_add_entry_by_NID(destination, NID_commonName, V_ASN1_UTF8STRING, reinterpret_cast<const unsigned char*>(name.data()), static_cast<int>(name.size()), -1, 0) == 1, "Set TLS certificate name"); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): OpenSSL takes the name's bytes as unsigned char
    }
  }

  void CertificatePair::extension(X509* certificate, int identifier, const char* value, X509* issuer) {
    X509V3_CTX context{};

    [[tbc::unsafe("extension's precondition: certificate is a live X509, issuer null or a live X509, and value a NUL-terminated string; no configuration database is passed, context keeps the certificates for this call only, and X509_add_ext stores a copy of the extension")]] {
      X509V3_set_ctx(&context, issuer, certificate, nullptr, nullptr, 0);
      TlsHandle<X509_EXTENSION, X509_EXTENSION_free> extension{X509V3_EXT_conf_nid(nullptr, &context, identifier, value)}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

      requireTls(extension != nullptr && X509_add_ext(certificate, extension.get(), -1) == 1, "Set TLS certificate extension");
    }
  }

  void CertificatePair::sign(TlsCertificate& certificate, EVP_PKEY* issuer) {
    [[tbc::unsafe("sign's precondition: certificate holds a certificate and issuer is a live EVP_PKEY; EVP_sha256 returns OpenSSL's static digest, and i2d_X509 with a null output only measures the encoding")]] {
      requireTls(X509_sign(certificate.get(), issuer, EVP_sha256()) > 0, "Sign TLS certificate");
      const auto length = i2d_X509(certificate.get(), nullptr);

      requireTls(length > 0 && std::cmp_less_equal(length, maximum_der_bytes), "TLS certificate exceeds its DER bound");
    }
  }

  int CertificatePair::refusePassword(char* /*buffer*/, int /*size*/, int /*writing*/, void* /*context*/) noexcept {
    return 0;
  }

  ds::Array<std::uint8_t, public_key_digest_bytes> publicKeyDigest(const X509* certificate) {
    ds::Array<std::uint8_t, public_key_digest_bytes> digest{};
    unsigned length = 0;

    [[tbc::unsafe("X509_pubkey_digest runs only on a certificate checked non-null, EVP_sha256 returns OpenSSL's static digest, and a SHA-256 digest is the 32 bytes digest holds, all X509_pubkey_digest writes into it")]] {
      requireTls(certificate != nullptr && X509_pubkey_digest(certificate, EVP_sha256(), digest.dataMut(), &length) == 1 && length == digest.size(), "Compute TLS public key digest");
    }

    return digest;
  }

  TlsLibrary::TlsLibrary(ConcurrentMemory& memory) {
    [[tbc::unsafe("the three hooks have the signatures CRYPTO_set_mem_functions takes, are noexcept, and stay valid for the program's life")]] const bool hooked = !configured.load(std::memory_order_acquire) && CRYPTO_set_mem_functions(&allocate, &reallocate, &deallocate) == 1;
    if (!hooked) {
      throw std::logic_error{"TLS allocation must be configured once before using OpenSSL"};
    }

    configured.store(true, std::memory_order_release);
    configured_memory.store(&memory, std::memory_order_release);
    [[tbc::unsafe("OPENSSL_init_ssl takes option flags and no settings")]] const bool initialized = OPENSSL_init_ssl(OPENSSL_INIT_NO_ATEXIT | OPENSSL_INIT_NO_LOAD_CONFIG, nullptr) == 1;
    if (!initialized) {
      [[tbc::unsafe("OPENSSL_cleanup takes no argument, and no OpenSSL object exists yet that could outlive it")]] {
        OPENSSL_cleanup();
      }

      configured_memory.store(nullptr, std::memory_order_release);
      throw std::bad_alloc{};
    }
  }

  TlsLibrary::~TlsLibrary() {
    // No borrow enforces it: each owner declares its library before the TLS objects it makes, so they are destroyed first.
    [[tbc::unsafe("OPENSSL_cleanup takes no argument, and every owner of a library destroys the OpenSSL objects made under it before the library")]] {
      OPENSSL_cleanup();
    }

    configured_memory.store(nullptr, std::memory_order_release);
  }

  bool TlsLibrary::uses(const ConcurrentMemory& memory) const noexcept { // NOLINT(readability-convert-member-functions-to-static): the instance a caller holds proves OpenSSL is configured
    return configured_memory.load(std::memory_order_acquire) == &memory;
  }

  void* TlsLibrary::allocate(std::size_t size, const char* /*file*/, int /*line*/) noexcept {
    auto* const memory = configured_memory.load(std::memory_order_acquire);
    if (memory == nullptr || size == 0) {
      return nullptr;
    }

    return CAllocationBlocks{*memory}.allocate(size);
  }

  void TlsLibrary::deallocate(void* pointer, const char* /*file*/, int /*line*/) noexcept {
    auto* const memory = configured_memory.load(std::memory_order_acquire);
    if (pointer == nullptr || memory == nullptr) {
      return;
    }

    [[tbc::unsafe("OpenSSL frees only what its hooks returned: CRYPTO_set_mem_functions succeeds only before OpenSSL's first allocation, and configured_memory holds no memory but the one the only library set, so pointer came from a CAllocationBlocks over this memory")]] {
      CAllocationBlocks{*memory}.release(pointer);
    }
  }

  void* TlsLibrary::reallocate(void* pointer, std::size_t size, const char* file, int line) noexcept {
    if (size == 0) {
      deallocate(pointer, file, line);
      return nullptr;
    }

    auto* const memory = configured_memory.load(std::memory_order_acquire);
    if (memory == nullptr) {
      return nullptr;
    }

    [[tbc::unsafe("OpenSSL resizes only null or what its hooks returned: CRYPTO_set_mem_functions succeeds only before OpenSSL's first allocation, and configured_memory holds no memory but the one the only library set, so pointer came from a CAllocationBlocks over this memory")]] {
      return CAllocationBlocks{*memory}.resize(pointer, size);
    }
  }

  tbc::val_a<CertificateAuthority> CertificateAuthority::loadOrCreate(tbc::mut_a<ConcurrentMemory> memory, const TlsLibrary& library, int directory, AuthorityKind kind) {
    if (auto existing = loadExisting(memory, library, directory, kind)) {
      return std::move(existing.getMut());
    }

    return create(memory, library, directory, AuthorityFiles::forKind(kind), kind);
  }

  tbc::val_a<ds::Option<CertificateAuthority>> CertificateAuthority::loadExisting(tbc::mut_a<ConcurrentMemory> memory, const TlsLibrary& library, int directory, AuthorityKind kind) {
    TELAR_TRACE("tls.loadAuthority");
    requireTls(library.uses(memory), "TLS authority allocator does not match its library");
    const auto files = AuthorityFiles::forKind(kind);
    ErasingAllocator sensitive_memory{memory};
    ds::Vec<unsigned char, decltype(sensitive_memory)> key_bytes{sensitive_memory};
    ds::Vec<unsigned char, ConcurrentMemory> certificate_bytes{memory};
    const bool has_key = readPrivateFile(directory, files.key, key_bytes, PemDocument::maximum_bytes);
    const bool has_certificate = readPrivateFile(directory, files.certificate, certificate_bytes, PemDocument::maximum_bytes);

    requireTls(has_key == has_certificate, "TLS authority is incomplete");

    if (!has_key) {
      return ds::none;
    }

    auto pair = CertificatePair::parse(key_bytes, certificate_bytes);

    pair.validateAuthority(common_name, kind == AuthorityKind::system_trust);
    return CertificateAuthority{memory, std::move(pair)};
  }

  tbc::val_a<CertificateAuthority> CertificateAuthority::create(tbc::mut_a<ConcurrentMemory> memory, const TlsLibrary& library, int directory, AuthorityFiles files, AuthorityKind kind) {
    requireTls(library.uses(memory), "TLS authority allocator does not match its library");
    const auto lifetime = kind == AuthorityKind::system_trust ? CertificatePair::system_lifetime : CertificatePair::private_lifetime;
    auto pair = CertificatePair::authority(common_name, lifetime);
    const PemDocument key{pair.key.get()};
    const PemDocument certificate{pair.certificate.get()};

    if (const int error = writePrivateFile(directory, files.key, key.bytes(), PrivateFileMode::create_only)) {
      throw SystemError{"Publish TLS authority key", error};
    }

    if (const int error = writePrivateFile(directory, files.certificate, certificate.bytes(), PrivateFileMode::create_only)) {
      ds::Array<char, NAME_MAX + 1> name{};

      std::ranges::copy(files.key, name.viewMut().begin());
      [[tbc::unsafe("writePrivateFile accepted files.key above, so it holds at most NAME_MAX bytes and no NUL, and the zeroed name ends with one")]] {
        ::unlinkat(directory, name.data(), 0);
      }

      throw SystemError{"Publish TLS authority certificate", error};
    }

    return CertificateAuthority{memory, std::move(pair)};
  }

  CertificatePair CertificateAuthority::mint(std::string_view hostname) const {
    return pair_.mint(hostname);
  }

  X509* CertificateAuthority::certificate() const noexcept {
    return pair_.certificate.get();
  }

  ds::Array<char, CertificateAuthority::sha1_bytes * 2> CertificateAuthority::fingerprint() const {
    [[tbc::unsafe("EVP_sha1 returns OpenSSL's static digest")]] {
      return fingerprint<sha1_bytes>(EVP_sha1());
    }
  }

  ds::Array<char, CertificateAuthority::sha256_bytes * 2> CertificateAuthority::fingerprintSha256() const {
    [[tbc::unsafe("EVP_sha256 returns OpenSSL's static digest")]] {
      return fingerprint<sha256_bytes>(EVP_sha256());
    }
  }

  template <std::size_t digest_bytes>
  ds::Array<char, digest_bytes * 2> CertificateAuthority::fingerprint(const EVP_MD* algorithm) const {
    ds::Array<unsigned char, EVP_MAX_MD_SIZE> digest{};
    unsigned length = 0;

    [[tbc::unsafe("algorithm is a live EVP_MD by the precondition, an authority holds the certificate parse or create checked non-null, and X509_digest writes at most EVP_MAX_MD_SIZE bytes, digest's size")]] {
      requireTls(X509_digest(certificate(), algorithm, digest.dataMut(), &length) == 1 && length == digest_bytes, "Compute TLS authority fingerprint");
    }

    constexpr std::string_view hexadecimal = "0123456789ABCDEF";
    constexpr unsigned nibble_bits = 4;
    constexpr unsigned low_nibble = 0x0f;
    ds::Array<char, digest_bytes * 2> result;

    for (std::size_t index = 0; index < digest_bytes; ++index) {
      result.atMut(index * 2) = hexadecimal[digest[index] >> nibble_bits];
      result.atMut((index * 2) + 1) = hexadecimal[digest[index] & low_nibble];
    }

    return result;
  }

  bool CertificateAuthority::expiresWithin(std::chrono::seconds duration) const {
    [[tbc::unsafe("time with a null argument writes nothing, and deadline owns the time ASN1_TIME_adj allocates, freed once with ASN1_TIME_free")]] TlsHandle<ASN1_TIME, ASN1_TIME_free> deadline{ASN1_TIME_adj(nullptr, std::time(nullptr), 0, duration.count())}; // NOLINT(misc-const-correctness): an owning handle stays mutable, as tbc reads const as deep and OpenSSL writes through it

    requireTls(deadline != nullptr, "Compute TLS authority expiration deadline");
    [[tbc::unsafe("X509_get0_notAfter returns the time held by the certificate an authority holds, which parse or create checked non-null, and deadline is checked non-null")]] const int comparison = ASN1_TIME_compare(X509_get0_notAfter(certificate()), deadline.get());

    requireTls(comparison != -2, "Read TLS authority expiration");
    return comparison <= 0;
  }

  void CertificateAuthority::writeBundle(int directory, std::span<const std::uint8_t> roots) const {
    constexpr std::size_t maximum_root_bytes = std::size_t{4} * 1024 * 1024;

    requireTls(roots.size() <= maximum_root_bytes, "TLS root bundle exceeds its bound");
    const PemDocument own{certificate()};
    ds::Vec<std::uint8_t, ConcurrentMemory> bundle{memory_};

    bundle.reserve(roots.size() + own.bytes().size());
    bundle.extend(roots);
    bundle.extend(own.bytes());
    if (const int error = writePrivateFile(directory, "ca-bundle.pem", bundle, PrivateFileMode::replace)) {
      throw SystemError{"Publish TLS trust bundle", error};
    }
  }

  CertificateAuthority::CertificateAuthority(tbc::mut_a<ConcurrentMemory> memory, CertificatePair pair) noexcept
      : memory_(memory),
        pair_(std::move(pair)) {}

  tbc::val_a<ds::String<ConcurrentMemory>> proxyAuthorityDirectoryFrom(tbc::mut_a<ConcurrentMemory> memory, const EnvironmentSource& environment) {
    [[tbc::unsafe("the name is a string literal")]] ds::String<ConcurrentMemory> path{memory, environment.lookup("XDG_DATA_HOME")};
    if (path.empty() || path.view().front() != '/') {
      [[tbc::unsafe("the name is a string literal")]] {
        path.assign(environment.lookup("HOME"));
      }

      if (path.empty()) {
        throw std::invalid_argument{"Home directory unavailable for proxy"};
      }

      path.append("/.local/share");
    }

    path.append("/telar/proxy");
    return path;
  }

}

namespace telar::runtime::proxy_trust {
  namespace {

    constexpr std::size_t notice_bytes = 512;
    constexpr std::size_t reason_bytes = 256;

    void makeName(ds::Array<char, NAME_MAX + 1>& output, std::string_view base, std::string_view operation, std::uint64_t nonce) {
      const auto bound = output.size() - 1;
      const auto written = std::format_to_n(output.dataMut(), static_cast<std::ptrdiff_t>(bound), "{}.{}-{:016x}", base, operation, nonce);
      if (std::cmp_greater(written.size, bound)) {
        throw std::length_error{"Proxy authority temporary filename exceeds its bound"};
      }

      output.atMut(static_cast<std::size_t>(written.size)) = '\0';
    }

    // Writes one line to stderr, cut at notice_bytes, without stdio's shared state.
    void notice(std::initializer_list<std::string_view> parts) noexcept {
      ds::Array<char, notice_bytes> line{};
      std::size_t length = 0;

      for (const auto part : parts) {
        const auto count = std::min(part.size(), line.size() - length);

        std::ranges::copy_n(part.begin(), static_cast<std::ptrdiff_t>(count), line.viewMut().subspan(length).begin());
        length += count;
      }

      [[tbc::unsafe("each part adds at most what line has left, so length stays within line's size, and write reads length bytes of it")]] {
        static_cast<void>(::write(STDERR_FILENO, line.data(), length));
      }
    }

    // A failed rename's notice: the action, the file and why the system refused it.
    void renameFailed(std::string_view action, std::string_view path, int code) noexcept {
      ds::Array<char, reason_bytes> reason{};
      const auto* const message = sys::errorText(code, reason.dataMut(), reason.size());

      notice({"telar proxy trust: could not ", action, " ", path, ": ", message, "\n"});
    }

    // The existing authority to keep, or none when it is missing, unreadable or due for rotation.
    tbc::val_a<ds::Option<CertificateAuthority>> reusableAuthority(tbc::mut_a<ConcurrentMemory> memory, const TlsLibrary& library, int directory, AuthorityPreparation options) {
      try {
        auto existing = CertificateAuthority::loadExisting(memory, library, directory, options.kind);
        if (existing && !options.force_rotation && !existing->expiresWithin(rotation_window)) {
          return existing;
        }
      } catch (const TlsError&) {
        return ds::none;
      } catch (const SystemError&) {
        return ds::none;
      }

      return ds::none;
    }

  }

  SystemCommand::SystemCommand(ConcurrentMemory& memory, FILE* output) noexcept
      : memory_(memory),
        output_(output) {}

  void SystemCommand::run(std::span<const std::string_view> arguments) {
    ds::Vec<ds::String<ConcurrentMemory>, ConcurrentMemory> owned{memory_};
    ds::Vec<const char*, ConcurrentMemory> pointers{memory_};
    ds::String<ConcurrentMemory> line{memory_, "telar proxy trust: exec"};

    // posix_spawn takes its program from the first argument.
    if (arguments.empty()) {
      throw std::invalid_argument{"Invalid proxy trust command argument"};
    }

    owned.reserve(arguments.size());
    pointers.reserve(arguments.size() + 1);
    for (const auto argument : arguments) {
      if (argument.contains('\0')) {
        throw std::invalid_argument{"Invalid proxy trust command argument"};
      }

      owned.emplace(memory_, argument);
      line.push(' ');
      appendJsonText(line, argument);
    }

    line.push('\n');
#pragma clang unsafe_buffer_usage begin
    [[tbc::unsafe("output_ is an open stream by the constructor's precondition, and fwrite reads line.size() bytes of line")]] const bool written = std::fwrite(line.data(), 1, line.size(), output_) == line.size() && std::fflush(output_) == 0;
#pragma clang unsafe_buffer_usage end
    if (!written) {
      throw SystemError{"Print proxy trust command", EIO};
    }

    for (const auto& argument : owned.view()) {
      pointers.push(argument.data());
    }

    pointers.push(nullptr);

    // The command talks to the person at the terminal, as sudo does, so it keeps the
    // standard streams and this process group, and nothing else this process holds.
    SpawnOptions spawn{0};

    spawn.keepStandardStreams();

    pid_t child = 0;
    // POSIX declares argv `char* const[]` for C's sake and never writes it.
    [[tbc::unsafe("pointers holds the NUL-terminated data of each String owned lives to the end of this call, the first the program, and ends with a null pointer; SpawnOptions initialized the actions and attributes, and environ is the process's environment")]] const int error = ::posix_spawn(&child, pointers.front(), &spawn.actions, &spawn.attributes, const_cast<char* const*>(pointers.data()), environ); // NOLINT(cppcoreguidelines-pro-type-const-cast): posix_spawn's C signature
    if (error != 0) {
      throw SystemError{"Start proxy trust command", error};
    }

    int status = 0;
    [[tbc::unsafe("waitpid writes status, an int of this frame")]] pid_t waited = ::waitpid(child, &status, 0);

    while (waited < 0 && sys::lastError() == EINTR) {
      [[tbc::unsafe("waitpid writes status, an int of this frame")]] {
        waited = ::waitpid(child, &status, 0);
      }
    }

    if (waited < 0) {
      throw SystemError{"Wait for proxy trust command"};
    }

    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
      throw SystemError{"Proxy trust command failed", EIO};
    }
  }

  std::string_view backendName(Backend backend) noexcept {
    switch (backend) {
    case Backend::macos:
      return "macos";
    case Backend::update_ca_certificates:
      return "update-ca-certificates";
    case Backend::trust:
      return "trust";
    }

    std::terminate();
  }

  tbc::val_a<Record> Record::parse(tbc::mut_a<ConcurrentMemory> memory, std::string_view source) {
    validateUtf8(source);
    constexpr auto names = ds::Array<std::string_view, 4>{"version", "backend", "fingerprint", "store_path"};
    JsonFields fields{memory, JsonValue::parse(source), names};
    if (!SchemaVersion<ConcurrentMemory>::isOne(memory, fields.required("version"))) {
      throw std::invalid_argument{"Invalid proxy trust record version"};
    }

    Record record;
    const auto backend = fields.string("backend");
    if (backend == "macos") {
      record.backend = Backend::macos;
    } else if (backend == "update-ca-certificates") {
      record.backend = Backend::update_ca_certificates;
    } else if (backend == "trust") {
      record.backend = Backend::trust;
    } else {
      throw std::invalid_argument{"Invalid proxy trust backend"};
    }

    const auto fingerprint = fields.string("fingerprint");
    if (fingerprint.size() != record.fingerprint.size()) {
      throw std::invalid_argument{"Invalid proxy trust fingerprint"};
    }

    for (std::size_t index = 0; index < fingerprint.size(); ++index) {
      const char byte = fingerprint[index];
      if (byte >= 'a' && byte <= 'f') {
        record.fingerprint.atMut(index) = static_cast<char>(byte - 'a' + 'A');
      } else if ((byte >= 'A' && byte <= 'F') || (byte >= '0' && byte <= '9')) {
        record.fingerprint.atMut(index) = byte;
      } else {
        throw std::invalid_argument{"Invalid proxy trust fingerprint"};
      }
    }

    const auto store = fields.string("store_path");
    if (store.empty() || store.front() != '/' || store.contains('\0')) {
      throw std::invalid_argument{"Invalid proxy trust store path"};
    }

    record.store.assign(store);
    return record;
  }

  tbc::val_a<ds::Option<Record>> Record::read(tbc::mut_a<ConcurrentMemory> memory, int directory) {
    ds::Vec<unsigned char, ConcurrentMemory> source{memory};
    if (!readPrivateFile(directory, filename, source, maximum_bytes - 1)) {
      return ds::none;
    }

    [[tbc::unsafe("char may alias the record's unsigned char bytes, and the view covers source.size() of them")]] {
      return parse(memory, {reinterpret_cast<const char*>(source.data()), source.size()}); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the record's bytes are read as text
    }
  }

  void Record::write(ConcurrentMemory& memory, int directory) const {
    ds::String<ConcurrentMemory> source{memory, "{\n  \"version\": 1,\n  \"backend\": "};

    appendJsonText(source, backendName(backend));
    source.append(",\n  \"fingerprint\": ");
    appendJsonText(source, {fingerprint.data(), fingerprint.size()});
    source.append(",\n  \"store_path\": ");
    appendJsonText(source, store.view());
    source.append("\n}\n");
    if (source.size() > maximum_bytes) {
      throw std::length_error{"Proxy trust record exceeds its bound"};
    }

#pragma clang unsafe_buffer_usage begin
    [[tbc::unsafe("unsigned char may alias the record's char text, and the span covers source.size() bytes of it")]] const std::span<const unsigned char> bytes{reinterpret_cast<const unsigned char*>(source.data()), source.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the record's text is written as bytes
#pragma clang unsafe_buffer_usage end
    if (const int error = writePrivateFile(directory, filename, bytes, PrivateFileMode::replace)) {
      throw SystemError{"Publish proxy trust record", error};
    }
  }

  Destination::Destination(std::string_view path)
      : Destination(Backend::macos, path) {}

  Destination::Destination(Backend selected, std::string_view path)
      : backend(selected) {
    store.assign(path);
  }

  Paths::Paths(ConcurrentMemory& memory, std::string_view directory)
      : directory_(memory, directory) {
    if (directory.empty() || directory.front() != '/' || directory.contains('\0') || directory.size() + AuthorityFiles::forKind(AuthorityKind::system_trust).certificate.size() + 1 >= PATH_MAX) {
      throw std::invalid_argument{"Proxy authority directory must be an absolute bounded path"};
    }
  }

  const ds::String<ConcurrentMemory>& Paths::directory() const noexcept {
    return directory_;
  }

  ds::String<ConcurrentMemory> Paths::file(std::string_view name) const {
    auto path = directory_.clone();

    path.push('/');
    path.append(name);
    if (path.size() >= PATH_MAX) {
      throw std::length_error{"Proxy authority file path exceeds its bound"};
    }

    return path;
  }

  FileDescriptor Paths::open() const {
    // A path that names no directory holds no trust record.
    [[tbc::unsafe("a String's bytes are followed by a NUL, and the constructor rejected a directory holding one; without O_CREAT open reads no mode")]] FileDescriptor descriptor{::open(directory_.data(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)}; // NOLINT(cppcoreguidelines-pro-type-vararg,bugprone-signed-bitwise): open's C signature is variadic, and POSIX defines its flags as int
    if (!descriptor && sys::lastError() != ENOENT && sys::lastError() != ENOTDIR) {
      throw SystemError{"Open proxy authority directory"};
    }

    return descriptor;
  }

  FileDescriptor Paths::prepare() const {
    createPrivateDirectory(directory_);
    auto descriptor = open();
    if (!descriptor) {
      throw SystemError{"Open prepared proxy authority directory", ENOENT};
    }

    validateDirectory(descriptor.get());
    return descriptor;
  }

  void Paths::validateDirectory(int descriptor) {
    // Read, write and search for the group and others.
    constexpr mode_t shared_permissions = 0077;
    struct stat state{};
    [[tbc::unsafe("fstat fills state, a struct stat of this frame, and fails with EBADF for a descriptor not open")]] const bool described = ::fstat(descriptor, &state) == 0;

    if (!described || !S_ISDIR(state.st_mode) || state.st_uid != ::geteuid() || (state.st_mode & shared_permissions) != 0) {
      throw SystemError{"Validate proxy authority directory", EACCES};
    }
  }

  tbc::val_a<ds::String<ConcurrentMemory>> Paths::keychainFrom(tbc::mut_a<ConcurrentMemory> memory, const EnvironmentSource& environment) {
    [[tbc::unsafe("the name is a string literal")]] const auto home = environment.lookup("HOME");
    ds::String<ConcurrentMemory> result{memory, home};

    if (home.empty()) {
      return result;
    }

    result.append("/Library/Keychains/login.keychain-db");
    if (result.view().front() != '/' || result.size() > PATH_MAX || result.view().contains('\0')) {
      throw std::invalid_argument{"Invalid proxy trust keychain path"};
    }

    return result;
  }

  Destination Paths::nativeDestinationFrom(ConcurrentMemory& memory, ds::Option<Backend> selected, const EnvironmentSource& environment) const { // NOLINT(readability-convert-member-functions-to-static): the Linux branch reads the directory
#ifdef __APPLE__
    if (selected && *selected != Backend::macos) {
      throw std::invalid_argument{"Linux trust backend is not supported on macOS"};
    }

    return Destination{keychainFrom(memory, environment)};
#else
    (void)environment;
    auto backend = selected.valueOr(Backend::trust);
    if (!selected) {
      const auto directory = open();
      if (directory) {
        if (const auto record = Record::read(memory, directory.get())) {
          backend = record->backend;
        }
      }
    }
    if (backend == Backend::macos) {
      throw std::invalid_argument{"macOS trust backend is not supported on Linux"};
    }
    return Destination{backend, backend == Backend::trust ? std::string_view{file(AuthorityFiles::forKind(AuthorityKind::system_trust).certificate)} : linux_certificate_path};
#endif
  }

  std::string_view statusName(Status status) noexcept {
    switch (status) {
    case Status::absent:
      return "absent";
    case Status::installed:
      return "installed";
    case Status::stale:
      return "stale";
    }

    std::terminate();
  }

  void validateTarget(const Record& record, const Destination& destination) {
    if (record.backend != destination.backend || record.store.view() != destination.store.view()) {
      throw std::invalid_argument{"Invalid proxy trust record target"};
    }
  }

  Inspection inspect(ConcurrentMemory& memory, const TlsLibrary& library, const Paths& paths, const Destination& destination) noexcept {
    Inspection result;

    try {
      const auto directory = paths.open();
      if (!directory) {
        return result;
      }

      result.record = Record::read(memory, directory.get());
      if (!result.record) {
        return result;
      }

      validateTarget(*result.record, destination);
      Paths::validateDirectory(directory.get());
      const auto authority = CertificateAuthority::loadExisting(memory, library, directory.get(), AuthorityKind::system_trust);

      result.status = authority && authority->fingerprint() == result.record->fingerprint && !authority->expiresWithin(rotation_window) ? Status::installed : Status::stale;
    } catch (...) {
      result.status = Status::stale;
    }

    return result;
  }

  PreparedAuthority::PreparedAuthority(ConcurrentMemory& memory, const TlsLibrary& library, int directory, AuthorityPreparation options)
      : directory_(directory),
        canonical_(AuthorityFiles::forKind(options.kind)) {
    if (auto existing = reusableAuthority(memory, library, directory, options)) {
      authority_.emplace(std::move(existing.getMut()));
      return;
    }

    std::uint64_t nonce = 0;

    randomBytes(std::as_writable_bytes(std::span{&nonce, 1}));
    makeName(key_, canonical_.key, "rotate", nonce);
    makeName(certificate_, canonical_.certificate, "rotate", nonce);
    makeName(previous_key_, canonical_.key, "previous", nonce);
    makeName(previous_certificate_, canonical_.certificate, "previous", nonce);
    authority_.emplace(CertificateAuthority::create(memory, library, directory, {.key = key_.data(), .certificate = certificate_.data()}, options.kind));
    temporary_ = true;
  }

  PreparedAuthority::~PreparedAuthority() {
    if (activated_ && !committed_) {
      [[tbc::unsafe("activated_ is set only past a temporary authority, whose constructor ended certificate_ and key_ with a NUL in makeName, and canonical_ holds forKind's string literals")]] {
        restore(certificate_, canonical_.certificate.data());
        restore(key_, canonical_.key.data());
      }
    }

    if (saved_certificate_) {
      [[tbc::unsafe("saved_certificate_ is set only past a temporary authority, whose constructor ended previous_certificate_ with a NUL in makeName, and canonical_ holds forKind's string literals")]] {
        restorePrevious(previous_certificate_, canonical_.certificate.data());
      }
    }

    if (saved_key_) {
      [[tbc::unsafe("saved_key_ is set only past a temporary authority, whose constructor ended previous_key_ with a NUL in makeName, and canonical_ holds forKind's string literals")]] {
        restorePrevious(previous_key_, canonical_.key.data());
      }
    }

    if (temporary_) {
      [[tbc::unsafe("temporary_ is set only after makeName ended key_ and certificate_ with a NUL")]] {
        ::unlinkat(directory_, key_.data(), 0);
        ::unlinkat(directory_, certificate_.data(), 0);
      }
    }
  }

  std::string_view PreparedAuthority::certificateName() const noexcept {
    return temporary_ && !activated_ ? std::string_view{certificate_.data()} : canonical_.certificate;
  }

  const CertificateAuthority& PreparedAuthority::authority() const noexcept {
    return *authority_;
  }

  void PreparedAuthority::activate() {
    if (!temporary_) {
      return;
    }

    [[tbc::unsafe("temporary_ is set only after the constructor's makeName ended the temporary and previous names with a NUL, and canonical_ holds forKind's string literals")]] {
      saved_key_ = savePrevious(canonical_.key.data(), previous_key_);
      saved_certificate_ = savePrevious(canonical_.certificate.data(), previous_certificate_);
      rename(key_.data(), canonical_.key.data());
      try {
        rename(certificate_.data(), canonical_.certificate.data());
      } catch (...) {
        restore(key_, canonical_.key.data());
        throw;
      }
    }

    activated_ = true;
  }

  void PreparedAuthority::commit() noexcept {
    committed_ = true;
    if (saved_key_) {
      [[tbc::unsafe("saved_key_ is set only by activate, which runs past a temporary authority, whose constructor ended previous_key_ with a NUL in makeName")]] {
        ::unlinkat(directory_, previous_key_.data(), 0);
      }

      saved_key_ = false;
    }

    if (saved_certificate_) {
      [[tbc::unsafe("saved_certificate_ is set only by activate, which runs past a temporary authority, whose constructor ended previous_certificate_ with a NUL in makeName")]] {
        ::unlinkat(directory_, previous_certificate_.data(), 0);
      }

      saved_certificate_ = false;
    }
  }

  void PreparedAuthority::rename(const char* source, const char* destination) const {
    [[tbc::unsafe("rename's precondition: source and destination are NUL-terminated")]] const auto renamed = renameAt(directory_, source, directory_, destination, RenameMode::create_only);
    if (renamed != 0) {
      throw SystemError{"Activate proxy authority"};
    }
  }

  bool PreparedAuthority::savePrevious(const char* source, const Filename& destination) const {
    [[tbc::unsafe("savePrevious' precondition: source and destination are NUL-terminated")]] const auto renamed = renameAt(directory_, source, directory_, destination.data(), RenameMode::create_only);
    if (renamed == 0) {
      return true;
    }

    if (sys::lastError() == ENOENT) {
      return false;
    }

    throw SystemError{"Preserve previous proxy authority"};
  }

  void PreparedAuthority::restore(const Filename& temporary, const char* canonical) const noexcept {
    [[tbc::unsafe("restore's precondition: temporary and canonical are NUL-terminated")]] const auto renamed = renameAt(directory_, canonical, directory_, temporary.data(), RenameMode::replace);
    if (renamed != 0) {
      renameFailed("roll back", canonical, sys::lastError());
    }
  }

  void PreparedAuthority::restorePrevious(const Filename& previous, const char* canonical) const noexcept {
    [[tbc::unsafe("restorePrevious' precondition: previous and canonical are NUL-terminated")]] const auto renamed = renameAt(directory_, previous.data(), directory_, canonical, RenameMode::replace);
    if (renamed != 0) {
      renameFailed("restore", canonical, sys::lastError());
    }
  }

  Service::Service(ConcurrentMemory& memory, const TlsLibrary& library, const Paths& paths, TrustCommandRunner& executor, Destination destination) noexcept
      : memory_(memory),
        library_(library),
        paths_(paths),
        executor_(executor),
        destination_(std::move(destination)) {}

  Inspection Service::inspect() const noexcept {
    return proxy_trust::inspect(memory_, library_, paths_, destination_);
  }

  Record Service::install(const ds::Option<Record>& previous, bool force_rotation) {
    TELAR_TRACE("proxy.installSystemTrust");
    if (destination_.store.view().empty()) {
      throw std::invalid_argument{"Home directory unavailable for proxy trust"};
    }

    if (previous) {
      validateTarget(*previous, destination_);
    }

    const auto directory = paths_.prepare();
    PreparedAuthority prepared{memory_, library_, directory.get(), AuthorityPreparation{.force_rotation = force_rotation}};
    const auto certificate = paths_.file(prepared.certificateName());
    Record replacement;

    replacement.backend = destination_.backend;
    replacement.fingerprint = prepared.authority().fingerprint();
    replacement.store = destination_.store;
    installAuthority(certificate);

    try {
      if (previous && previous->fingerprint != replacement.fingerprint && previous->backend != Backend::update_ca_certificates) {
        remove(*previous);
      }

      prepared.activate();
      replacement.write(memory_, directory.get());
      prepared.commit();
    } catch (...) {
      try {
        remove(replacement);
      } catch (const std::exception& error) {
        notice({"telar proxy trust: could not remove partially installed authority: ", error.what(), "\n"});
      }

      throw;
    }

    return replacement;
  }

  void Service::uninstall(const Record& record) {
    TELAR_TRACE("proxy.removeSystemTrust");
    validateTarget(record, destination_);
    const auto directory = paths_.open();
    if (!directory) {
      throw SystemError{"Proxy trust record disappeared", ENOENT};
    }

    remove(record);
    [[tbc::unsafe("Record::filename views a string literal, which a NUL ends")]] const bool removed = ::unlinkat(directory.get(), Record::filename.data(), 0) == 0;
    if (!removed) {
      throw SystemError{"Remove proxy trust record"};
    }
  }

  ds::Option<Record> Service::rotateIfNeeded() {
    const auto current = inspect();
    if (current.status != Status::stale || !current.record) {
      return ds::none;
    }

    if (destination_.backend != Backend::macos) {
      return ds::none;
    }

    return install(current.record);
  }

  void Service::installAuthority(std::string_view certificate) {
    switch (destination_.backend) {
    case Backend::macos:
      executor_.run(ds::Array{std::string_view{"/usr/bin/security"}, "add-trusted-cert", "-r", "trustRoot", "-k", destination_.store.view(), certificate});
      break;
    case Backend::update_ca_certificates:
      executor_.run(ds::Array{std::string_view{"/usr/bin/sudo"}, "--", "/usr/bin/install", "-m", "0644", certificate, destination_.store.view()});
      executor_.run(ds::Array<std::string_view, 3>{"/usr/bin/sudo", "--", "/usr/sbin/update-ca-certificates"});
      break;
    case Backend::trust:
      executor_.run(ds::Array{std::string_view{"/usr/bin/sudo"}, "--", "/usr/bin/trust", "anchor", certificate});
      break;
    }
  }

  void Service::remove(const Record& record) {
    switch (record.backend) {
    case Backend::macos:
      executor_.run(ds::Array{std::string_view{"/usr/bin/security"}, "delete-certificate", "-t", "-Z", std::string_view{record.fingerprint.data(), record.fingerprint.size()}, record.store.view()});
      break;
    case Backend::update_ca_certificates:
      executor_.run(ds::Array{std::string_view{"/usr/bin/sudo"}, "--", "/usr/bin/rm", "-f", record.store.view()});
      executor_.run(ds::Array<std::string_view, 3>{"/usr/bin/sudo", "--", "/usr/sbin/update-ca-certificates"});
      break;
    case Backend::trust:
      executor_.run(ds::Array{std::string_view{"/usr/bin/sudo"}, "--", "/usr/bin/trust", "anchor", "--remove", record.store.view()});
      break;
    }
  }

}

// The parentheses keep each name from expanding as the macro the body calls.
void(OPENSSL_free)(void* pointer) {
  [[tbc::unsafe("OPENSSL_free's precondition: pointer is null, which CRYPTO_free ignores, or memory OpenSSL handed to the caller and not yet freed")]] {
    OPENSSL_free(pointer);
  }
}

long(SSL_CTX_set1_verify_cert_store)(SSL_CTX* context, X509_STORE* store) {
  [[tbc::unsafe("SSL_CTX_ctrl returns 0 for a null context; otherwise it frees the context's old store and takes a reference on store, or stores none when it is null, and the macro's cast only carries store through ctrl's untyped argument, which OpenSSL reads back as an X509_STORE")]] {
    return SSL_CTX_set1_verify_cert_store(context, store);
  }
}

long(SSL_CTX_set_max_proto_version)(SSL_CTX* context, int version) {
  [[tbc::unsafe("SSL_CTX_ctrl returns 0 for a null context, and stores version only after checking it against the context's method")]] {
    return SSL_CTX_set_max_proto_version(context, version);
  }
}

long(SSL_CTX_set_min_proto_version)(SSL_CTX* context, int version) {
  [[tbc::unsafe("SSL_CTX_ctrl returns 0 for a null context, and stores version only after checking it against the context's method")]] {
    return SSL_CTX_set_min_proto_version(context, version);
  }
}

long(SSL_CTX_set_mode)(SSL_CTX* context, long mode) {
  [[tbc::unsafe("SSL_CTX_ctrl returns 0 for a null context, and otherwise ORs mode into the context's flags")]] {
    return SSL_CTX_set_mode(context, mode);
  }
}

long(SSL_CTX_set_session_cache_mode)(SSL_CTX* context, long mode) {
  [[tbc::unsafe("SSL_CTX_ctrl returns 0 for a null context, and otherwise stores mode in the context")]] {
    return SSL_CTX_set_session_cache_mode(context, mode);
  }
}

long(SSL_add1_chain_cert)(SSL* ssl, X509* certificate) {
  [[tbc::unsafe("SSL_add1_chain_cert's precondition: certificate is a live X509, on which SSL_ctrl takes its own reference before the chain stores it, and SSL_ctrl returns 0 for a null ssl; the macro's cast only carries certificate through ctrl's untyped argument")]] {
    return SSL_add1_chain_cert(ssl, certificate);
  }
}

void*(SSL_get_app_data)(const SSL* ssl) {
  [[tbc::unsafe("SSL_get_app_data's precondition: ssl is a live SSL, whose data slot SSL_get_ex_data reads")]] {
    return SSL_get_app_data(ssl);
  }
}

int(SSL_set_app_data)(SSL* ssl, void* data) {
  [[tbc::unsafe("SSL_set_app_data's precondition: ssl is a live SSL, whose data slot SSL_set_ex_data writes; the macro's cast to char* only carries data, which OpenSSL stores and never reads through")]] {
    return SSL_set_app_data(ssl, data);
  }
}

long(SSL_set_tlsext_host_name)(SSL* ssl, const char* name) {
  [[tbc::unsafe("SSL_set_tlsext_host_name's precondition: name is null, which clears the name, or a NUL-terminated string, which SSL_ctrl measures and copies; SSL_ctrl returns 0 for a null ssl")]] {
    return SSL_set_tlsext_host_name(ssl, name);
  }
}

int(sk_X509_OBJECT_num)(const stack_st_X509_OBJECT* objects) {
  // OpenSSL's stack macros call the type checks they mark unused.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wused-but-marked-unused"
  [[tbc::unsafe("OPENSSL_sk_num returns -1 for a null list and otherwise reads its count")]] {
    return sk_X509_OBJECT_num(objects);
  }
#pragma clang diagnostic pop
}

X509_OBJECT*(sk_X509_OBJECT_value)(const stack_st_X509_OBJECT* objects, int index) {
  // OpenSSL's stack macros call the type checks they mark unused.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wused-but-marked-unused"
  [[tbc::unsafe("OPENSSL_sk_value returns null for a null list or an index outside it, and a STACK_OF(X509_OBJECT) holds only X509_OBJECT pointers, so the cast from void* restores the element's type")]] {
    return sk_X509_OBJECT_value(objects, index);
  }
#pragma clang diagnostic pop
}
