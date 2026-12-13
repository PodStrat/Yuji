#!/bin/bash
set -eo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-input.XXXXXX")
host_pid=
cleanup() {
  if [[ -n "$host_pid" ]]; then kill "$host_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

swiftc -parse-as-library Sources/{Target,BottomPanel,Overlay,Personalization,Shortcut,Language}.swift \
  Verification/ClipboardFallback.swift -o "$work/check"

check_editor() {
  local host=$1 bundle=$2 mode=$3
  shift 3
  local contents="$work/$mode/$host.app/Contents"
  mkdir -p "$contents/MacOS"
  plutil -create xml1 "$contents/Info.plist"
  plutil -insert CFBundleIdentifier -string "$bundle" "$contents/Info.plist"
  plutil -insert CFBundleExecutable -string "$host" "$contents/Info.plist"
  plutil -insert CFBundlePackageType -string APPL "$contents/Info.plist"
  swiftc "$@" "Verification/$host.swift" -o "$contents/MacOS/$host"
  codesign --sign - "${contents%/Contents}"
  "$contents/MacOS/$host" "$mode" &
  host_pid=$!
  if [[ "$mode" == "--with-paste-only-editor" ]]; then
    "$work/check" "$mode" --host-pid "$host_pid" --switch-to "$work/--with-editor/AcceptanceHost.app"
  else
    "$work/check" "$mode" --host-pid "$host_pid"
  fi
  kill "$host_pid"
  wait "$host_pid" 2>/dev/null || true
  host_pid=
}

check_editor AcceptanceHost local.yuji.acceptance --with-editor
check_editor AcceptanceHost local.yuji.acceptance --with-readonly-editor
check_editor AcceptanceHost local.yuji.acceptance --with-swallowed-rewrite
check_editor PasteOnlyHost local.yuji.paste-only --with-paste-only-editor -parse-as-library
check_editor PasteOnlyHost local.yuji.paste-only --with-stale-value-editor -parse-as-library
