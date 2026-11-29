# The Lean model of tbc-core (formal/, docs/rust-parity.md): its proofs, which Lean checks as it
# builds them, and tbc-verify, the verified checker and the interpreter. Lake builds it; a machine
# without Lean's toolchain (elan) skips it and the tests that need it.
option(TBC_BUILD_FORMAL "Build formal/ with Lean's lake when it is found" ON)
if(TBC_BUILD_FORMAL)
  find_program(TBC_LAKE lake HINTS "$ENV{HOME}/.elan/bin" DOC "Lean's build tool, for formal/")
endif()
if(TBC_LAKE)
  set(TBC_VERIFY "${CMAKE_CURRENT_SOURCE_DIR}/formal/.lake/build/bin/tbc-verify")
  add_custom_target(tbc-verify ALL
    COMMAND "${TBC_LAKE}" build
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/formal"
    BYPRODUCTS "${TBC_VERIFY}"
    USES_TERMINAL
    VERBATIM)
endif()
