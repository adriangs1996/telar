export module telar.gui.tests.assertions;

import std;
import telar.base.ds;

export namespace telar::gui::test {

  void require(bool condition, const char* message);

  template <typename Value>
  [[tbc::generic]] Value requireValue(ds::Option<Value> value, const char* message) {
    if (!value) {
      throw std::runtime_error{message};
    }

    return std::move(value.getMut());
  }

}
