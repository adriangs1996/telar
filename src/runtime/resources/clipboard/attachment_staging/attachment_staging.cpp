module telar.runtime.resources.clipboard.attachment_staging;

import telar.platform.fs;
import telar.sys.posix;
import telar.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::resources::clipboard {

  namespace {

    constexpr ds::Array<Byte, 8> png_signature{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};

    // RFC 9562's version 4 UUID: random bytes but for the version in the high nibble of byte 6
    // and the variant in the two high bits of byte 8.
    constexpr std::size_t uuid_random_bytes = 16;
    constexpr std::size_t uuid_version_byte = 6;
    constexpr std::size_t uuid_variant_byte = 8;
    constexpr unsigned low_nibble = 0x0fU;
    constexpr unsigned uuid_version_4 = 0x40U;
    constexpr unsigned uuid_variant_keep = 0x3fU;
    constexpr unsigned uuid_variant_rfc = 0x80U;

    // A random version 4 UUID, in its canonical spelling, at `output`.
    void randomUuid(std::span<char> output) noexcept {
      constexpr std::string_view digits = "0123456789abcdef";
      constexpr ds::Array<std::size_t, 4> dashes{8, 13, 18, 23};
      ds::Array<std::uint8_t, uuid_random_bytes> bytes{};

      randomBytes(std::as_writable_bytes(bytes.viewMut()));
      bytes.atMut(uuid_version_byte) = static_cast<std::uint8_t>((bytes[uuid_version_byte] & low_nibble) | uuid_version_4);
      bytes.atMut(uuid_variant_byte) = static_cast<std::uint8_t>((bytes[uuid_variant_byte] & uuid_variant_keep) | uuid_variant_rfc);

      std::size_t nibble = 0;

      for (std::size_t index = 0; index < output.size(); ++index) {
        if (std::ranges::find(dashes, index) != dashes.end()) {
          output[index] = '-';
          continue;
        }

        const auto byte = bytes[nibble / 2];

        output[index] = digits[nibble % 2 == 0 ? byte >> 4U : byte & low_nibble];
        ++nibble;
      }
    }

  }

  AttachmentStaging::AttachmentStaging(std::string_view directory) noexcept {
    if (directory.empty() || directory.front() != '/' || directory.size() >= directory_path_.size() - name_bytes - 1 || directory.contains('\0')) {
      return;
    }

    std::ranges::copy(directory, directory_path_.viewMut().begin());
    directory_length_ = directory.size();
    [[tbc::unsafe("directory_path_ starts zeroed and holds the directory, checked above to hold no NUL and to leave room, so it is terminated")]] {
      directory_.reset(telarOpenDirectoryNoFollow(directory_path_.data()));
    }

    struct stat state{};
    constexpr mode_t reachable_by_others = 0077;
    [[tbc::unsafe("fstat fills state, a struct stat of this frame, from the descriptor directory_ owns, checked open first")]] const bool described = directory_ && ::fstat(directory_.get(), &state) == 0;
    if (!described || state.st_uid != ::geteuid() || (state.st_mode & reachable_by_others) != 0) {
      directory_.reset();
      directory_length_ = 0;
      return;
    }

    removeStale();
  }

  AttachmentStaging::~AttachmentStaging() {
    abandon();
    for (std::size_t index = 0; index < staged_count_; ++index) {
      [[tbc::unsafe("a staged name is a Name, whose last byte stays the NUL that ends it")]] {
        ::unlinkat(directory_.get(), staged_[(oldest_ + index) % retained].data(), 0);
      }
    }
  }

  void AttachmentStaging::stage(Clients& clients, std::uint64_t client_id, const StageAttachment& request) {
    expire(clients, Clock::now());
    auto& client = requireClient(clients, client_id);

    if (request.transfer_id == 0) {
      begin(client, request);
    } else if (owner_ != client.id || generation_ != client.generation || transfer_ != request.transfer_id || offset_ != request.offset || total_ != request.total_bytes) {
      throw RequestError{FailureCode::invalid_request, "Attachment transfer is absent, expired or out of sequence"};
    }

    const auto transfer = transfer_;

    append(request.bytes);
    if (offset_ < total_) {
      client.connection.send(AttachmentStaged{.request_id = request.request_id, .transfer_id = transfer, .received = offset_});
      return;
    }

    const auto received = offset_;
    const auto name = finish();
    ds::Array<char, path_bytes> path{};
    auto cursor = std::ranges::copy(std::string_view{directory_path_.data(), directory_length_}, path.viewMut().begin()).out;

    *cursor++ = '/';
    cursor = std::ranges::copy(name, cursor).out;
    client.connection.send(AttachmentStaged{.request_id = request.request_id, .transfer_id = transfer, .received = received, .path = {path.data(), static_cast<std::size_t>(cursor - path.viewMut().begin())}});
  }

  void AttachmentStaging::expire(const Clients& clients, Clock::time_point now) noexcept {
    if (owner_ == 0) {
      return;
    }

    const auto* client = clients.find(owner_);
    if (now >= expires_ || client == nullptr || client->generation != generation_ || client->connection.flags().closing) {
      abandon();
    }
  }

  void AttachmentStaging::begin(const ClientSession& client, const StageAttachment& request) {
    if (!directory_) {
      throw RequestError{FailureCode::internal, "This runtime has no private directory to stage images in"};
    }

    if (owner_ != 0) {
      throw RequestError{FailureCode::resource_limit, "Another image is being staged"};
    }

    if (!std::ranges::equal(request.bytes.first(std::min(request.bytes.size(), png_signature.size())), png_signature)) {
      throw RequestError{FailureCode::invalid_request, "A staged image is a PNG"};
    }

    name_ = {};
    std::ranges::copy(prefix, name_.viewMut().begin());
    randomUuid(name_.viewMut().subspan(prefix.size(), uuid_bytes));
    std::ranges::copy(extension, name_.viewMut().begin() + static_cast<std::ptrdiff_t>(prefix.size() + uuid_bytes));

    constexpr mode_t private_file = 0600;

    [[tbc::unsafe("name_ holds the prefix, the UUID and the extension and ends in the NUL of its last byte, and O_CREAT reads the mode passed after the flags")]] {
      file_.reset(::openat(directory_.get(), name_.data(), combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), private_file)); // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
    }

    if (!file_) {
      throw RequestError{FailureCode::internal, "Could not create the staged image"};
    }

    owner_ = client.id;
    generation_ = client.generation;
    transfer_ = request.request_id;
    offset_ = 0;
    total_ = request.total_bytes;
  }

  void AttachmentStaging::append(std::span<const Byte> bytes) {
    if (writeDescriptor(file_.get(), bytes) != 0) {
      abandon();
      throw RequestError{FailureCode::internal, "Could not write the staged image"};
    }

    offset_ += bytes.size();
    expires_ = Clock::now() + idle_timeout;
  }

  std::string_view AttachmentStaging::finish() noexcept {
    file_.reset();
    if (staged_count_ == retained) {
      [[tbc::unsafe("a staged name is a Name, whose last byte stays the NUL that ends it")]] {
        ::unlinkat(directory_.get(), staged_[oldest_].data(), 0);
      }

      oldest_ = (oldest_ + 1) % retained;
      --staged_count_;
    }

    staged_.atMut((oldest_ + staged_count_) % retained) = name_;
    ++staged_count_;
    abandon();

    return {name_.data(), name_bytes - 1};
  }

  void AttachmentStaging::abandon() noexcept {
    if (file_) {
      file_.reset();
      [[tbc::unsafe("name_ is a Name, whose last byte stays the NUL that ends it")]] {
        ::unlinkat(directory_.get(), name_.data(), 0);
      }
    }

    owner_ = 0;
    generation_ = 0;
    transfer_ = 0;
    offset_ = 0;
    total_ = 0;
  }

  void AttachmentStaging::removeStale() noexcept {
    try {
      DirectoryStream entries{directory_.get()};

      while (const auto* entry = entries.next()) {
        const std::string_view name{std::data(entry->d_name)};
        if (!name.starts_with(prefix) || !name.ends_with(extension)) {
          continue;
        }

        [[tbc::unsafe("readdir ends d_name with a NUL, and the entry lives until the stream's next read")]] {
          ::unlinkat(directory_.get(), std::data(entry->d_name), 0);
        }
      }
    } catch (...) { // NOLINT(bugprone-empty-catch): a stale image is removed with the directory's next runtime
    }
  }

}
