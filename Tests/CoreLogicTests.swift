import XCTest

/// 极小回归网：只测纯逻辑（Foundation-only），不依赖 UIKit/网络/数据库。
final class CoreLogicTests: XCTestCase {

  func testVisibleRowsIncludeLastAndSingleItem() {
    XCTAssertEqual(TiebaFeedPaging.visibleRows(start: 1, end: 3, count: 8), 1..<4)
    XCTAssertEqual(TiebaFeedPaging.visibleRows(start: 0, end: 0, count: 1), 0..<1)
    XCTAssertEqual(TiebaFeedPaging.visibleRows(start: 2, end: Int.max, count: 4), 2..<4)
  }

  func testStaleViewportAfterClearingOrReplacingList() {
    for (start, end, count) in [(0, 3, 0), (8, 12, 2), (3, 3, 3), (-1, 1, 4), (4, 2, 5)] {
      XCTAssertTrue(TiebaFeedPaging.visibleRows(start: start, end: end, count: count).isEmpty)
    }
  }

  func testParallelFeedRequestsNeverSkipAFailedPage() {
    let missingSecond: [Int?] = [nil, 3]
    XCTAssertTrue(TiebaFeedPaging.consecutivePages(missingSecond) { _ in true }.isEmpty)
    XCTAssertEqual(TiebaFeedPaging.consecutivePages([2, nil]) { _ in true }, [2])
    XCTAssertEqual(TiebaFeedPaging.consecutivePages([2, 3]) { _ in true }, [2, 3])
    XCTAssertEqual(TiebaFeedPaging.consecutivePages([2, 3]) { $0 != 2 }, [2])
  }

  // MARK: - URL 查询值转义集合

  func testQueryValueAllowedDropsDelimiters() {
    let allowed = CharacterSet.tiebaURLQueryValueAllowed
    XCTAssertFalse(allowed.contains(":"))
    XCTAssertFalse(allowed.contains("#"))
    XCTAssertFalse(allowed.contains("["))
    XCTAssertFalse(allowed.contains("]"))
    XCTAssertFalse(allowed.contains("@"))
    XCTAssertFalse(allowed.contains("&"))
    XCTAssertFalse(allowed.contains("="))
    XCTAssertTrue(allowed.contains("a"))
    // urlQueryAllowed 不含 CJK（必须百分号编码），这是有意的基线。
    XCTAssertFalse(allowed.contains("中"))
  }

  // MARK: - Emoji 判定

  func testSingleEmoji() {
    XCTAssertTrue("😀".isSingleEmoji)
    XCTAssertFalse("a😀".isSingleEmoji)
    XCTAssertFalse("ab".isSingleEmoji)
  }

  func testContainsEmojiAndStripping() {
    XCTAssertTrue("a😀b".containsEmoji)
    XCTAssertFalse("abc".containsEmoji)
    // strippedEmoji 只负责去掉变体选择符 U+FE0F（其余组合交由 emojis 枚举）。
    XCTAssertEqual("❤️".strippedEmoji, "❤")
  }

  // MARK: - 转写/搜索折叠

  func testTransliterationStripped() {
    XCTAssertEqual(TiebaTransliteration.stripped("café"), "cafe")
    XCTAssertEqual(TiebaTransliteration.stripped("hello"), "hello")
  }

  func testSearchFoldedLowercasesAndStrips() {
    XCTAssertEqual(TiebaTransliteration.searchFolded("Tieba"), "tieba")
    XCTAssertEqual(TiebaTransliteration.searchFolded("Café"), "cafe")
  }

  // MARK: - 自适应节流

  func testAdaptiveThrottlePassesFirstThenThrottles() {
    var throttle = TiebaAdaptiveThrottle(minInterval: 0.1, intervalIncrement: 0.05, maxInterval: 0.3)
    XCTAssertTrue(throttle.shouldPass(now: 0))
    XCTAssertFalse(throttle.shouldPass(now: 0.05))
    XCTAssertTrue(throttle.shouldPass(now: 0.2))
  }

  func testAdaptiveThrottleInactiveUsesMaxInterval() {
    var throttle = TiebaAdaptiveThrottle(minInterval: 0.1, intervalIncrement: 0.05, maxInterval: 0.3)
    XCTAssertTrue(throttle.shouldPass(now: 0))
    XCTAssertFalse(throttle.shouldPass(now: 0.2, inactive: true))
    XCTAssertTrue(throttle.shouldPass(now: 0.31, inactive: true))
  }

  // MARK: - 稳定字符串哈希

  func testPersistentHashIsStableAndDiscriminating() {
    XCTAssertEqual("hello".persistentHashValue, "hello".persistentHashValue)
    XCTAssertNotEqual("hello".persistentHashValue, "hellp".persistentHashValue)
    XCTAssertNotEqual("".persistentHashValue, "a".persistentHashValue)
  }
}
