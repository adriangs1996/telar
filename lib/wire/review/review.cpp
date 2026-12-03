module telar.wire.review;

import std;
import telar.wire.vocabulary;

namespace telar {

  void NvimCard::validate() const {
    if (size > max_size || offset > size || bytes.size() > size - offset || (size != 0 && bytes.empty())) {
      throw EncodingError{"Invalid card part"};
    }

    if (kind == ReviewSlotKind::hunk && size != 0) {
      throw EncodingError{"A hunk's header has no document"};
    }
  }

}
