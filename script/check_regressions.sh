#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/yuji-regressions.XXXXXX")
trap 'rm -rf "$work"' EXIT

check() {
  local name=$1
  shift
  printf '\n== %s ==\n' "$name"
  swiftc -parse-as-library "$@" -o "$work/$name"
  "$work/$name"
}

check legacy-dictation-fidelity Sources/Language.swift Verification/LegacyDictation/*.swift Verification/DictationFidelityChecks.swift
check number-format Sources/ArabicNumerals.swift Verification/ArabicNumeralsChecks.swift
check dictation-router -O script/dictation-router/DictationRouter.swift Verification/DictationRouterChecks.swift
check voice-journey Sources/{Shortcut,BottomPanel,Overlay}.swift Verification/VoiceJourneyChecks.swift
check status-menu Sources/StatusMenuLayout.swift Verification/StatusMenuChecks.swift
check long-rewrite Sources/LongRewrite.swift Verification/LongRewriteChecks.swift
check speech-text-policy Sources/SpeechTextPolicy.swift Verification/SpeechTextPolicyChecks.swift
check writer-prompt-contract Sources/{WriterPrompts,DictationDraft}.swift Verification/WriterPromptContractChecks.swift
check file-history Sources/{Personalization,Language,Shortcut}.swift Verification/FileTaskHistoryChecks.swift
check task-file Sources/TaskFile.swift Verification/TaskFileChecks.swift
check model-download Sources/{ModelDownload,NetworkRecovery}.swift Verification/ModelDownloadChecks.swift
check legacy-update-models Sources/ModelInventory.swift Verification/{LegacyUpdater,UpdateChecks}.swift
check target-delivery Sources/{Target,Personalization,Shortcut,Language}.swift Verification/TargetDeliveryChecks.swift
check language-memory Sources/{Shortcut,ClipboardPlatform,ClipboardStore,LanguageMemory,Personalization,Language,WriterPrompts,DictationDraft}.swift Verification/LanguageMemoryChecks.swift
python3 -B benchmark/Fidelity/run.py verify
python3 -B script/check_writer_upgrade.py --self-test
./script/check_clipboard.sh
