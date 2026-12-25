import Foundation
import XCTest

final class SignSummaryTests: XCTestCase {
  func testSignRunRejectsAccountSwitchRoundTripAndNewDay() {
    for background in [true, false] {
      let run = TiebaSignRun(uid: "A", generation: 4, day: "2026-12-25", background: background)
      XCTAssertTrue(run.matches(uid: "A", generation: 4, day: "2026-12-25"))
      XCTAssertFalse(run.matches(uid: "B", generation: 4, day: "2026-12-25"))
      XCTAssertFalse(run.matches(uid: "A", generation: 6, day: "2026-12-25"))
      XCTAssertFalse(run.matches(uid: "A", generation: 4, day: "2026-12-26"))
    }
  }

  func testBackgroundSignNeverRenewsMissingToken() {
    let background = TiebaSignRun(uid: "A", generation: 1, day: "2026-12-25", background: true)
    let foreground = TiebaSignRun(uid: "A", generation: 1, day: "2026-12-25", background: false)
    XCTAssertEqual(background.tokenSource(hasToken: true), .existing)
    XCTAssertEqual(background.tokenSource(hasToken: false), .unavailable)
    XCTAssertEqual(foreground.tokenSource(hasToken: true), .existing)
    XCTAssertEqual(foreground.tokenSource(hasToken: false), .renew)
  }

  func testSameDayCacheMergesLastSignWithoutChangingListOrExpiry() {
    let expiry = Date(timeIntervalSince1970: 1_800_000_000)
    let forums = (1...24).map { TiebaForumInfo(forumId: String($0), isSign: $0 != 24) }
    var cache = TiebaForumListCache(expiresAt: expiry, forums: forums, day: "2026-12-25")
    XCTAssertFalse(cache.mergeSigns(["99"], on: "2026-12-25"))
    XCTAssertEqual(cache.forums.filter(\.isSign).count, 23)
    XCTAssertTrue(cache.mergeSigns(["24", "99"], on: "2026-12-25"))
    XCTAssertEqual(cache.forums.map(\.forumId), forums.map(\.forumId))
    XCTAssertEqual(cache.forums.filter(\.isSign).count, 24)
    XCTAssertEqual(cache.expiresAt, expiry)
    XCTAssertEqual(cache.day, "2026-12-25")
    XCTAssertFalse(cache.mergeSigns(["24"], on: "2026-12-25"))
  }

  func testCrossDayAndLegacyCacheKeepOnlyNewDaysSigns() {
    let expiry = Date(timeIntervalSince1970: 1_800_000_000)
    let forums = [TiebaForumInfo(forumId: "1", isSign: true), TiebaForumInfo(forumId: "2")]
    for day in ["2026-12-24", ""] {
      var cache = TiebaForumListCache(expiresAt: expiry, forums: forums, day: day)
      XCTAssertTrue(cache.mergeSigns(["2", "3"], on: "2026-12-25"))
      XCTAssertEqual(cache.forums.map(\.isSign), [false, true])
      XCTAssertEqual(cache.day, "2026-12-25")
      XCTAssertEqual(cache.expiresAt, expiry)
      XCTAssertTrue(cache.mergeSigns([], on: "2026-12-26"))
      XCTAssertEqual(cache.forums.map(\.isSign), [false, false])
    }
  }

  func testBatchFallbackAcceptsRejectionTimeoutAndNonJSONBody() {
    typealias Failure = TiebaSignSummary.RequestFailure
    XCTAssertEqual(Failure.classify(TiebaSignSummary.BatchError(code: 42, message: "")), .retryIndividually)
    for code in [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost] {
      XCTAssertEqual(Failure.classify(URLError(code)), .retryIndividually)
    }
    XCTAssertEqual(Failure.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)), .retryIndividually)
    XCTAssertThrowsError(try JSONSerialization.jsonObject(with: Data("<html>502</html>".utf8))) { error in
      XCTAssertEqual(Failure.classify(error), .retryIndividually)
    }
  }

  func testBatchFallbackRejectsCancellationOfflineAndUnknownErrors() {
    typealias Failure = TiebaSignSummary.RequestFailure
    XCTAssertEqual(Failure.classify(CancellationError()), .interrupted)
    let codes: [URLError.Code] = [
      .cancelled, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed,
      .internationalRoamingOff, .callIsActive,
    ]
    for code in codes {
      XCTAssertEqual(Failure.classify(URLError(code)), .interrupted)
    }
    XCTAssertEqual(Failure.classify(URLError(.badURL)), .other)
    XCTAssertEqual(Failure.classify(NSError(domain: "other", code: NSURLErrorTimedOut)), .other)
  }

  func testTimeoutLeavesPendingUntilSingleForumConfirmsAlreadySigned() throws {
    var summary = TiebaSignSummary(total: 24, targets: ["22", "23", "24"])
    summary.record(.signed(exp: 2), for: "22")
    XCTAssertEqual(TiebaSignSummary.RequestFailure.classify(URLError(.timedOut)), .retryIndividually)
    XCTAssertEqual(summary.pendingIDs, ["23", "24"])
    XCTAssertEqual(summary.signedToday, 22)
    XCTAssertThrowsError(try TiebaSignSummary.singleOutcome([:]))
    summary.record(try TiebaSignSummary.singleOutcome(["error_code": "160002"]), for: "23")
    summary.record(try TiebaSignSummary.singleOutcome(["error_code": 1101]), for: "24")
    XCTAssertEqual(summary.signedToday, 24)
    XCTAssertEqual(summary.newlySigned, 1)
    XCTAssertEqual(summary.exp, 2)
    XCTAssertEqual(summary.failed, 0)
    XCTAssertTrue(summary.allSigned)
  }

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

  func testBatchRowsReadsInfoAndBothStringSuccessCodes() throws {
    let rows = try TiebaSignSummary.batchRows([
      "error_code": "0",
      "error": ["errno": "0", "errmsg": "", "usermsg": ""],
      "info": [["forum_id": "12", "forum_name": "测试", "signed": "1"]],
    ])
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?["forum_id"] as? String, "12")
    XCTAssertEqual(rows.first?["signed"] as? String, "1")
  }

  func testBatchRowsFallsBackToLegacyListOnlyWhenInfoIsMissing() throws {
    let legacy = [["forum_id": "5", "error_code": "0", "exp": "3"]]
    let rows = try TiebaSignSummary.batchRows(["sign_list": legacy])
    XCTAssertEqual(TiebaSignSummary.batchResults(rows, requested: ["5"]), ["5": .signed(exp: 3)])
    let empty = try TiebaSignSummary.batchRows(["info": [[String: Any]](), "sign_list": legacy])
    XCTAssertTrue(empty.isEmpty)
  }

  func testBatchRowsRejectsErrorsEvenWhenRowsLookSuccessful() {
    let info = [["forum_id": "1", "signed": "1"]]
    XCTAssertThrowsError(try TiebaSignSummary.batchRows([
      "error_code": 42, "error_msg": "请求失败", "error": ["errno": "0"], "info": info,
    ])) { error in
      XCTAssertEqual(error as? TiebaSignSummary.BatchError,
        TiebaSignSummary.BatchError(code: 42, message: "请求失败"))
    }
    XCTAssertThrowsError(try TiebaSignSummary.batchRows([
      "error_code": "0", "info": info,
      "error": ["errno": "17", "errmsg": "错误", "usermsg": "请稍后重试"],
    ])) { error in
      XCTAssertEqual(error as? TiebaSignSummary.BatchError,
        TiebaSignSummary.BatchError(code: 17, message: "请稍后重试"))
    }
  }

  func testBatchRowsDistinguishesMissingListsAndInvalidCodesFromEmptySuccess() throws {
    let info = [[String: Any]]()
    XCTAssertTrue(try TiebaSignSummary.batchRows(["error_code": 0, "info": info]).isEmpty)
    let invalid: [[String: Any]] = [
      ["error_code": "0"],
      ["error_code": "bad", "info": info],
      ["error_code": false, "info": info],
      ["error_code": 0, "error": ["errno": "bad"], "info": info],
    ]
    for response in invalid {
      XCTAssertThrowsError(try TiebaSignSummary.batchRows(response)) { error in
        XCTAssertEqual(error as? TiebaSignSummary.BatchError,
          TiebaSignSummary.BatchError(code: nil, message: ""))
      }
    }
  }

  func testSignedRowsCountOnlyRequestedForumsAndLeaveUnsignedPending() {
    let ids = ["1", "2", "3", "4", "5"]
    let results = TiebaSignSummary.batchResults([
      ["forum_id": "1", "signed": "1", "cur_score": "87", "sign_day_count": "4"],
      ["forum_id": 2, "signed": 1, "cur_score": 32],
      ["forum_id": "3", "signed": "0", "error": ["err_no": "42"]],
      ["forum_id": "4", "signed": "0", "error": ["err_no": "160002"]],
      ["forum_id": "5", "signed": "1", "error": ["err_no": 1101]],
      ["forum_id": "1", "signed": "0", "error": ["err_no": 160002]],
      ["forum_id": "4", "signed": 1],
      ["forum_id": "6", "signed": "1"],
    ], requested: ids)
    XCTAssertEqual(results, [
      "1": .signed(exp: 0), "2": .signed(exp: 0), "4": .alreadySigned, "5": .alreadySigned,
    ])
    var summary = TiebaSignSummary(total: ids.count, targets: ids)
    for (id, outcome) in results { summary.record(outcome, for: id) }
    XCTAssertEqual(summary.pendingIDs, ["3"])
    XCTAssertEqual(summary.signedToday, 4)
    XCTAssertEqual(summary.newlySigned, 2)
    XCTAssertEqual(summary.failed, 0)
    XCTAssertEqual(summary.exp, 0)
  }

  func testAlreadySignedCodesAndSingleForumOutcomes() {
    for code in [160002, 1101] {
      XCTAssertTrue(TiebaSignSummary.isAlreadySigned(code))
      XCTAssertEqual(TiebaSignSummary.Outcome(code: code, exp: 7), .alreadySigned)
    }
    XCTAssertFalse(TiebaSignSummary.isAlreadySigned(0))
    XCTAssertEqual(TiebaSignSummary.Outcome(code: 0, exp: 7), .signed(exp: 7))
    XCTAssertFalse(TiebaSignSummary.isAlreadySigned(42))
    XCTAssertEqual(TiebaSignSummary.Outcome(code: 42, exp: 7), .failed)
    XCTAssertFalse(TiebaSignSummary.isAlreadySigned(nil))
    XCTAssertEqual(TiebaSignSummary.Outcome(code: nil, exp: 7), .failed)
  }

  func testTwentyFourForumsInBatchesOfFiveThenAlreadySignedFallback() throws {
    let ids = (1...24).map { String($0) }
    var summary = TiebaSignSummary(total: ids.count, targets: ids)
    XCTAssertEqual(summary.signedToday, 0)
    // 每批前三个吧新签成功，其余由单吧补签确认。
    for start in stride(from: 0, to: ids.count, by: 5) {
      let batch = Array(ids.dropFirst(start).prefix(5))
      let info: [[String: Any]] = batch.enumerated().map { index, id in
        ["forum_id": id, "signed": index < 3 ? "1" : "0", "cur_score": "80"]
      }
      let rows = try TiebaSignSummary.batchRows(["error_code": "0", "info": info])
      let results = TiebaSignSummary.batchResults(rows, requested: batch)
      XCTAssertEqual(Set(results.keys), Set(batch.prefix(3)))
      for (id, outcome) in results { summary.record(outcome, for: id) }
    }
    XCTAssertEqual(summary.pendingIDs, ["4", "5", "9", "10", "14", "15", "19", "20", "24"])
    XCTAssertEqual(summary.signedToday, 15)
    XCTAssertEqual(summary.newlySigned, 15)
    XCTAssertFalse(summary.allSigned)
    for id in ids where summary.pendingIDs.contains(id) {
      summary.record(TiebaSignSummary.Outcome(code: 160002, exp: 7), for: id)
    }
    XCTAssertEqual(summary.done, 24)
    XCTAssertEqual(Set(summary.signedIDs), Set(ids))
    XCTAssertEqual(summary.signedToday, 24)
    XCTAssertEqual(summary.newlySigned, 15)
    XCTAssertEqual(summary.signedIDs.count - summary.newlySigned, 9)
    XCTAssertEqual(summary.failed, 0)
    XCTAssertEqual(summary.exp, 0)
    XCTAssertTrue(summary.allSigned)
    XCTAssertEqual(summary.resultText, "今日已签 24/24 个吧，本次新签 15 个")
  }

  func testSecondRunWithTwentyFourAlreadySignedHasNoNewSignatures() {
    let summary = TiebaSignSummary(total: 24, targets: [])
    XCTAssertEqual(summary.targetCount, 0)
    XCTAssertEqual(summary.done, 0)
    XCTAssertEqual(summary.newlySigned, 0)
    XCTAssertEqual(summary.signedToday, 24)
    XCTAssertEqual(summary.exp, 0)
    XCTAssertTrue(summary.allSigned)
    XCTAssertEqual(summary.title, "今日已全部签到")
    XCTAssertEqual(summary.resultText, "今日已签 24/24 个吧")
  }

  func testSignedFlagNeedsAnExplicitOneWithoutARowError() {
    let results = TiebaSignSummary.batchResults([
      ["forum_id": "1", "signed": "1", "error": ["err_no": "42"]],
      ["forum_id": "2", "signed": "1", "error": ["err_no": "bad"]],
      ["forum_id": "3", "signed": 2],
      ["forum_id": "4", "signed": true],
      ["forum_id": "5", "signed": "1", "error": ["err_no": "0"]],
      ["forum_id": "6", "signed": "1", "error": ["err_no": ""]],
      ["forum_id": "7", "signed": "1", "error_code": 42],
      ["forum_id": "8", "signed": "0", "error_code": 42, "error": ["err_no": "160002"]],
      ["forum_id": "9", "error_code": 0, "exp": 5, "error": ["err_no": 42]],
      ["forum_id": "10", "error_code": 1101, "error": ["err_no": 42]],
      ["forum_id": "11", "signed": "1", "code": 42],
    ], requested: ["1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11"])
    XCTAssertEqual(results, ["5": .signed(exp: 0), "6": .signed(exp: 0)])
  }

  func testSingleOutcomeReadsBonusFromTopLevelAndNestedUserInfo() throws {
    let info: [String: Any] = ["is_sign_in": "1", "sign_bonus_point": "8"]
    XCTAssertEqual(try TiebaSignSummary.singleOutcome(["error_code": "0", "user_info": info]), .signed(exp: 8))
    XCTAssertEqual(
      try TiebaSignSummary.singleOutcome(["error_code": 0, "data": [String: Any](), "user_info": info]),
      .signed(exp: 8))
    XCTAssertEqual(try TiebaSignSummary.singleOutcome(["data": ["user_info": info]]), .signed(exp: 8))
    XCTAssertEqual(try TiebaSignSummary.singleOutcome(["error_code": "0"]), .signed(exp: 0))
    XCTAssertEqual(
      try TiebaSignSummary.singleOutcome(["error_code": "0", "user_info": ["sign_bonus_point": "nan"]]),
      .signed(exp: 0))
  }

  func testSingleOutcomeRecognisesAlreadySignedCodes() throws {
    XCTAssertEqual(try TiebaSignSummary.singleOutcome(["error_code": "160002"]), .alreadySigned)
    XCTAssertEqual(try TiebaSignSummary.singleOutcome(["error_code": 1101]), .alreadySigned)
    XCTAssertEqual(
      try TiebaSignSummary.singleOutcome(["error_code": "0", "error": ["errno": "160002"]]), .alreadySigned)
  }

  func testSingleOutcomeNeverTreatsUnconfirmedResponsesAsSuccess() {
    let responses: [[String: Any]] = [
      [:],
      ["error_code": false],
      ["error_code": "bad"],
      ["error_code": "340006", "error_msg": "贴吧目录出问题啦"],
      ["error_code": 0, "error": ["errno": 42]],
      ["user_info": ["is_sign_in": 0]],
      ["error_code": "0", "user_info": ["is_sign_in": "0"]],
      ["error_code": 0, "user_info": ["is_sign_in": false]],
      ["error_code": 0, "user_info": ["is_sign_in": "unknown"]],
      ["error_code": "160002", "error": ["errno": 42]],
      ["error_code": "160002", "data": ["code": 42]],
      ["error_code": "160002", "error": ["errorCode": 42]],
      ["error_code": "160002", "err_code": 42],
      ["error_code": "42", "error": ["errno": "160002"]],
      ["user_info": ["sign_bonus_point": "8"]],
      ["data": ["error_code": "42"], "error_code": "0"],
    ]
    for response in responses {
      XCTAssertThrowsError(try TiebaSignSummary.singleOutcome(response), "\(response)")
    }
  }
}
