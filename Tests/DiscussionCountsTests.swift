import XCTest

final class DiscussionCountsTests: XCTestCase {
  func testForumHeaderAndInfoPageNameTheirOwnCounts() {
    XCTAssertEqual(TiebaDiscussionCounts.topics, "主题")
    XCTAssertEqual(TiebaDiscussionCounts.posts, "帖子")
  }

  func testReplySectionOnlyReportsRowsOnScreen() {
    // 第 7 楼：帖子页报 86，楼中楼页报 99，逐页实际下发 27 + 27 + 30。
    XCTAssertEqual(
      TiebaDiscussionCounts.replySection(displayed: 27, hasMore: true), "全部回复 · 已加载 27 条")
    XCTAssertEqual(
      TiebaDiscussionCounts.replySection(displayed: 54, hasMore: true), "全部回复 · 已加载 54 条")
    XCTAssertEqual(
      TiebaDiscussionCounts.replySection(displayed: 84, hasMore: false), "全部回复 · 共 84 条")
    // 一条都显示不出来（全被屏蔽或还没到）时不报数。
    XCTAssertEqual(TiebaDiscussionCounts.replySection(displayed: 0, hasMore: true), "全部回复")
    XCTAssertEqual(TiebaDiscussionCounts.replySection(displayed: 0, hasMore: false), "全部回复")
  }
}
