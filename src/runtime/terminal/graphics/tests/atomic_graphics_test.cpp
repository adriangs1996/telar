#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

import std;
import telar.base.text;
import telar.platform.primitives;
import telar.testing;
import telar.runtime.terminal.graphics.pane_media;
import telar.runtime.terminal.graphics.pane_media.file_input;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  std::span<const std::uint8_t> atomicBytes(std::string_view text) {
    return {reinterpret_cast<const std::uint8_t*>(text.data()), text.size()};
  }

  std::string atomicFrame(std::string_view name, unsigned image = 1, unsigned placement = 2, bool wrapped = false) {
    const auto frame = std::string{AtomicFrame::prefix} + "a=T,t=s,f=32,s=2,v=3,i=" + std::to_string(image) + ",p=" + std::to_string(placement) + ",C=1,q=2;" + std::string{name} + std::string{AtomicFrame::suffix};

    return wrapped ? std::string{AtomicFrame::cursor_save} + frame + std::string{AtomicFrame::cursor_restore} : frame;
  }

  struct AtomicSourceFixture final : AtomicFrameSource {
    explicit AtomicSourceFixture(std::set<std::string> available = {})
        : names(std::move(available)) {}

    std::set<std::string> names{};
    std::vector<std::string> probes{};
    std::vector<std::string> released{};

    bool available(const AtomicFrameResource& resource) override {
      probes.emplace_back(resource.encoded_name);
      return resource.byte_count <= resource.limit && names.contains(std::string{resource.encoded_name});
    }

    void release(const AtomicFrameResource& resource) override {
      released.emplace_back(resource.encoded_name);
    }
  };

  struct AtomicSinkFixture final : AtomicFrameSink {
    std::string output_bytes{};
    std::vector<std::string> frames{};
    bool accept = false;

    void output(std::span<const std::uint8_t> bytes) override {
      output_bytes.append(reinterpret_cast<const char*>(bytes.data()), bytes.size());
    }

    bool atomicFrame(const AtomicFrameView& frame) override {
      check(frame.command_start < frame.command_end && frame.command_end <= frame.bytes.size());
      frames.emplace_back(frame.encoded_name);
      return accept;
    }
  };

  void testAtomicParsing() {
    const std::string control = "a=T,t=s,f=32,s=2,v=3,i=1,p=2,C=1,q=2";
    const auto parsed = AtomicFrameControl::parse(control);

    check(parsed && parsed->byte_count == 24 && parsed->key == AtomicFrameKey{1, 2});
    check(AtomicFrameControl::parse("q=2,C=1,p=2,i=1,v=3,s=2,f=24,t=f,a=T")->byte_count == 18);
    for (const auto extra : {",m=0", ",S=24", ",O=0", ",z=1", ",c=1", ",x=0", ",a=T", ",t=s", ",f=32", ",s=2", ",v=3", ",i=1", ",p=2", ",C=1", ",q=2", ","}) {
      check(!AtomicFrameControl::parse(control + extra));
    }

    for (const auto rejected : {"a=t,t=s,f=32,s=2,v=3,i=1,p=2,C=1,q=2", "a=T,t=s,f=100,s=2,v=3,i=1,p=2,C=1,q=2", "a=T,t=s,f=32,s=2,v=3,i=1,p=0,C=1,q=2", "a=T,t=s,f=32,s=2,v=3,i=1,p=2,C=0,q=2", "a=T,t=s,f=32,s=2,v=3,i=1,p=2,C=1,q=1", "a=T,t=s,f=32,s=4294967295,v=4294967295,i=1,p=2,C=1,q=2"}) {
      check(!AtomicFrameControl::parse(rejected));
    }

    for (const bool wrapped : {false, true}) {
      const auto frame = atomicFrame("first", 1, 2, wrapped);
      const auto parsed_frame = AtomicFrame::at(frame, 0);

      check(parsed_frame && parsed_frame->end == frame.size() && parsed_frame->cursor_wrapped == wrapped);
      check(parsed_frame->encoded_name == "first" && parsed_frame->control.byte_count == 24);
      check(frame.substr(parsed_frame->command_start, 3) == "\x1b_G");
      for (std::size_t cut = 0; cut < frame.size(); ++cut) {
        check(!AtomicFrame::at(std::string_view{frame}.substr(0, cut), 0));
      }

      const auto found = AtomicFrame::find("prefix" + frame + "suffix", 0);

      check(found && found->start == 6 && found->end == 6 + frame.size());
    }
  }

  void testAtomicSelection() {
    const auto first = atomicFrame("first");
    const auto second = atomicFrame("second", 9, 2);
    const auto newest = atomicFrame("newest");
    AtomicSourceFixture source{std::set<std::string>{"first", "second", "newest"}};
    AtomicSinkFixture sink;
    auto statistics = AtomicFrameFilter::feed(atomicBytes("before" + first + second + newest + "after"), 24, source, sink);

    check(sink.output_bytes == "before" + second + newest + "after");
    check(source.released == std::vector<std::string>{"first"});
    check(sink.frames == std::vector<std::string>{"second", "newest"});
    check(statistics.discarded == 1 && statistics.forwarded == 2 && statistics.unavailable == 0);

    source = AtomicSourceFixture{std::set<std::string>{"first", "second"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(first + newest), 24, source, sink);
    check(sink.output_bytes == first);
    check(source.released == std::vector<std::string>{"newest"} && statistics.discarded == 1);

    source = AtomicSourceFixture{};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(first + newest), 24, source, sink);
    check(sink.output_bytes.empty() && source.released.size() == 2 && statistics.unavailable == 2);

    source = AtomicSourceFixture{std::set<std::string>{"first", "newest"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(first + "separator" + newest), 24, source, sink);
    check(sink.output_bytes == first + "separator" + newest && statistics.forwarded == 2 && source.released.empty());

    source = AtomicSourceFixture{std::set<std::string>{"first", "newest"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(atomicFrame("first", 1, 2, true) + newest), 24, source, sink);
    check(sink.output_bytes == std::string{AtomicFrame::cursor_save} + newest && statistics.discarded == 1);
  }

  void testAtomicBoundsAndTransport() {
    std::string group;

    for (unsigned index = 0; index < 9; ++index) {
      group += atomicFrame(std::to_string(index));
    }

    AtomicSourceFixture source{std::set<std::string>{"0"}};
    AtomicSinkFixture sink;
    auto statistics = AtomicFrameFilter::feed(atomicBytes(group), 24, source, sink);

    check(sink.output_bytes.empty() && source.probes.size() == 8 && statistics.unavailable == 9);

    group.clear();
    for (unsigned image = 1; image <= 257; ++image) {
      group += atomicFrame("same", image);
    }

    source = AtomicSourceFixture{std::set<std::string>{"same"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(group), 24, source, sink);
    check(sink.output_bytes == group && source.probes.empty() && source.released.empty() && statistics.forwarded == 0);

    const auto frame = atomicFrame("same");

    source = AtomicSourceFixture{std::set<std::string>{"same"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(frame), 23, source, sink);
    check(statistics.unavailable == 1 && sink.output_bytes.empty());

    source = AtomicSourceFixture{std::set<std::string>{"same"}};
    sink = {};
    sink.accept = true;
    statistics = AtomicFrameFilter::feed(atomicBytes(frame), 24, source, sink);
    check(statistics.direct == 1 && statistics.forwarded == 1 && statistics.file == 0 && sink.output_bytes.empty());

    auto file = frame;

    file.replace(file.find("t=s"), 3, "t=f");
    source = AtomicSourceFixture{std::set<std::string>{"same"}};
    sink = {};
    statistics = AtomicFrameFilter::feed(atomicBytes(file), 24, source, sink);
    check(statistics.unavailable == 1 && statistics.forwarded == 0 && sink.output_bytes.empty());
    sink = {};
    sink.accept = true;
    statistics = AtomicFrameFilter::feed(atomicBytes(file), 24, source, sink);
    check(statistics.file == 1 && statistics.direct == 1 && statistics.forwarded == 1);
  }

  std::string encodedName(std::string_view name) {
    std::string encoded((name.size() + 2) / 3 * 4, '\0');

    check(base64::encode(atomicBytes(name), encoded) == encoded.size());
    return encoded;
  }

  void testAtomicResources() {
    ds::Array<char, 64> path;

    std::strcpy(path.dataMut(), "/tmp/telar-atomic-file-XXXXXX");
    FileDescriptor file{::mkstemp(path.dataMut())};

    check(file && ::ftruncate(file.get(), 8) == 0);
    const auto encoded = encodedName(path.data());
    const AtomicFrameResource resource{encoded, 8, 8, GraphicsInputMedium::file};

    check(GraphicsFrameSource::available(resource));
    check(!GraphicsFrameSource::available({encoded, 9, 9, GraphicsInputMedium::file}));
    check(!GraphicsFrameSource::available({encoded, 8, 7, GraphicsInputMedium::file}));
    GraphicsFrameSource::release(resource);
    check(std::filesystem::exists(path.data()));

    const auto symlink = std::string{path.data()} + ".symlink";
    const auto pipe = std::string{path.data()} + ".pipe";

    std::filesystem::create_symlink(path.data(), symlink);
    check(::mkfifo(pipe.c_str(), 0600) == 0);
    for (const auto& name : {symlink, pipe, std::string{"relative-file"}}) {
      const auto encoded = encodedName(name);

      check(!GraphicsFrameSource::available({encoded, 1, 8, GraphicsInputMedium::file}));
    }

    std::filesystem::remove(symlink);
    std::filesystem::remove(pipe);
    std::filesystem::remove(path.data());

    ds::Array<char, 32> shared_name;

    std::snprintf(shared_name.dataMut(), shared_name.size(), "/tlratom%08x%08x", ::arc4random(), ::arc4random());
    FileDescriptor shared{::shm_open(shared_name.data(), O_CREAT | O_EXCL | O_RDWR, 0600)};

    // As large as the upload: available refuses a smaller object, which only macOS's page
    // rounding of shared memory sizes would hide.
    check(shared && ::ftruncate(shared.get(), 16) == 0);
    const auto encoded_shared = encodedName(shared_name.data());
    const AtomicFrameResource shared_resource{encoded_shared, 16, 16, GraphicsInputMedium::shared_memory};

    check(GraphicsFrameSource::available(shared_resource));
    GraphicsFrameSource::release(shared_resource);
    check(!GraphicsFrameSource::available(shared_resource));

    ds::Array<std::uint8_t, 4> decoded;

    check(decodeGraphicsName("YWJj", decoded.viewMut()) != nullptr && std::strcmp(reinterpret_cast<const char*>(decoded.dataMut()), "abc") == 0);
    for (const auto invalid : {"", "AAAA", "YWJjZA==", "YWJj!"}) {
      check(decodeGraphicsName(invalid, decoded.viewMut()) == nullptr);
    }
  }

  // Output that looks like an atomic frame but is not one is the program's output: it
  // passes through byte for byte and no frame is taken from it.
  void testMalformedEnvelopePassthrough() {
    const std::string control = "a=T,t=s,f=32,s=2,v=3,i=1,p=2,C=1,q=2";

    for (const auto& frame : {
             std::string{AtomicFrame::prefix} + control + std::string{AtomicFrame::suffix},
             std::string{AtomicFrame::prefix} + control + ";" + std::string{AtomicFrame::suffix},
             std::string{AtomicFrame::prefix} + "a=T,t=s,f=100,s=2,v=3,i=1,p=2,C=1,q=2;first" + std::string{AtomicFrame::suffix},
         }) {
      const auto input = "before" + frame + "after";
      AtomicSourceFixture source{std::set<std::string>{"first"}};
      AtomicSinkFixture sink;

      sink.accept = true;
      AtomicFrameFilter::feed(atomicBytes(input), 24, source, sink);
      check(sink.output_bytes == input);
      check(sink.frames.empty());
    }
  }

  const telar::testing::Case case_atomic_parsing{"atomic_graphics.atomic_parsing", testAtomicParsing};
  const telar::testing::Case case_atomic_selection{"atomic_graphics.atomic_selection", testAtomicSelection};
  const telar::testing::Case case_atomic_bounds_and_transport{"atomic_graphics.atomic_bounds_and_transport", testAtomicBoundsAndTransport};
  const telar::testing::Case case_atomic_resources{"atomic_graphics.atomic_resources", testAtomicResources};
  const telar::testing::Case case_malformed_envelope_passthrough{"atomic_graphics.malformed_envelope_passthrough", testMalformedEnvelopePassthrough};

}
