module telar.runtime.resources.search.find_text;

import std;

namespace telar::runtime::resources::search {

  void FindText::run(TextSearch& search, const telar::FindText& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    search.find(request, context.cancellation(), reply);
  }

}
