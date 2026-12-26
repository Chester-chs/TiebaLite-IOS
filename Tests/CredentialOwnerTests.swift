import XCTest

final class CredentialOwnerTests: XCTestCase {
  private let first = TiebaCredentialOwner(uid: "1001", bduss: "session-a")

  func testSameAccountAndSessionStillOwnsTheResult() {
    XCTAssertTrue(first.stillOwns(TiebaCredentialOwner(uid: "1001", bduss: "session-a")))
  }

  func testSwitchingAccountDropsTheResult() {
    // 续期 tbs 等网络时切到了另一个账号：回来的 tbs 是上一个账号的。
    XCTAssertFalse(first.stillOwns(TiebaCredentialOwner(uid: "2002", bduss: "session-b")))
  }

  func testSameAccountSignedInAgainDropsTheResult() {
    // uid 没变但 BDUSS 换了（重新登录）：旧会话换来的 tbs 对不上新会话。
    XCTAssertFalse(first.stillOwns(TiebaCredentialOwner(uid: "1001", bduss: "session-c")))
  }

  func testSameSessionUnderAnotherUidDropsTheResult() {
    XCTAssertFalse(first.stillOwns(TiebaCredentialOwner(uid: "2002", bduss: "session-a")))
  }

  func testSigningOutOrClearingDataDropsTheResult() {
    // 登出、清除全部数据之后快照是空的。
    XCTAssertFalse(first.stillOwns(TiebaCredentialOwner(uid: "", bduss: "")))
  }

  func testNobodySignedInOwnsNothing() {
    let guest = TiebaCredentialOwner(uid: "", bduss: "")
    XCTAssertFalse(guest.isSignedIn)
    XCTAssertFalse(guest.stillOwns(guest))
    // 只有 uid、没有 BDUSS 也不算登录。
    let stale = TiebaCredentialOwner(uid: "1001", bduss: "")
    XCTAssertFalse(stale.stillOwns(stale))
  }
}
