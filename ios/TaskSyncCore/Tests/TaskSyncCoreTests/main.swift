import XCTest

isolateLibgit2Config()

XCTMain([
    testCase(VectorTests.allTests),
    testCase(EventTests.allTests),
    testCase(FieldTests.allTests),
    testCase(PickTests.allTests),
    testCase(GitStoreTests.allTests),
    testCase(OrgTimestampTests.allTests),
    testCase(ViewTests.allTests),
    testCase(LocalStateTests.allTests),
    testCase(EditorTests.allTests),
    testCase(DraftTests.allTests),
    testCase(AgendaTests.allTests),
    testCase(RepeatTests.allTests),
    testCase(StampEditTests.allTests),
    testCase(SyncTests.allTests),
    testCase(InteropTests.allTests),
    testCase(StoreSettingsTests.allTests),
    testCase(StoreSyncTests.allTests),
])
