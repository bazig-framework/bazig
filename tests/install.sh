#!/bin/sh
set -eu
tmp=$(mktemp -d)
export HOME="$tmp/test home" SHELL=/bin/bash
trap 'rm -rf "$tmp"' EXIT
mkdir "$HOME"
printf 'export EXISTING=yes' > "$HOME/.bashrc"
commit=$(git rev-parse HEAD)
version=$(awk -F'"' '/[.]version =/ {print $2}' build.zig.zon)
sed -e "s|https://github.com/bazig-framework/bazig.git|$PWD|g" -e "s/@BAZIG_VERSION@/$version/g" \
    -e "s/@BAZIG_COMMIT@/$commit/g" install.sh > "$HOME/install"
cd "$HOME"
sed "s/^commit=.*/commit=bad/" install > corrupt
if sh corrupt 2>/dev/null; then exit 1; fi
test ! -e ".bazig/$version"
test "$(cat .bashrc)" = "export EXISTING=yes"
sh install
cp .bashrc before
sh install
cmp before .bashrc
. ./.bashrc
test "$EXISTING" = yes
test "$(bazig --version)" = "Bazig $version"
bazig new hello --minimal
cd hello
bazig test
