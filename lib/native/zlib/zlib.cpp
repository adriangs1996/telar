module;
#include <zlib.h>

module telar.native.zlib;

// The parentheses keep each name from expanding as the macro the body calls.
[[tbc::unsafe("the macro passes zlib its own version and sizeof(z_stream), which it checks, and the precondition makes the allocators zlib calls with the stream's opaque ones that take it")]] int(deflateInit2)(z_stream* stream, int level, int method, int window_bits, int memory_level, int strategy) { // NOLINT(readability-function-size): zlib's deflateInit2 signature, which importers call as the macro
  return deflateInit2(stream, level, method, window_bits, memory_level, strategy);
}

[[tbc::unsafe("the macro passes zlib its own version and sizeof(z_stream), which it checks, and the precondition makes the allocators zlib calls with the stream's opaque ones that take it")]] int(inflateInit)(z_stream* stream) {
  return inflateInit(stream);
}

[[tbc::unsafe("the macro passes zlib its own version and sizeof(z_stream), which it checks, and the precondition makes the allocators zlib calls with the stream's opaque ones that take it")]] int(inflateInit2)(z_stream* stream, int window_bits) {
  return inflateInit2(stream, window_bits);
}
