#!/bin/sh
# Build and sign macosdragfix.
#
# Signing: uses an "Apple Development" identity from the keychain when there is
# one. A stable identity keeps the Accessibility grant across rebuilds; the
# ad-hoc fallback changes with every build and needs a new grant each time.
# Override with SIGN_ID="Developer ID Application: ..." or SIGN_ID=- (ad-hoc).
#
# Install: with INSTALL_DIR set, the binary is copied there and a loaded
# LaunchAgent it.m6i.macosdragfix is restarted.
set -e
cd "$(dirname "$0")"

if [ -z "${SIGN_ID:-}" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Apple Development'; then
    SIGN_ID="Apple Development"
  else
    SIGN_ID="-"
  fi
fi

swiftc -O -o macosdragfix macosdragfix.swift \
  -framework ApplicationServices -framework CoreGraphics
codesign --force --sign "$SIGN_ID" --identifier it.m6i.macosdragfix macosdragfix
echo "built ./macosdragfix (signed with: $SIGN_ID)"

if [ -n "${INSTALL_DIR:-}" ]; then
  mkdir -p "$INSTALL_DIR"
  cp macosdragfix "$INSTALL_DIR/macosdragfix"
  echo "installed $INSTALL_DIR/macosdragfix"
  if launchctl print "gui/$(id -u)/it.m6i.macosdragfix" >/dev/null 2>&1; then
    launchctl kickstart -k "gui/$(id -u)/it.m6i.macosdragfix"
    echo "restarted LaunchAgent it.m6i.macosdragfix"
  fi
fi
