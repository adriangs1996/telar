import QtQuick
import QtWebChannel
import QtWebEngine

// One document's page: its HTML in a sandbox, the theme's colours as CSS variables
// (`--telar-<colour>`), and the document's state through `telar.state`, kept in step with the
// runtime both ways. A field bound with `data-telar-key` shows its key and writes it.
WebEngineView {
    id: page

    required property var controller
    required property string documentId
    property var colors: ({})
    property string bodyFamily: ""
    property string monoFamily: ""
    property real bodySize: 13
    // The height the page's content takes, in pixels, as it last laid out.
    property real contentHeight: 0

    readonly property var record: {
        page.controller.revision;
        return page.controller.document(page.documentId);
    }
    readonly property bool ready: page.record.ready === true
    readonly property string pageHtml: page.ready ? page.record.html : ""
    readonly property string stateJson: {
        page.controller.revision;
        return page.ready ? page.controller.state(page.documentId) : "{}";
    }
    // Only the page's own load navigates: a link, a form or a script that would leave it is ignored.
    property bool navigating: false

    // `telar` in the page: `telar.state.get(key)`, `.set(key, value)` and `.subscribe(listener)`,
    // which hears every state the runtime sends. A field with `data-telar-key` shows its key, and
    // writes it as the person types; a change to the field they are typing in waits for them to leave.
    readonly property string bridgeScript: `(() => {
  "use strict";
  let bridge = null;
  let state = {};
  const listeners = new Set();
  const held = new Set();
  const timers = new Map();
  const copy = (value) => value === undefined ? undefined : JSON.parse(JSON.stringify(value));
  const fields = () => document.querySelectorAll("[data-telar-key]");
  const editable = (field) => field instanceof HTMLInputElement || field instanceof HTMLTextAreaElement || field instanceof HTMLSelectElement;
  const show = (field) => {
    const key = field.dataset.telarKey;
    if (!(key in state)) return;
    if (field === document.activeElement) { held.add(field); return; }
    const value = state[key];
    if (field.type === "checkbox") field.checked = Boolean(value);
    else if (field.type === "radio") field.checked = String(value) === field.value;
    else if (editable(field)) field.value = value === null ? "" : String(value);
    else field.textContent = typeof value === "string" ? value : JSON.stringify(value);
  };
  const apply = (next) => {
    const previous = state;
    state = next;
    for (const field of fields()) show(field);
    for (const listener of listeners) {
      try { listener(copy(state), copy(previous)); } catch (error) { console.error(error); }
    }
  };
  const send = (key, value) => {
    if (bridge) bridge.set(String(key), value === undefined ? "" : JSON.stringify(value));
  };
  const write = (key, value) => {
    const next = Object.assign({}, state);
    if (value === undefined) delete next[key]; else next[key] = copy(value);
    send(key, value);
    apply(next);
  };
  const read = (field) => {
    if (field.type === "checkbox") return field.checked;
    if ((field.type === "number" || field.type === "range") && !Number.isNaN(field.valueAsNumber)) return field.valueAsNumber;
    return field.value;
  };
  const edited = (event, wait) => {
    const field = event.target;
    if (!(field instanceof Element) || !field.matches("[data-telar-key]") || !editable(field)) return;
    if (field.type === "radio" && !field.checked) return;
    const key = field.dataset.telarKey;
    state = Object.assign({}, state, {[key]: read(field)});
    clearTimeout(timers.get(key));
    timers.set(key, setTimeout(() => { timers.delete(key); send(key, read(field)); }, wait));
  };
  document.addEventListener("input", (event) => edited(event, 250), true);
  document.addEventListener("change", (event) => edited(event, 0), true);
  document.addEventListener("focusout", (event) => {
    if (held.delete(event.target)) setTimeout(() => show(event.target));
  }, true);
  const measure = () => {
    if (!bridge || !document.body) return;
    let bottom = 0;
    for (const child of document.body.children) {
      if (!["SCRIPT", "STYLE", "META", "LINK", "TEMPLATE"].includes(child.tagName)) bottom = Math.max(bottom, child.getBoundingClientRect().bottom + scrollY);
    }
    const style = getComputedStyle(document.body);
    bridge.resized(Math.ceil(bottom + (parseFloat(style.marginBottom) || 0) + (parseFloat(style.paddingBottom) || 0)));
  };
  const theme = (css) => {
    let style = document.getElementById("telar-theme");
    if (!style) {
      style = document.createElement("style");
      style.id = "telar-theme";
      document.head.prepend(style);
    }
    style.textContent = css;
  };
  addEventListener("DOMContentLoaded", () => {
    new ResizeObserver(measure).observe(document.body);
    for (const field of fields()) show(field);
  });
  addEventListener("load", measure);
  Object.defineProperty(window, "telar", {value: Object.freeze({state: Object.freeze({
    get: (key) => key === undefined ? copy(state) : copy(state[key]),
    set: (key, value) => write(String(key), value),
    subscribe: (listener) => { listeners.add(listener); return () => listeners.delete(listener); },
  })})});
  new QWebChannel(qt.webChannelTransport, (channel) => {
    bridge = channel.objects.telar;
    bridge.changed.connect((text) => apply(JSON.parse(text)));
    bridge.themed.connect(theme);
    bridge.snapshot((text) => apply(JSON.parse(text)));
    measure();
  });
})();`

    readonly property string policy: "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:"

    // The theme as CSS: every colour of it as `--telar-<name>`, its name in kebab case
    // (`terminalBackground` is `--telar-terminal-background`), and the fonts.
    function themeCss() {
        let variables = "";
        for (const name in page.colors) {
            const colour = page.colors[name];
            if (colour === null || typeof colour !== "object" || colour.r === undefined) {
                continue;
            }
            const kebab = name.replace(/_/g, "-").replace(/[A-Z]/g, (letter) => "-" + letter.toLowerCase());
            variables += "--telar-" + kebab + ":rgba(" + Math.round(colour.r * 255) + "," + Math.round(colour.g * 255) + "," + Math.round(colour.b * 255) + "," + colour.a.toFixed(3) + ");";
        }
        const background = page.colors.terminalBackground || page.colors.background;
        const dark = !background || (0.2126 * background.r + 0.7152 * background.g + 0.0722 * background.b) < 0.5;
        variables += "--telar-font-body:'" + page.bodyFamily + "',sans-serif;--telar-font-mono:'" + page.monoFamily + "',monospace;--telar-font-size:" + page.bodySize.toFixed(1) + "px;";
        return ":root{" + variables + "color-scheme:" + (dark ? "dark" : "light") + "}";
    }

    function load() {
        if (!page.ready) {
            return;
        }
        const head = "<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"" + page.policy + "\">"
            + "<style id=\"telar-theme\">" + page.themeCss() + "</style>"
            + "<style>html,body{margin:0;background:transparent;color:var(--telar-foreground);font:var(--telar-font-size) var(--telar-font-body)}</style>";
        // After the doctype, which must come first for the page to lay out in standards mode.
        const doctype = /^\s*<!doctype[^>]*>/i.exec(page.pageHtml);
        const html = doctype ? doctype[0] + head + page.pageHtml.slice(doctype[0].length) : head + page.pageHtml;
        page.navigating = true;
        page.loadHtml(html, "about:blank");
    }

    profile: page.controller.profile
    backgroundColor: "transparent"
    webChannel: channel
    settings.javascriptCanOpenWindows: false
    settings.javascriptCanAccessClipboard: false
    settings.javascriptCanPaste: false
    settings.localContentCanAccessRemoteUrls: false
    settings.localContentCanAccessFileUrls: false
    settings.localStorageEnabled: false
    settings.pluginsEnabled: false
    settings.focusOnNavigationEnabled: false
    settings.showScrollBars: false
    userScripts.collection: [
        {
            name: "qwebchannel",
            sourceUrl: "qrc:///qtwebchannel/qwebchannel.js",
            injectionPoint: WebEngineScript.DocumentCreation,
            worldId: WebEngineScript.MainWorld,
        },
        {
            name: "telar",
            sourceCode: page.bridgeScript,
            injectionPoint: WebEngineScript.DocumentCreation,
            worldId: WebEngineScript.MainWorld,
        },
    ]

    onPageHtmlChanged: page.load()
    onStateJsonChanged: bridge.changed(page.stateJson)
    onColorsChanged: bridge.themed(page.themeCss())
    onNavigationRequested: (request) => {
        if (page.navigating) {
            request.accept();
        } else {
            request.reject();
        }
    }
    onLoadingChanged: (request) => {
        if (request.status !== WebEngineLoadingInfo.LoadStartedStatus) {
            page.navigating = false;
        }
    }
    onPermissionRequested: (permission) => permission.deny()
    onNewWindowRequested: (request) => {}
    onFileDialogRequested: (request) => {
        request.accepted = true;
        request.dialogReject();
    }
    Component.onCompleted: page.load()

    WebChannel {
        id: channel
        registeredObjects: [bridge]
    }

    // What the page's `telar` reaches: its own document's state, and nothing else of the window.
    QtObject {
        id: bridge

        WebChannel.id: "telar"

        signal changed(string state)
        signal themed(string css)

        function snapshot() {
            return page.stateJson;
        }

        function set(key, value) {
            return page.controller.write(page.documentId, String(key), String(value));
        }

        function resized(height) {
            page.contentHeight = Math.max(0, Number(height) || 0);
        }
    }
}
