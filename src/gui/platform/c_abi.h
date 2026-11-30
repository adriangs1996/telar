#pragma once

// A function C++ defines behind a C declaration does not unwind into its caller, which may be a C
// frame: C++ reads the declaration as noexcept, C, which has no exceptions, as it is written.
#ifdef __cplusplus
#define TELAR_GUI_NOEXCEPT noexcept // NOLINT(cppcoreguidelines-macro-usage): C reads the same declaration
#else
#define TELAR_GUI_NOEXCEPT
#endif
