import XCTest

final class SignSummaryTests: XCTestCase {
  func testAllAlreadySignedHasRealDailyTotalWithoutNewResults() {
    let summary = TiebaSignSummary(total: 12, targets: [])
    XCTAssertEqual(summary.done, 0)
    XCTAssertEqual(summary.newlySigned, 0)
    XCTAssertEqual(summary.signedToday, 12)
    XCTAssertTrue(summary.allSigned)
    XCTAssertEqual(summary.resultText, "今日已签 12/12 个吧")
  }

  func testEmptyListCannotBecomeAnAllSignedResult() {
    let summary = TiebaSignSummary(total: 0, targets: [])
    XCTAssertFalse(summary.allSigned)
    XCTAssertFalse(summary.resultText.contains("已签"))
  }

  func testAllNewResultsAdvanceDailyCountAsTheyArrive() {
    var summary = TiebaSignSummary(total: 2, targets: ["1", "2"])
    XCTAssertEqual(summary.signedToday, 0)
    summary.record(.signed(exp: 2), for: "1")
    XCTAssertEqual(summary.signedToday, 1)
    summary.record(.signed(exp: 4), for: "2")
    XCTAssertEqual(summary.signedToday, 2)
    XCTAssertEqual(summary.newlySigned, 2)
    XCTAssertTrue(summary.allSigned)
    XCTAssertEqual(summary.exp, 6)
    XCTAssertEqual(summary.resultText, "今日已签 2/2 个吧，本次新签 2 个，+6 经验")
  }

  func testMixedBatchCountsEachRequestedForumOnceAndKeepsOmissionsPending() {
    let ids = ["1", "2", "3", "4"]
    var summary = TiebaSignSummary(total: 6, targets: ids)
    let results = TiebaSignSummary.batchResults([
      ["forum_id": true, "error_code": 0, "exp": 9],
      ["forum_id": 1, "error_code": "0", "exp": "5"],
      ["forum_id": "1", "error_code": 0, "exp": 5],
      ["forumId": "2", "errorCode": 1101, "exp": 8],
      ["forum_id": "3", "error_code": 42, "exp": 9],
      ["forum_id": "9", "error_code": 0, "exp": 10],
      ["error_code": 0],
    ], requested: ids)
    XCTAssertEqual(results, ["1": .signed(exp: 5), "2": .alreadySigned, "3": .failed])
    for (id, outcome) in results { summary.record(outcome, for: id) }
    XCTAssertEqual(summary.done, 3)
    XCTAssertEqual(summary.signedToday, 4)
    XCTAssertEqual(summary.newlySigned, 1)
    XCTAssertEqual(summary.failed, 1)
    XCTAssertEqual(summary.exp, 5)
    XCTAssertEqual(summary.pendingIDs, ["4"])
    XCTAssertTrue(summary.resultText.contains("未处理 1 个"))
    summary.record(.alreadySigned, for: "4")
    summary.record(.signed(exp: 9), for: "4")
    XCTAssertEqual(summary.signedToday, 5)
    XCTAssertEqual(summary.done, 4)
    XCTAssertEqual(summary.exp, 5)
    XCTAssertEqual(Set(summary.signedIDs), ["1", "2", "4"])
    XCTAssertFalse(summary.allSigned)
  }

  func testAlreadySignedResponseConfirmsTodayWithoutExperience() {
    var summary = TiebaSignSummary(total: 3, targets: ["1", "2"])
    for id in ["1", "2"] {
      summary.record(TiebaSignSummary.Outcome(code: 1101, exp: 7), for: id)
    }
    XCTAssertEqual(summary.signedToday, 3)
    XCTAssertEqual(summary.done, 2)
    XCTAssertEqual(summary.newlySigned, 0)
    XCTAssertEqual(summary.exp, 0)
    XCTAssertTrue(summary.allSigned)
    XCTAssertEqual(summary.resultText, "今日已签 3/3 个吧")
  }

  func testInvalidCodesCannotReportSuccess() {
    let results = TiebaSignSummary.batchResults([
      ["forum_id": "1"],
      ["forum_id": "2", "error_code": "bad"],
      ["forum_id": "3", "error_code": false],
      ["forum_id": "4", "error_code": 0.5],
    ], requested: ["1", "2", "3", "4"])
    XCTAssertEqual(results.count, 4)
    XCTAssertTrue(results.values.allSatisfy { $0 == .failed })
  }

  func testCancelledOrInterruptedRunRetainsOriginalDenominator() {
    var summary = TiebaSignSummary(total: 8, targets: ["1", "2", "3"])
    XCTAssertEqual(summary.title, "签到未完成")
    summary.record(.failed, for: "1")
    XCTAssertEqual(summary.done, 1)
    XCTAssertFalse(summary.allSigned)
    XCTAssertEqual(summary.resultText, "今日已签 5/8 个吧，失败 1 个，未处理 2 个")
  }
}
