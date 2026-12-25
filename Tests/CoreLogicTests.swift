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

  // MARK: - 搜索摘要转纯文本

  func testPlainTextDecodesEntitiesWithoutTags() {
    XCTAssertEqual(TiebaHTMLText.plain("回应网友&quot;回去做手机&quot;时说"), "回应网友\"回去做手机\"时说")
    XCTAssertEqual(TiebaHTMLText.plain("<em>iPhone</em> 18 &amp; Air&nbsp;2"), "iPhone 18 & Air 2")
    XCTAssertEqual(TiebaHTMLText.plain("a<script>var x = 1;</script>b\n c"), "a b c")
  }

  func testEntitiesDecodeOnceAndKeepUnknownText() {
    XCTAssertEqual(TiebaHTMLText.decodeEntities("&amp;lt;b&amp;gt;"), "&lt;b&gt;")
    XCTAssertEqual(TiebaHTMLText.decodeEntities("&#039;A&#x42;&#39;"), "'AB'")
    XCTAssertEqual(TiebaHTMLText.decodeEntities("AT&T; R&D &foo; &#0; &"), "AT&T; R&D &foo; &#0; &")
    XCTAssertEqual(TiebaHTMLText.decodeEntities("没有转义符"), "没有转义符")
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

  // MARK: - 帖子页翻页

  func testThreadDeepLinkKeepsOnlyValidReplyIDs() {
    for id in ["152825213625", "152825218969", String(Int64.max)] {
      XCTAssertEqual(TiebaThreadLink.path(threadId: "9916162412", postId: id),
                     "thread/9916162412?postId=\(id)")
    }
    let invalid: [String?] = [
      nil, "", "0", "-1", "+1", "１２", "1 2", "1&seeLz=1", "1#2", "9223372036854775808",
      "00000000000000000001",
    ]
    for id in invalid {
      XCTAssertEqual(TiebaThreadLink.path(threadId: "123", postId: id), "thread/123")
    }
  }

  func testAnchorPageCanAlreadyContainEveryReplyOnTheNextPage() {
    let known = Set((1...17).map { String($0) })
    let repeated = (3...17).map { String($0) }
    XCTAssertTrue(TiebaThreadPaging.overlapsEntirePage(repeated, known: known, hasMore: true))
    XCTAssertFalse(TiebaThreadPaging.overlapsEntirePage(repeated + ["18"], known: known, hasMore: true))
    XCTAssertFalse(TiebaThreadPaging.overlapsEntirePage(repeated, known: known, hasMore: false))
    XCTAssertFalse(TiebaThreadPaging.overlapsEntirePage([], known: known, hasMore: true))
  }

  func testJumpRejectsOutOfRangeEchoWhenTotalShrinks() {
    XCTAssertFalse(TiebaThreadPaging.matches(requested: 218, current: 218, total: 217))
    XCTAssertFalse(TiebaThreadPaging.matches(requested: 218, current: 217, total: 217))
    XCTAssertTrue(TiebaThreadPaging.matches(requested: 217, current: 217, total: 217))
    XCTAssertTrue(TiebaThreadPaging.matches(requested: 2, current: 2, total: 0))
  }

  /// 按 217 页的帖子走一遍倒序：首包由服务端给最新楼层，报的页码却是 1。
  func testDescendingThreadStartsFromLastPageAndWalksBack() {
    let first = TiebaThreadPaging.first(descending: true)
    XCTAssertEqual(first, 0)
    let landed = TiebaThreadPaging.landed(requested: first, reported: 1, total: 217, descending: true)
    XCTAssertEqual(landed, 217)
    XCTAssertTrue(
      TiebaThreadPaging.hasMore(current: landed, total: 217, serverHasMore: true, descending: true))
    XCTAssertEqual(TiebaThreadPaging.next(after: landed, descending: true), 216)
    // 翻到第 1 页就到头，服务端那时仍可能说还有。
    XCTAssertEqual(
      TiebaThreadPaging.landed(requested: 1, reported: 1, total: 217, descending: true), 1)
    XCTAssertFalse(
      TiebaThreadPaging.hasMore(current: 1, total: 217, serverHasMore: true, descending: true))
  }

  /// 倒序时没给总页数就当只有一页：再往前翻会变成第 0 页，又回到最新楼层。
  func testDescendingThreadWithoutTotalStops() {
    let landed = TiebaThreadPaging.landed(requested: 0, reported: 1, total: 0, descending: true)
    XCTAssertEqual(landed, 1)
    XCTAssertFalse(
      TiebaThreadPaging.hasMore(current: landed, total: 0, serverHasMore: true, descending: true))
  }

  func testAscendingThreadPaging() {
    XCTAssertEqual(TiebaThreadPaging.first(descending: false), 1)
    XCTAssertEqual(TiebaThreadPaging.next(after: 3, descending: false), 4)
    // 带楼层锚点时由服务端定位置，页码以它报的为准。
    XCTAssertEqual(
      TiebaThreadPaging.landed(requested: 0, reported: 216, total: 217, descending: false), 216)
    XCTAssertEqual(
      TiebaThreadPaging.landed(requested: 0, reported: 0, total: 0, descending: false), 1)
    XCTAssertTrue(
      TiebaThreadPaging.hasMore(current: 216, total: 217, serverHasMore: false, descending: false))
    XCTAssertFalse(
      TiebaThreadPaging.hasMore(current: 217, total: 217, serverHasMore: true, descending: false))
    XCTAssertTrue(
      TiebaThreadPaging.hasMore(current: 1, total: 0, serverHasMore: true, descending: false))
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
