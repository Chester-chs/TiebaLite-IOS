import XCTest

/// 「只看好帖」质量门槛与屏蔽吧的回归测试（纯逻辑，见 Core/Models/TiebaQualityFilter.swift）。
final class QualityFilterTests: XCTestCase {

  private func post(
    replies: Double = 0,
    agrees: Double = 0,
    views: Double = 0,
    level: Double = 0,
    forum: String = "",
    top: Bool = false
  ) -> TiebaQualityFacts {
    TiebaQualityFacts(
      replyCount: replies,
      agreeCount: agrees,
      viewCount: views,
      authorLevel: level,
      forumName: forum,
      isTop: top
    )
  }

  // MARK: - 默认值

  func testDefaultFilterIsEmptyAndHidesNothing() {
    let filter = TiebaQualityFilter()
    XCTAssertTrue(filter.isEmpty)
    XCTAssertFalse(filter.hasThresholds)
    XCTAssertTrue(filter.meetsThresholds(post()))
    XCTAssertTrue(filter.allowsInFeed(post(forum: "原神")))
  }

  // MARK: - 门槛边界

  func testReplyThresholdIsInclusive() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 10
    XCTAssertFalse(filter.isEmpty)
    XCTAssertFalse(filter.meetsThresholds(post(replies: 9)))
    XCTAssertTrue(filter.meetsThresholds(post(replies: 10)))
    XCTAssertTrue(filter.meetsThresholds(post(replies: 11)))
  }

  func testZeroRepliesIsARealCountNotUnknown() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 1
    XCTAssertFalse(filter.meetsThresholds(post(replies: 0)))
  }

  func testAgreeThresholdIsInclusive() {
    var filter = TiebaQualityFilter()
    filter.minAgrees = 30
    XCTAssertFalse(filter.meetsThresholds(post(agrees: 29)))
    XCTAssertTrue(filter.meetsThresholds(post(agrees: 30)))
  }

  func testViewThresholdTreatsZeroAsUnknown() {
    var filter = TiebaQualityFilter()
    filter.minViews = 500
    // 接口没给浏览量（0）时不误杀
    XCTAssertTrue(filter.meetsThresholds(post(views: 0)))
    XCTAssertFalse(filter.meetsThresholds(post(views: 499)))
    XCTAssertTrue(filter.meetsThresholds(post(views: 500)))
  }

  func testAuthorLevelThresholdTreatsZeroAsUnknown() {
    var filter = TiebaQualityFilter()
    filter.minAuthorLevel = 5
    // 卡片没有作者信息时等级是 0，不误杀
    XCTAssertTrue(filter.meetsThresholds(post(level: 0)))
    XCTAssertFalse(filter.meetsThresholds(post(level: 4)))
    XCTAssertTrue(filter.meetsThresholds(post(level: 5)))
  }

  func testEveryThresholdMustPass() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 10
    filter.minAgrees = 5
    XCTAssertFalse(filter.meetsThresholds(post(replies: 50, agrees: 4)))
    XCTAssertFalse(filter.meetsThresholds(post(replies: 9, agrees: 50)))
    XCTAssertTrue(filter.meetsThresholds(post(replies: 10, agrees: 5)))
  }

  func testPinnedThreadsBypassThresholds() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 100
    filter.minAgrees = 100
    XCTAssertTrue(filter.meetsThresholds(post(replies: 0, agrees: 0, top: true)))
  }

  // MARK: - 屏蔽的吧

  func testForumBlockMatchesAcrossSuffixCaseAndSpaces() {
    var filter = TiebaQualityFilter()
    filter.blockedForums = [TiebaQualityFilter.normalizedForumName("抽卡吧")]
    XCTAssertFalse(filter.isEmpty)
    XCTAssertTrue(filter.isForumBlocked("抽卡"))
    XCTAssertTrue(filter.isForumBlocked("抽卡吧"))
    XCTAssertTrue(filter.isForumBlocked("  抽卡吧 "))
    XCTAssertFalse(filter.isForumBlocked("抽卡游戏"))

    filter.blockedForums = [TiebaQualityFilter.normalizedForumName("Steam")]
    XCTAssertTrue(filter.isForumBlocked("steam吧"))
    XCTAssertTrue(filter.isForumBlocked("STEAM"))
  }

  func testForumBlockIgnoresMissingForumName() {
    var filter = TiebaQualityFilter()
    filter.blockedForums = ["原神"]
    XCTAssertFalse(filter.isForumBlocked(""))
    XCTAssertFalse(filter.isForumBlocked("   "))
  }

  func testBlockedForumHidesPinnedThreadsToo() {
    var filter = TiebaQualityFilter()
    filter.blockedForums = ["抽卡"]
    XCTAssertFalse(filter.allowsInFeed(post(forum: "抽卡吧", top: true)))
  }

  func testAllowsInFeedCombinesForumBlockAndThresholds() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 10
    filter.blockedForums = ["抽卡"]
    XCTAssertFalse(filter.allowsInFeed(post(replies: 100, forum: "抽卡吧")))
    XCTAssertFalse(filter.allowsInFeed(post(replies: 3, forum: "原神")))
    XCTAssertTrue(filter.allowsInFeed(post(replies: 10, forum: "原神")))
  }

  func testAllowsInFeedCanSkipThresholds() {
    var filter = TiebaQualityFilter()
    filter.minReplies = 10
    filter.blockedForums = ["抽卡"]
    XCTAssertTrue(filter.allowsInFeed(post(replies: 0, forum: "原神"), applyThresholds: false))
    XCTAssertFalse(filter.allowsInFeed(post(replies: 0, forum: "抽卡"), applyThresholds: false))
  }

  // MARK: - 吧名规范化

  func testNormalizedForumName() {
    XCTAssertEqual(TiebaQualityFilter.normalizedForumName("  原神吧 "), "原神")
    XCTAssertEqual(TiebaQualityFilter.normalizedForumName("Steam吧"), "steam")
    XCTAssertEqual(TiebaQualityFilter.normalizedForumName("吧"), "吧")
    XCTAssertEqual(TiebaQualityFilter.normalizedForumName("吧吧"), "吧")
    XCTAssertEqual(TiebaQualityFilter.normalizedForumName(""), "")
  }

  // MARK: - 屏蔽的吧列表整理

  func testCleanedForumNamesDedupesTrimsAndDropsInvalid() {
    let tooLong = String(repeating: "长", count: TiebaQualityFilter.maxForumNameLength + 1)
    let cleaned = TiebaQualityFilter.cleanedForumNames([
      "抽卡吧", " 抽卡 ", "", "   ", "Steam", "steam吧", tooLong, "原神",
    ])
    XCTAssertEqual(cleaned, ["抽卡吧", "Steam", "原神"])
  }

  func testCleanedForumNamesKeepsMaxLengthName() {
    let maxLength = String(repeating: "长", count: TiebaQualityFilter.maxForumNameLength)
    XCTAssertEqual(TiebaQualityFilter.cleanedForumNames([maxLength]), [maxLength])
  }

  // MARK: - 选择器档位

  func testThresholdOptionsStartWithNoFilterAndIncrease() {
    let allOptions = [
      TiebaQualityFilter.replyThresholdOptions,
      TiebaQualityFilter.agreeThresholdOptions,
      TiebaQualityFilter.viewThresholdOptions,
      TiebaQualityFilter.authorLevelOptions,
    ]
    for options in allOptions {
      XCTAssertEqual(options.first, 0)
      XCTAssertEqual(options, options.sorted())
      XCTAssertEqual(Set(options).count, options.count)
    }
  }
}
