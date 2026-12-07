#include "scrollback.hpp"
#include "testing.hpp"

namespace {

  using telar::terminal::Scrollback;

  TEST(Scrollback, trimDropsOldestLines) {
    Scrollback scrollback{budget(64)};
    fill(scrollback, 12);
    scrollback.trim(16);
    EXPECT_EQ(scrollback.size(), 4);
  }

  // The line under the cursor survives a trim.
  TEST(Scrollback, trimKeepsCursorLine) {
    Scrollback pinned{budget(64)};
    fill(pinned, 12);
    pinned.pinCursor(11);
    pinned.trim(16);
    EXPECT_TRUE(pinned.holds(11));
    EXPECT_EQ(pinned.pinned(), 11);
  }

  TEST(Scrollback, appendCountsBytes) {
    Scrollback scrollback{budget(64)};
    fill(scrollback, 1);
    EXPECT_EQ(scrollback.size(), 1);
  }

}
