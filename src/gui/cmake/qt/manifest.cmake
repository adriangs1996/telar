# Official source archives and security fixes. Update the complete set together.
set(TELAR_QT_VERSION 6.12.0)
set(TELAR_QT_SOURCE_URL "https://download.qt.io/official_releases/qt/6.12/${TELAR_QT_VERSION}/submodules")
set(TELAR_QT_SHA256_qtbase a951bd163c7b80fc6b8c88d7668fb56abf91c152373e13c10666763238131307)
set(TELAR_QT_SHA256_qtshadertools c7d84f436e1aaef39fdcadebf2bd71bdf24dc69497e13f2e0198873cbbfea2ab)
set(TELAR_QT_SHA256_qtdeclarative 311f3a2603e1973bb59baef9dfa740a376de713157d4782ee043681e889c9260)
set(TELAR_QT_SHA256_qtsvg e4ab39534ec97987b1b9b60ef7f4d3253d5912a69f8c713a01753174a4029331)
set(TELAR_QT_SHA256_qtwayland ae14d9bcf1bb3c300a3ab2e6a53f50284e5c6c966a4ac4cc5aedcb1bc74e4d02)
set(TELAR_QT_SHA256_qtwebchannel 9afdfb64855b33c1cc16a4fdce69a556876f0d5b9df79d88de7306ffa2dca327)
set(TELAR_QT_SHA256_qtpositioning b060d410fac7413b05a0e7938bbf3325f7ad08d7df14af3956270f0696e76763)
# Qt WebEngine is Chromium. On macOS, Qt's own prebuilt archive of the same release joins the
# prefix instead of a source build of several hours.
set(TELAR_QT_WEBENGINE_REPOSITORY "https://download.qt.io/online/qtsdkrepository")
set(TELAR_QT_WEBENGINE_BUILD "6.12.0-0-202607081027")
set(TELAR_QT_WEBENGINE_PATH_macos "mac_x64/extensions/qtwebengine/6120/clang_64/extensions.qtwebengine.6120.clang_64")
set(TELAR_QT_WEBENGINE_ARCHIVE_macos "qtwebengine-MacOS-MacOS_26-Clang-MacOS-MacOS_26-X86_64-ARM64.7z")
set(TELAR_QT_WEBENGINE_SHA256_macos 7b0b004f6db1b9cb816230c1d89b929f9e92c6dcc56afdc9560957eec41acaee)
# Linux builds it from source: Qt releases WebEngine apart from Qt since 6.12, and 6.140
# (Chromium 140) is the release for Qt 6.12. Node.js runs its build scripts only.
set(TELAR_QT_WEBENGINE_SOURCE_URL "https://download.qt.io/official_releases/qtwebengine/6.140/6.140.0/src/qtwebengine-everywhere-src-6.140.0.tar.xz")
set(TELAR_QT_WEBENGINE_SOURCE_SHA256 82352854a1d01dfe6abeefaf023554e4722c1d7df48ba3ce0078f6c0a9c7e1a3)
set(TELAR_QT_NODEJS_URL "https://nodejs.org/dist/v22.24.0")
set(TELAR_QT_NODEJS_ARCHIVE_x86_64 "node-v22.24.0-linux-x64.tar.xz")
set(TELAR_QT_NODEJS_SHA256_x86_64 d97f6cf3dcda8aac8401ffc168b0e6b6debb387a10816752e40e4bc88de33fa2)
set(TELAR_QT_NODEJS_ARCHIVE_aarch64 "node-v22.24.0-linux-arm64.tar.xz")
set(TELAR_QT_NODEJS_SHA256_aarch64 2c80687029b236cb3db838be270e061391b6cee0bf32ac9aa303a3f15c405152)
set(TELAR_QT_PATCH_URL "https://download.qt.io/official_releases/qt/6.12/CVE-2026-105924-qtbase-6.12.diff")
set(TELAR_QT_PATCH_SHA256 c27d27b86aaf2cdab0c18d513fbb94a432e98782eddfc5f856387e4be68be50b)
