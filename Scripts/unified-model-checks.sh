#!/bin/bash
# Non-network, synthetic tests. Run with the same Xcode Apple SDK used for the app.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -parse-as-library -swift-version 5 App/QueueHistory.swift Tests/QueueHistoryTest.swift -o "$work/queue"
"$work/queue"
swiftc -D TIDE_SYNTHETIC_COOKIE_CHECK -parse-as-library -swift-version 5 App/RecordCookieBackupModel.swift App/RecordCookieBackup.swift Tests/RecordCookieBackupTest.swift -o "$work/cookies"
"$work/cookies"
swiftc -parse-as-library -swift-version 5 App/RecordCookieBackupModel.swift App/RecordArchiveWire.swift App/RecordArchive.swift \
    Shared/DownloadBudget.swift Tests/UnifiedArchive/FixtureModels.swift Tests/UnifiedArchive/ArchiveTest.swift -o "$work/wire"
"$work/wire"
swiftc -parse-as-library -swift-version 5 App/RecordCookieBackupModel.swift App/RecordArchiveWire.swift App/RecordArchive.swift App/RecordStore.swift \
    Shared/DownloadBudget.swift Shared/HistorySQLite.swift Tests/UnifiedArchive/FixtureModels.swift \
    Tests/UnifiedArchive/StoreFixture.swift Tests/UnifiedArchive/StoreTest.swift -o "$work/store"
"$work/store"
