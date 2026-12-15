#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-python-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="${1:-dist/语记.app}"
helper="$(cd "$app/Contents/Helpers" && pwd -P)/YujiPython.app"
test -x "$helper/Contents/MacOS/YujiPython"
contents="$work/Check.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers"
ln -s "$helper" "$contents/Helpers/YujiPython.app"
sources=(Sources/{TaskFile,FileRequirements,InputProfile,OfficeDocument,ScriptPackage,ScriptPackageManager,PythonScript,FileResultAudit,ImageResultAudit,TextResultAudit}.swift)
check() {
  local suite=$1
  shift
  swiftc -parse-as-library "$@" "Verification/$suite.swift" -o "$contents/MacOS/$suite"
  "$contents/MacOS/$suite"
}

check PythonScriptChecks "${sources[@]}"
check FileAutomationChecks "${sources[@]}" Sources/FileAutomation.swift
check ScriptRepairChecks "${sources[@]}" Sources/FileAutomation.swift
check ScriptPackageChecks Sources/ScriptPackage.swift
check ScriptPackageRuntimeChecks "${sources[@]}"
check OfficeDocumentChecks "${sources[@]}"
check ImageResultAuditChecks "${sources[@]}"
check TextResultAuditChecks "${sources[@]}"
