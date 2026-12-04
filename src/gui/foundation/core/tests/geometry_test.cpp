#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

import std;
import telar.testing;
import telar.gui.foundation.core;

namespace {

  using telar::gui::CellMetrics;
  using telar::gui::Configuration;
  using telar::gui::Viewport;
  using telar::gui::WindowGeometry;
  using telar::testing::check;

  constexpr Viewport viewport{.width = 1440, .height = 900};

  // Nothing but the sidebar and the bottom bar paints the window's bottom-left corner, so the bar
  // starts where the sidebar ends: at the window's edge on a rail.
  void statusBarMeetsTheSidebar() {
    Configuration configuration;

    for (const bool visible : {true, false}) {
      configuration.sidebar_visible = visible;
      const auto geometry = WindowGeometry::measure(configuration, viewport, CellMetrics{});

      check(geometry.rail == !visible, "a hidden sidebar must leave a rail");
      check(geometry.status.x == geometry.sidebar.x + geometry.sidebar.width, "the bottom bar must start where the sidebar ends");
      check(geometry.status.x + geometry.status.width == static_cast<float>(viewport.width), "the bottom bar must reach the window's right edge");
    }
  }

  const telar::testing::Case case_status_bar_meets_the_sidebar{"geometry.status_bar_meets_the_sidebar", statusBarMeetsTheSidebar};

}
