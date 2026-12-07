#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

import std;
import telar.runtime.core.tests.client_peer;
import telar.runtime.resources.clipboard.attachment_staging;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.testing;
import telar.testing.test_memory;
import telar.platform.fs;
import telar.platform.primitives;
import telar.wire.clipboard;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  constexpr std::array<Byte, 8> png_signature{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};

  std::vector<Byte> png(std::size_t size) {
    std::vector<Byte> bytes(size);

    std::ranges::copy(png_signature, bytes.begin());
    for (std::size_t index = png_signature.size(); index < size; ++index) {
      bytes[index] = static_cast<Byte>(index);
    }

    return bytes;
  }

  void rejected(auto&& action, FailureCode code) {
    try {
      action();
      check(false);
    } catch (const RequestError& error) {
      check(error.code() == code);
    }
  }

  std::vector<std::string> entries(std::string_view directory) {
    std::vector<std::string> names;

    for (const auto& entry : std::filesystem::directory_iterator{directory}) {
      names.push_back(entry.path().filename().string());
    }

    std::ranges::sort(names);
    return names;
  }

  bool exists(const std::string& path) {
    struct stat state{};

    return ::stat(path.c_str(), &state) == 0;
  }

  void touch(std::string_view directory, std::string_view name) {
    const std::string path = std::string{directory} + "/" + std::string{name};
    const FileDescriptor file{::open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic

    check(static_cast<bool>(file));
  }

  // An image whole in one chunk; the path it was staged at.
  std::string stageWhole(resources::clipboard::AttachmentStaging& staging, Clients& clients, ClientPeer& peer, std::uint64_t request, std::size_t size) {
    const auto bytes = png(size);

    staging.stage(clients, peer.session().id, {.request_id = request, .total_bytes = bytes.size(), .bytes = bytes});
    const auto staged = peer.receive<AttachmentStaged>();

    check(staged.request_id == request && staged.transfer_id == request && staged.received == bytes.size() && !staged.path.empty());
    return std::string{staged.path};
  }

  // An image arrives in chunks as a private file of its own, named for the agents that take a
  // pasted path, and what a runtime before left in the directory goes when this one starts.
  void stagesInChunks(ConcurrentMemory& memory) {
    const TemporaryDirectory directory{"/tmp/telar-attachments-XXXXXX"};

    touch(directory.path(), "telar-clipboard-stale.png");
    touch(directory.path(), "notes.txt");
    RuntimeModel model{memory};
    Clients clients{memory};
    ClientPeer first{memory, model, clients, ClientRole::interactive};
    ClientPeer other{memory, model, clients, ClientRole::interactive};
    resources::clipboard::AttachmentStaging staging{directory.path()};

    check(entries(directory.path()) == std::vector<std::string>{"notes.txt"});
    const auto bytes = png(attachment_chunk_bytes + 10);
    const auto head = std::span<const Byte>{bytes}.first(attachment_chunk_bytes);
    const auto tail = std::span<const Byte>{bytes}.subspan(attachment_chunk_bytes);

    staging.stage(clients, first.session().id, {.request_id = 1, .total_bytes = bytes.size(), .bytes = head});
    auto staged = first.receive<AttachmentStaged>();

    check(staged.request_id == 1 && staged.transfer_id == 1 && staged.received == head.size() && staged.path.empty());
    rejected([&] {
      staging.stage(clients, other.session().id, {.request_id = 2, .total_bytes = 16, .bytes = std::span<const Byte>{png(16)}});
    },
        FailureCode::resource_limit);
    rejected([&] {
      staging.stage(clients, other.session().id, {.request_id = 2, .transfer_id = 1, .offset = head.size(), .total_bytes = bytes.size(), .bytes = tail});
    },
        FailureCode::invalid_request);
    rejected([&] {
      staging.stage(clients, first.session().id, {.request_id = 2, .transfer_id = 1, .offset = 7, .total_bytes = bytes.size(), .bytes = tail});
    },
        FailureCode::invalid_request);
    staging.stage(clients, first.session().id, {.request_id = 3, .transfer_id = 1, .offset = head.size(), .total_bytes = bytes.size(), .bytes = tail});
    staged = first.receive<AttachmentStaged>();
    const std::string path{staged.path};
    const auto name = path.substr(path.rfind('/') + 1);

    check(staged.request_id == 3 && staged.transfer_id == 1 && staged.received == bytes.size());
    check(path.starts_with(std::string{directory.path()} + "/telar-clipboard-") && name.size() == resources::clipboard::AttachmentStaging::prefix.size() + 36 + 4 && name.ends_with(".png"));

    std::ifstream file{path, std::ios::binary};
    const std::vector<char> written{std::istreambuf_iterator<char>{file}, {}};
    struct stat state{};

    check(written.size() == bytes.size() && std::memcmp(written.data(), bytes.data(), bytes.size()) == 0);
    check(::stat(path.c_str(), &state) == 0 && (state.st_mode & 0777) == 0600);
    rejected([&] {
      staging.stage(clients, first.session().id, {.request_id = 4, .transfer_id = 1, .offset = bytes.size(), .total_bytes = bytes.size() + 1, .bytes = tail.first(1)});
    },
        FailureCode::invalid_request);

    const std::vector<Byte> text(16, Byte{'x'});

    rejected([&] {
      staging.stage(clients, first.session().id, {.request_id = 5, .total_bytes = text.size(), .bytes = text});
    },
        FailureCode::invalid_request);
  }

  // A transfer its owner abandons takes its file with it, and lets another client stage.
  void abandonedTransfers(ConcurrentMemory& memory) {
    const TemporaryDirectory directory{"/tmp/telar-attachments-XXXXXX"};
    RuntimeModel model{memory};
    Clients clients{memory};
    ClientPeer first{memory, model, clients, ClientRole::interactive};
    ClientPeer other{memory, model, clients, ClientRole::interactive};
    resources::clipboard::AttachmentStaging staging{directory.path()};
    const auto bytes = png(64);
    const auto head = std::span<const Byte>{bytes}.first(32);

    staging.stage(clients, first.session().id, {.request_id = 1, .total_bytes = bytes.size(), .bytes = head});
    first.receive<AttachmentStaged>();
    check(entries(directory.path()).size() == 1);
    staging.expire(clients, resources::clipboard::AttachmentStaging::Clock::now() + resources::clipboard::AttachmentStaging::idle_timeout + std::chrono::seconds{1});
    check(entries(directory.path()).empty());
    rejected([&] {
      staging.stage(clients, first.session().id, {.request_id = 2, .transfer_id = 1, .offset = head.size(), .total_bytes = bytes.size(), .bytes = std::span<const Byte>{bytes}.subspan(32)});
    },
        FailureCode::invalid_request);

    staging.stage(clients, first.session().id, {.request_id = 3, .total_bytes = bytes.size(), .bytes = head});
    first.receive<AttachmentStaged>();
    first.session().connection.flagsMut().closing = true;
    stageWhole(staging, clients, other, 4, 64);
    check(entries(directory.path()).size() == 1);
  }

  // The oldest image goes once the staging keeps as many as it may, and all go with it.
  void retainsTheLatest(ConcurrentMemory& memory) {
    const TemporaryDirectory directory{"/tmp/telar-attachments-XXXXXX"};
    RuntimeModel model{memory};
    Clients clients{memory};
    ClientPeer peer{memory, model, clients, ClientRole::interactive};
    std::vector<std::string> paths;

    {
      resources::clipboard::AttachmentStaging staging{directory.path()};

      for (std::uint64_t request = 1; request <= resources::clipboard::AttachmentStaging::retained + 1; ++request) {
        paths.push_back(stageWhole(staging, clients, peer, request, 32));
      }

      check(entries(directory.path()).size() == resources::clipboard::AttachmentStaging::retained);
      check(!exists(paths.front()) && exists(paths[1]) && exists(paths.back()));
    }

    check(entries(directory.path()).empty());
  }

  // Without a private directory nothing is staged.
  void refusesWithoutADirectory(ConcurrentMemory& memory) {
    const TemporaryDirectory directory{"/tmp/telar-attachments-XXXXXX"};
    RuntimeModel model{memory};
    Clients clients{memory};
    ClientPeer peer{memory, model, clients, ClientRole::interactive};
    const auto bytes = png(32);

    for (const std::string& path : {std::string{}, std::string{"relative"}, std::string{directory.path()} + "/absent"}) {
      resources::clipboard::AttachmentStaging staging{path};

      rejected([&] {
        staging.stage(clients, peer.session().id, {.request_id = 1, .total_bytes = bytes.size(), .bytes = bytes});
      },
          FailureCode::internal);
    }

    check(::chmod(directory.path().data(), 0755) == 0);
    resources::clipboard::AttachmentStaging shared{directory.path()};

    rejected([&] {
      shared.stage(clients, peer.session().id, {.request_id = 1, .total_bytes = bytes.size(), .bytes = bytes});
    },
        FailureCode::internal);
    check(::chmod(directory.path().data(), 0700) == 0);
  }

  void bounds() {
    std::array<Byte, 128> wire{};
    const std::array<Byte, 4> bytes{};

    for (const auto& request : {
             StageAttachment{.request_id = 1, .total_bytes = 0, .bytes = bytes},
             StageAttachment{.request_id = 1, .total_bytes = attachment_max_bytes + 1, .bytes = bytes},
             StageAttachment{.request_id = 1, .offset = 1, .total_bytes = 8, .bytes = bytes},
             StageAttachment{.request_id = 1, .transfer_id = 1, .offset = 6, .total_bytes = 8, .bytes = bytes},
             StageAttachment{.request_id = 1, .total_bytes = 8},
         }) {
      try {
        Codec::encode(request, wire);
        check(false);
      } catch (const EncodingError&) {
      }
    }
  }

  template <void (*Test)(ConcurrentMemory&)>
  void withMemory() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;

    Test(memory);
  }

  const telar::testing::Case case_chunks{"attachment_staging.chunks", withMemory<stagesInChunks>};
  const telar::testing::Case case_abandoned{"attachment_staging.abandoned", withMemory<abandonedTransfers>};
  const telar::testing::Case case_retained{"attachment_staging.retained", withMemory<retainsTheLatest>};
  const telar::testing::Case case_directory{"attachment_staging.directory", withMemory<refusesWithoutADirectory>};
  const telar::testing::Case case_bounds{"attachment_staging.bounds", bounds};

}
