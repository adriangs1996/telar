#!/bin/sh
# The compiler launcher of every target that provides C++ modules (TelarTargets.cmake). Clang
# writes a module's BMI on every compilation of its interface, so a BMI whose bytes did not
# change still looks new to Ninja and every importer compiles again. The launcher has Clang
# write the BMI beside it and replaces it only when its bytes differ: CMake marks a BMI
# `restat`, so Ninja then skips the importers. A compilation that writes no BMI runs as it is.
#
#   bmi-launcher.sh COMPILER ARGUMENT...
map=
for argument; do
  case $argument in
    @*.modmap) map=${argument#@} ;;
  esac
done
[ -n "$map" ] || exec "$@"

bmi=$(sed -n 's/^-fmodule-output="\(.*\)"$/\1/p' "$map")
[ -n "$bmi" ] || exec "$@"

# The same module map with the BMI written to $bmi.new.
awk -v bmi="$bmi.new" '/^-fmodule-output=/ { print "-fmodule-output=\"" bmi "\""; next } { print }' "$map" > "$map.new"
for argument; do
  [ "$argument" = "@$map" ] && argument="@$map.new"
  set -- "$@" "$argument"
  shift
done

"$@"
status=$?
rm -f "$map.new"
if [ $status -ne 0 ]; then
  rm -f "$bmi.new"
  exit $status
fi

if cmp -s "$bmi.new" "$bmi"; then
  rm -f "$bmi.new"
else
  mv -f "$bmi.new" "$bmi"
fi
