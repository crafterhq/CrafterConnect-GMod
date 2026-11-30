#!/usr/bin/env bash
# Garry's Mod connector CI (azure-pipelines.yml): installs Lua 5.1, LuaJIT and busted in the official ubuntu image,
# runs the busted suite under LuaJIT (the Garry's Mod runtime) and Lua 5.1, writes JUnit results and packages the
# release zip. Usage (as root, from gmod/): ci/test.sh <output dir>
set -euo pipefail

out="${1:?output directory}"
mkdir -p "$out/test-results"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  lua5.1 liblua5.1-0-dev luajit luarocks build-essential git curl unzip zip ca-certificates >/dev/null
luarocks --lua-version=5.1 install busted 2.2.0 >/dev/null
lua5.1 -v
luajit -v
busted --version

status=0
echo "== busted (LuaJIT)"
busted --lua=luajit -o utfTerminal || status=1
echo "== busted (Lua 5.1, JUnit)"
busted -o junit -Xoutput "$out/test-results/gmod-busted.xml" >/dev/null || status=1
grep -o '<testsuites[^>]*>' "$out/test-results/gmod-busted.xml" || true

# Release zip: drop the crafter_connector folder into garrysmod/addons/
version="$(sed -n 's/.*VERSION = "\([0-9.]*\)".*/\1/p' lua/crafter/core/init.lua)"
stage="$(mktemp -d)"
mkdir -p "$stage/crafter_connector"
cp -r addon.json lua README.md CHANGELOG.md "$stage/crafter_connector/"
(cd "$stage" && zip -qr "crafter-connector-gmod-$version.zip" crafter_connector)
cp "$stage/crafter-connector-gmod-$version.zip" "$out/"
rm -rf "$stage"
ls -la "$out"
exit $status
