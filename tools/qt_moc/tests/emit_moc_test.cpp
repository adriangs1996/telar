// The meta-call dispatch telar-moc emits: what each kind of argument reaches the member as.

#include <cstdio>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

import telar.qt_moc.meta_model;

namespace {

  using namespace telar::qt_moc;

  int failures = 0;

  void expect(bool holds, std::string_view what) {
    if (!holds) {
      std::fprintf(stderr, "FAIL: %.*s\n", static_cast<int>(what.size()), what.data());
      ++failures;
    }
  }

  bool contains(const std::string& text, std::string_view piece) {
    return text.find(piece) != std::string::npos;
  }

  ParamMeta param(std::string type, std::string normalized_type) {
    return {.name = "value", .type = std::move(type), .normalized_type = std::move(normalized_type)};
  }

  MethodMeta method(MethodKind kind, std::string name, std::vector<ParamMeta> params) {
    return {.kind = kind, .name = std::move(name), .return_type = "void", .normalized_return_type = "void", .params = std::move(params)};
  }

  ClassMeta pane() {
    ClassMeta pane{.module_name = "demo.pane", .class_name = "Pane", .qualified_name = "demo::Pane", .super_class = "QQuickItem"};

    auto item = param("QQuickItem*", "QQuickItem*");

    item.is_qobject_ptr = true;
    pane.slots.push_back(method(MethodKind::slot, "hover", {param("const QString&", "QString"), item}));

    auto out = param("QString&", "QString");

    out.is_mutable_reference = true;
    pane.invokables.push_back(method(MethodKind::invokable, "fill", {out}));
    pane.signals.push_back(method(MethodKind::signal, "requested", {param("const demo::Actions&", "demo::Actions")}));

    PropertyMeta controller{.name = "controller", .type = "demo::Controller*", .normalized_type = "demo::Controller*", .read = "controller", .write = "setController", .notify = "controllerChanged"};

    controller.is_qobject_ptr = true;
    pane.properties.push_back(controller);

    PropertyMeta title{.name = "title", .type = "QString", .normalized_type = "QString", .read = "title", .write = "setTitle", .notify = "titleChanged"};

    pane.properties.push_back(title);
    return pane;
  }

}

int main() {
  UnitMeta unit{.input_file = "pane.cppm", .module_name = "demo.pane"};

  unit.classes.push_back(pane());

  const auto moc = emitMocCpp(unit, "telar.gui.qt", false);

  // A slot's argument is a local of the dispatch, disjoint from the receiver and from the others.
  expect(contains(moc, "auto _arg1(*reinterpret_cast<std::add_pointer_t<QString>>(_a[1]));"), "a slot's argument is copied");
  // A QObject is held as Qt hands it over, by an address no borrow follows.
  expect(contains(moc, "auto _arg2(tbc::raw(*reinterpret_cast<std::add_pointer_t<QQuickItem*>>(_a[2])));"), "a QObject pointer is raw");
  expect(contains(moc, "_t->hover(std::move(_arg1), std::move(_arg2));"), "a slot receives the locals");
  // An out-parameter reaches the member as the caller's object, which reads the result back.
  expect(contains(moc, "_t->fill(*reinterpret_cast<std::add_pointer_t<QString>>(_a[1]));"), "an out-parameter is passed through");
  // A signal's body only hands the addresses on, and its arguments may not be copyable.
  expect(contains(moc, "_t->requested(*reinterpret_cast<std::add_pointer_t<demo::Actions>>(_a[1]));"), "a signal's argument is passed through");
  expect(contains(moc, "auto _value(tbc::raw(*reinterpret_cast<demo::Controller**>(_v)));"), "a QObject property is raw");
  expect(contains(moc, "auto _value(*reinterpret_cast<QString*>(_v));"), "a property's value is copied");
  expect(contains(moc, "_t->setTitle(std::move(_value));"), "a setter receives the local");
  expect(contains(moc, "import telar.tbc;"), "a unit imports what spells tbc::raw");

  const auto merged = mergeMocParts({emitMocPart(unit)}, "telar.gui.qt");

  expect(contains(merged, "import telar.tbc;"), "a merged unit imports what spells tbc::raw");
  expect(contains(merged, "_t->hover(std::move(_arg1), std::move(_arg2));"), "a merged unit keeps the dispatch");
  return failures == 0 ? 0 : 1;
}
