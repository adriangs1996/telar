module telar.gui.tests.assertions;

import std;

namespace telar::gui::test {

  void require(bool condition, const char* message) {
    if (!condition) {
      throw std::runtime_error{message};
    }
  }

}
