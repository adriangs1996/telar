module telar.runtime.resources.review.open;

import telar.base.text.json;

namespace telar::runtime::resources::review {

  void Open::opening(ReviewRequest& asked, const telar::NvimReview& request) {
    asked.text.assign(R"({"op":"open","source":)");
    appendJsonText(asked.text, request.source);
    asked.text.append(R"(,"path":)");
    appendJsonText(asked.text, request.path);
    asked.text.push('}');
  }

}
