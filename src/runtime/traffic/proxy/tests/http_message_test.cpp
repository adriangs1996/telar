#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <zstd.h>

import std;
import telar.base.memory.allocators;
import telar.testing;
import telar.testing.test_memory;
import telar.testing.test_byte_stream;
import telar.runtime.traffic.http.message;
import telar.runtime.traffic.proxy.runtime.intercepted_relay;
import telar.runtime.traffic.http.content;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  template <typename Function>
  void fails(Function&& function) {
    bool failed = false;

    try {
      function();
    } catch (const std::exception&) {
      failed = true;
    }

    check(failed);
  }

  void content(Memory& memory) {
    HttpContentCodec codec{memory};
    const ds::Array<std::uint8_t, 11> payload{'b', 'i', 0, 'n', 'a', 'r', 'y', '\r', '\n', 255, 1};
    constexpr std::size_t limit = 1024;

    for (const std::string_view coding : {"", "identity", "gzip", "deflate", "br", "zstd", "gzip, br", "zstd, gzip", "identity, gzip"}) {
      const auto encoded = codec.encode(payload, coding, limit);
      const auto decoded = codec.decode(encoded.bytes(), coding, limit);

      check(decoded.decoded && !decoded.failed && !decoded.truncated && std::ranges::equal(decoded.bytes(), payload));
      fails([&] {
        codec.decode(encoded.bytes(), coding, payload.size() - 1);
      });

      const auto exact = codec.decode(encoded.bytes(), coding, payload.size());

      check(std::ranges::equal(exact.bytes(), payload));
      const auto empty = codec.encode({}, coding, limit);

      check(codec.decode(empty.bytes(), coding, limit).size == 0);
      if (coding.empty() || coding == "identity") {
        continue;
      }

      fails([&] {
        codec.decode(encoded.bytes().first(encoded.size - 1), coding, limit);
      });

      std::vector<std::uint8_t> trailing(encoded.bytes().begin(), encoded.bytes().end());

      trailing.push_back(0);
      fails([&] {
        codec.decode(trailing, coding, limit);
      });
    }

    for (const std::string_view coding : {"gzip", "deflate", "zstd"}) {
      const auto encoded = codec.encode(payload, coding, limit);
      std::vector<std::uint8_t> corrupt(encoded.bytes().begin(), encoded.bytes().end());

      corrupt.back() ^= 1;
      fails([&] {
        codec.decode(corrupt, coding, limit);
      });
    }

    for (const std::string_view coding : {"gzip", "zstd"}) {
      const auto encoded = codec.encode(payload, coding, limit);
      std::vector<std::uint8_t> members(encoded.bytes().begin(), encoded.bytes().end());

      members.insert(members.end(), encoded.bytes().begin(), encoded.bytes().end());
      const auto decoded = codec.decode(members, coding, limit);

      check(decoded.size == payload.size() * 2 && std::ranges::equal(decoded.bytes().first(payload.size()), payload) && std::ranges::equal(decoded.bytes().last(payload.size()), payload));
    }

    for (const std::string_view coding : {"unknown", "gzip,", ",gzip", "gzip, br, gzip"}) {
      fails([&] {
        codec.decode(payload, coding, limit);
      });

      fails([&] {
        codec.encode(payload, coding, limit);
      });
    }

    fails([&] {
      codec.decode(payload, "", 0);
    });

    fails([&] {
      codec.encode(payload, "gzip", 1);
    });

    BudgetAllocator budget{memory, 4096};
    MemoryAdapter adapter{budget};
    Memory& limited = adapter;

    {
      HttpContentCodec bounded{limited};

      fails([&] {
        bounded.encode(payload, "gzip", limit);
      });

      fails([&] {
        bounded.decode(payload, "gzip", limit);
      });
    }

    check(budget.liveBytes() == 0);
  }

  auto text(std::span<const std::uint8_t> bytes) -> std::string_view {
    return {reinterpret_cast<const char*>(bytes.data()), bytes.size()};
  }

  struct BodyObserver {
    std::string head_bytes;
    std::vector<std::uint8_t> body;

    void headStarted() noexcept {}

    void head(std::string_view bytes) noexcept {
      head_bytes = bytes;
    }

    void payload(std::span<const std::uint8_t> bytes) noexcept {
      body.insert(body.end(), bytes.begin(), bytes.end());
    }

    void lineTooLong(Http1Line) noexcept {
      check(false);
    }
  };

  // One parser serves the strict codec and the lenient capture: it keeps unknown codings, and stops
  // at an empty element or a third coding, saying which.
  void contentCodings() {
    const auto gzip = ContentCodings::parse(" gzip ,BR");

    check(gzip.failure == ContentCodings::Failure::none && gzip.count == 2 && gzip.codings[0] == ContentCoding::gzip && gzip.codings[1] == ContentCoding::brotli);
    const auto unknown = ContentCodings::parse("bogus, zstd");

    check(unknown.failure == ContentCodings::Failure::none && unknown.codings[0] == ContentCoding::unknown && unknown.codings[1] == ContentCoding::zstd);
    check(ContentCodings::parse("gzip,,br").failure == ContentCodings::Failure::empty && ContentCodings::parse("").failure == ContentCodings::Failure::empty);
    const auto three = ContentCodings::parse("gzip, br, zstd");

    check(three.failure == ContentCodings::Failure::too_many && three.count == 2);
    check(ContentCodings::onlyIdentity("identity, Identity, identity") && !ContentCodings::onlyIdentity("identity, gzip") && !ContentCodings::onlyIdentity(""));
  }

  void messages(Memory& memory) {
    HttpMessage request{memory};
    const auto framing = request.readHttp1Head("POST /original HTTP/1.1\r\nHost: fixture.test\r\nContent-Length: 999\r\n\r\n");

    check(framing.framing.length == 999);
    request.target.assign("/edited");
    const ds::Array<std::uint8_t, 7> body{'a', 0, 'b', 'o', 'd', 'y', 255};

    request.body.clear();
    request.body.extend({body.begin(), body.end()});
    auto wire = request.serializeHttp1();

    check(text(wire).starts_with("POST /edited HTTP/1.1\r\n") && text(wire).contains("Content-Length: 7\r\n"));

    request.headers.set("Content-Encoding", "gzip");
    request.headers.append("X-Order", "first");
    request.headers.append("X-Order", "second");
    request.trailers.append("X-Checksum", "fixture");
    wire = request.serializeHttp1();
    check(text(wire).contains("Transfer-Encoding: chunked\r\n") && !text(wire).contains("Content-Length:") && text(wire).ends_with("0\r\nX-Checksum: fixture\r\n\r\n"));
    check(text(wire).contains("X-Order: first\r\nX-Order: second\r\n"));
    TestByteStream source, destination;

    source.input = std::string{text(wire)};
    source.read_limit = 1;
    destination.write_limit = 2;
    Http1MessageRelay relay;
    BodyObserver observer;

    for (unsigned step = 0; step < 4096 && relay.state() != Http1MessageRelay::State::complete; ++step) {
      relay.advance(source, destination, observer);
    }

    check(relay.state() == Http1MessageRelay::State::complete && destination.output == source.input);
    check(std::ranges::equal(HttpContentCodec{memory}.decode(observer.body, "gzip", 1024).bytes(), body));
    request.decodeBody(observer.body);
    check(std::ranges::equal(request.body, body));

    // An identity entity is not copied: the encoded body views the message's own, and decoding
    // the body, or part of it, into itself keeps those bytes.
    request.headers.set("Content-Encoding", "identity");
    const auto identity = request.encodeBody();

    check(!identity.storage && identity.bytes().data() == request.body.data() && identity.bytes().size() == body.size());
    request.decodeBody(request.body);
    check(std::ranges::equal(request.body, body));
    request.decodeBody(std::span{request.body}.subspan(2, 3));
    check(std::ranges::equal(request.body, std::span{body}.subspan(2, 3)));
    check(HttpContentCodec{memory}.decode(body, "", 1024).size == body.size());
    fails([&] {
      static_cast<void>(HttpContentCodec{memory}.decodeView(body, "identity", body.size() - 1));
    });

    request.body.clear();
    request.body.extend({body.begin(), body.end()});
    request.headers.set("Content-Encoding", "gzip");
    request.headers.set("X-Order", "merged");
    check(*request.headers.get("x-order") == "merged");
    request.headers.remove("X-Order");
    check(!request.headers.get("x-order"));

    for (const auto status : {100, 101, 204, 205, 304}) {
      HttpMessage response{memory, true};

      response.status = status;
      response.reason.assign("Fixture");
      response.headers.append("Content-Length", "123");
      response.body.clear();
      response.body.extend({body.begin(), body.end()});
      const auto output = response.serializeHttp1();

      check(text(output).ends_with("\r\n\r\n"));
      if (status == 304) {
        check(text(output).contains("Content-Length: 123\r\n"));
      } else if (status == 205) {
        check(text(output).contains("Content-Length: 0\r\n"));
      } else {
        check(!text(output).contains("Content-Length:"));
      }
    }

    HttpMessage head{memory, true};

    head.readHttp1Head("HTTP/1.1 200 OK\r\nContent-Length: 456\r\n\r\n", true);
    check(text(head.serializeHttp1()).contains("Content-Length: 456\r\n"));
    head.status = 204;
    check(!text(head.serializeHttp1()).contains("Content-Length:"));
    head.status = 205;
    check(text(head.serializeHttp1()).contains("Content-Length: 0\r\n"));

    HttpFields fields{memory};

    fields.append("X-Alias", "one");
    fields.append("X-Keep", "safe");
    fields.append("X-Alias", "two");
    fields.remove(fields.fields().front().name());
    check(fields.fields().size() == 1 && *fields.get("x-keep") == "safe");

    for (const std::string_view malformed : {
             "GET / HTTP/1.1\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
             "GET / HTTP/1.1\r\nHost : a\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a b\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\n folded: no\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: +0\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1_0\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\n\r\nsmuggled\r\n\r\n",
             "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n"
         }) {
      fails([&] {
        HttpMessage invalid{memory};

        invalid.readHttp1Head(malformed);
      });
    }

    fails([&] {
      request.headers.append("X-Bad", "value\r\nInjected: yes");
    });

    fails([&] {
      request.trailers.append("Content-Length", "1");
      request.serializeHttp1();
    });

    request.trailers.clear();
    request.method.assign("BAD METHOD");
    fails([&] {
      request.serializeHttp1();
    });

    request.method.assign("POST");
    request.version = HttpVersion::http2;
    fails([&] {
      request.serializeHttp1();
    });
  }

  const telar::testing::Case case_content{
      "http_message.content",
      [] {
        telar::testing::TestMemory adapter;
        Memory& memory = adapter;

        content(memory);
      },
  };
  const telar::testing::Case case_content_codings{
      "http_message.content_codings",
      [] {
        contentCodings();
      },
  };
  const telar::testing::Case case_messages{
      "http_message.messages",
      [] {
        telar::testing::TestMemory adapter;
        Memory& memory = adapter;

        messages(memory);
      },
  };

}
