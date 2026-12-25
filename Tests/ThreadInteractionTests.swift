import Foundation
import XCTest

final class ThreadInteractionTests: XCTestCase {
  private func click(
    _ shown: Bool, known: Bool = true, total: Double? = 10,
    previous: TiebaInteractionRecord? = nil, version: Int = 2
  ) -> TiebaInteractionRecord {
    TiebaInteractionRecord(
      shown: shown, knowsPrior: known, total: total, version: version,
      previous: previous, running: previous != nil)
  }

  func testFirstAcceptedThenUndoRejected() {
    let first = click(true)
    var last = click(false, known: false, total: 11, previous: first, version: 3)
    last.confirm(true, already: false, version: 4)
    XCTAssertTrue(last.needsSend(superseded: true))
    XCTAssertEqual(last.reading?.count(showing: last.shown), 10)
    last.failed(unknown: false, version: 5)
    XCTAssertTrue(last.confirmed)
    XCTAssertEqual(last.reading?.count(showing: last.confirmed), 11)
    XCTAssertFalse(last.needsSend(superseded: false))
    XCTAssertTrue(last.overrides(4, running: false))
    XCTAssertFalse(last.overrides(5, running: false))
  }

  func testDefiniteRejectionCanCancelButUncertainResultMustRetryLatest() {
    var last = click(false, previous: click(true), version: 3)
    last.failed(unknown: false, version: 4)
    XCTAssertFalse(last.needsSend(superseded: true))
    last.failed(unknown: true, version: 5)
    XCTAssertTrue(last.needsSend(superseded: true))
    last.failed(unknown: false, version: 6)
    XCTAssertTrue(last.uncertain)
    XCTAssertFalse(last.needsSend(superseded: false))
    last.confirm(false, already: false, version: 7)
    XCTAssertFalse(last.uncertain)
    XCTAssertFalse(last.needsSend(superseded: true))
  }

  func testThreeClicksDoNotDropLastLikeWhenFirstFails() {
    let second = click(false, previous: click(true), version: 3)
    var third = click(true, previous: second, version: 4)
    third.failed(unknown: false, version: 5)
    XCTAssertTrue(third.needsSend(superseded: true))
    third.confirm(true, already: false, version: 6)
    XCTAssertFalse(third.needsSend(superseded: true))
    XCTAssertEqual(third.reading?.count(showing: true), 11)
  }

  func testSearchAndProfileCannotUseGuessToSkipUndo() {
    let first = click(true, known: false)
    var last = click(false, known: false, total: nil, previous: first, version: 3)
    last.failed(unknown: false, version: 4)
    XCTAssertTrue(last.isGuess)
    XCTAssertTrue(last.needsSend(superseded: true))
    XCTAssertEqual(last.reading?.count(showing: false), 10)
    last.confirm(false, already: false, version: 5)
    XCTAssertTrue(last.needsCountCheck)
    XCTAssertNil(last.reading)
    let detail = click(false, previous: first, version: 3)
    XCTAssertFalse(detail.isGuess)
    XCTAssertTrue(detail.confirmed)
    XCTAssertEqual(detail.reading?.count(showing: false), 9)
  }

  func testAlreadyLikedAndFailureRestoreDifferentBaselines() {
    var guessed = click(true, known: false)
    XCTAssertEqual(guessed.reading?.count(showing: true), 11)
    guessed.confirm(true, already: true, version: 3)
    XCTAssertEqual(guessed.reading?.count(showing: true), 10)
    XCTAssertEqual(guessed.reading?.count(showing: false), 9)
    var unknown = TiebaLikeReading(total: 10, includesMe: nil)
    XCTAssertEqual(unknown.count(showing: false), 10)
    unknown.firstChange(to: false)
    XCTAssertEqual(unknown.count(showing: false), 9)
    unknown.firstChange(to: true)
    XCTAssertEqual(unknown.count(showing: true), 10)
  }

  func testOverlappingReadUsesOneBaseline() {
    var record = click(true)
    XCTAssertTrue(record.overrides(2, running: true))
    record.confirm(true, already: false, version: 3)
    // 旧响应 10 和已含本人的 11 都不能在同一笔确认后再加一次。
    for raw in [10.0, 11.0] {
      let fresh = TiebaLikeReading(total: raw, includesMe: record.confirmed)
      let reading = record.overrides(2, running: false) ? record.reading : fresh
      XCTAssertEqual(reading?.count(showing: true), 11)
      XCTAssertEqual(reading?.count(showing: false), 10)
    }
    XCTAssertFalse(record.overrides(3, running: false))
    let profile = click(true, known: false, total: nil)
    XCTAssertNil(click(false, known: false, total: 11, previous: profile).reading)
  }

  func testConfirmedOverlaySurvivesRestartAndKeepsActionsSeparate() throws {
    var saved = TiebaConfirmedInteractions()
    saved.save(true, for: "like:30", now: 100)
    saved.save(false, for: "store:30", now: 105)
    let data = try JSONEncoder().encode(saved)
    let restored = try JSONDecoder().decode(TiebaConfirmedInteractions.self, from: data)
    XCTAssertEqual(restored.value("like:30", fetchedAt: 99, now: 110), true)
    XCTAssertEqual(restored.value("store:30", fetchedAt: 101, now: 110), false)
    XCTAssertNil(restored.value("like:21", fetchedAt: 0, now: 110))
    XCTAssertNil(restored.value("like:30", fetchedAt: 101, now: 110))
    XCTAssertNil(restored.value("like:30", fetchedAt: 0, now: 86_400_100))
    XCTAssertNil(restored.value("like:30", fetchedAt: 0, now: 99))
  }

  func testOnlyMatchingPrefetchedRowChanges() {
    struct Row {
      let id: String
      var reading = TiebaLikeReading(total: 10, includesMe: nil)
    }
    var rows = (21...40).map { Row(id: String($0)) }
    for _ in 0..<2 {
      TiebaPrefetchedThreads.update(&rows, id: "30", key: \.id) {
        $0.reading.firstChange(to: true)
      }
    }
    XCTAssertEqual(rows.map(\.id), (21...40).map { String($0) })
    XCTAssertNil(rows[0].reading.includesMe)
    XCTAssertEqual(rows[9].reading.count(showing: true), 11)
    XCTAssertEqual(rows[9].reading.count(showing: false), 10)
    XCTAssertNil(rows[19].reading.includesMe)
  }

  func testAccountChangeIncludesGuestAndRoundTripButNotMetadataUpdate() {
    var account = TiebaInteractionAccount(uid: "")
    XCTAssertTrue(account.update(uid: "A"))
    let first = account
    XCTAssertFalse(account.update(uid: "A"))
    XCTAssertEqual(account, first)
    XCTAssertTrue(account.update(uid: "B"))
    XCTAssertTrue(account.update(uid: "A"))
    XCTAssertNotEqual(account, first)
    XCTAssertTrue(account.update(uid: ""))
  }

  func testFavoriteDeleteAndUndoKeepTheOriginalOwner() {
    var session = TiebaInteractionAccount(uid: "A")
    let removal = session
    XCTAssertTrue(removal.matches(session, activeUid: "A"))
    XCTAssertFalse(removal.matches(session, activeUid: "B"))
    session.update(uid: "B")
    XCTAssertFalse(removal.matches(session, activeUid: "B"))
    session.update(uid: "A")
    XCTAssertFalse(removal.matches(session, activeUid: "A"))
  }

  func testClearInvalidatesSameUidAndOldReceipts() {
    var session = TiebaInteractionAccount(uid: "A")
    let beforeClear = session
    session.reset(uid: "A")
    XCTAssertFalse(beforeClear.matches(session, activeUid: "A"))
    var newCache = TiebaConfirmedInteractions()
    if beforeClear.matches(session, activeUid: "A") {
      newCache.save(true, for: "like:P", now: 1)
    }
    newCache.save(true, for: "like:Q", now: 2)
    XCTAssertNil(newCache.value("like:P", fetchedAt: 0, now: 3))
    XCTAssertEqual(newCache.value("like:Q", fetchedAt: 0, now: 3), true)
  }

  func testFavoriteListAndDetailShareOneSubmissionSequence() {
    let detail = click(false)
    var list = click(false, previous: detail, version: 3)
    list.failed(unknown: false, version: 4)
    XCTAssertTrue(list.needsSend(superseded: true))
    XCTAssertFalse(list.reached(false, since: 2))
    list.confirm(false, already: false, version: 5)
    XCTAssertTrue(list.reached(false, since: 2))
    XCTAssertFalse(list.needsSend(superseded: false))

    // 首次取消已成功，不再重复取消。之后撤销失败仍保留确认过的删除。
    var duplicate = click(false, previous: detail, version: 3)
    duplicate.confirm(false, already: false, version: 4)
    XCTAssertFalse(duplicate.needsSend(superseded: true))
    var undo = click(true, previous: duplicate, version: 5)
    undo.failed(unknown: false, version: 6)
    XCTAssertTrue(undo.reached(false, since: 2))
    XCTAssertFalse(undo.reached(true, since: 4))
    undo.confirm(true, already: false, version: 7)
    XCTAssertTrue(undo.reached(true, since: 4))
  }

  func testForumCacheComparesRequestStartEvenForDelayedResponse() {
    var saved = TiebaConfirmedInteractions()
    saved.save(true, for: "like:T", now: 200)
    XCTAssertEqual(saved.value("like:T", fetchedAt: 100, now: 300), true)
    XCTAssertNil(saved.value("like:T", fetchedAt: 250, now: 300))
  }

  func testRejectedWriteDoesNotReplaceNewerSearchCount() {
    var request = click(true)
    XCTAssertTrue(request.overlapsCount(since: 1, running: true))
    request.failed(unknown: false, version: 3)
    for mark in [1, 2] {
      XCTAssertFalse(request.overlapsCount(since: mark, running: false))
      let read = TiebaLikeReading(total: 20, includesMe: request.confirmed)
      XCTAssertEqual(read.count(showing: request.confirmed), 20)
    }
    request.confirm(true, already: false, version: 4)
    request.failed(unknown: false, version: 5)
    XCTAssertTrue(request.overlapsCount(since: 3, running: false))
    XCTAssertFalse(request.overlapsCount(since: 4, running: false))
  }

  func testOnlyFreshDetailCanCorrectAnUncertainLike() {
    var request = click(true)
    request.failed(unknown: true, version: 3)
    request.settledAt = 100
    XCTAssertFalse(request.canRefresh(since: 2, fetchedAt: 101, running: false))
    XCTAssertFalse(request.canRefresh(since: 3, fetchedAt: 99, running: false))
    XCTAssertFalse(request.canRefresh(since: 3, fetchedAt: 101, running: true))
    XCTAssertTrue(request.canRefresh(since: 3, fetchedAt: 101, running: false))
  }

  func testWriteRequiresExplicitConfirmation() {
    XCTAssertTrue(TiebaInteractionResponse.confirmed(["error_code": "0"]))
    XCTAssertTrue(TiebaInteractionResponse.confirmed(["error": ["error_code": 0]]))
    XCTAssertFalse(TiebaInteractionResponse.confirmed([:]))
    XCTAssertFalse(TiebaInteractionResponse.confirmed(["error_code": false]))
    XCTAssertFalse(TiebaInteractionResponse.confirmed(["error_code": "invalid"]))
    XCTAssertFalse(TiebaInteractionResponse.confirmed(["code": 0, "errno": 13]))
    XCTAssertFalse(TiebaInteractionResponse.confirmed(["code": 0, "error": ["error_code": 1]]))
  }
}
