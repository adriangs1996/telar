#pragma once

#ifndef TELAR_DIAGNOSTICS
#define TELAR_DIAGNOSTICS TELAR_DEBUG
#endif

#if TELAR_DIAGNOSTICS
#define TELAR_DIAGNOSTIC(...) __VA_ARGS__ // NOLINT(cppcoreguidelines-macro-usage): the code compiles only in builds with diagnostics
#else
#define TELAR_DIAGNOSTIC(...) static_cast<void>(0) // NOLINT(cppcoreguidelines-macro-usage): the code compiles only in builds with diagnostics
#endif

// assert for module units, which <cassert>'s macro does not reach through an import. Active unless
// NDEBUG, as assert is; a failure traps with the condition as its reason.
#ifdef NDEBUG
#define TELAR_ASSERT(...) static_cast<void>(0)
#else
#define TELAR_ASSERT(...) ((__VA_ARGS__) ? static_cast<void>(0) : __builtin_verbose_trap("telar assertion", #__VA_ARGS__))
#endif

// A precondition a safe API keeps in every build, as Rust's indexing and unwrap panic in release: a
// failure traps with the condition as its reason, so a caller that breaks it stops instead of
// reaching undefined behavior.
#define TELAR_CHECK(...) ((__VA_ARGS__) ? static_cast<void>(0) : __builtin_verbose_trap("telar check", #__VA_ARGS__)) // NOLINT(cppcoreguidelines-macro-usage): the condition is spelled in the trap's reason
