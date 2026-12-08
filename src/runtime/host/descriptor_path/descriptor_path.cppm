export module telar.runtime.host.descriptor_path;

import std;
import telar.sys.posix;
import telar.base.ds;

export {
  namespace telar::runtime {

    ds::Array<char, PATH_MAX> descriptorPath(int descriptor);

  }
}
