module;
#include <QtWebEngineCore/qwebengineurlrequestinfo.h>
#include <QtWebEngineCore/qwebengineurlrequestinterceptor.h>
#include <QtWebEngineQuick/qquickwebengineprofile.h>

// The web engine the window draws agents' HTML documents with: the profile their pages share and
// the guard of every request those pages make.
export module telar.gui.qt.webengine;

export {
  using ::QQuickWebEngineProfile;
  using ::QWebEngineUrlRequestInfo;
  using ::QWebEngineUrlRequestInterceptor;
}
