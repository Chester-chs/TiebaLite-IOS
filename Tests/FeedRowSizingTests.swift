import Foundation
import XCTest

final class FeedRowSizingTests: XCTestCase {
  func testLongNameGivesTimeAndMenuPriority() {
    // 375pt 卡片，左右各 28pt 内外边距、头像列 44pt。
    let header = TiebaFeedHeaderSizing(
      column: 275, menuSide: 26, gap: 4, name: 300, nameSize: 23,
      lineHeight: 27, meta: 130, search: false
    )
    XCTAssertFalse(header.stacked)
    XCTAssertEqual(header.metaWidth, 130)
    XCTAssertEqual(header.nameWidth, 111)
    XCTAssertEqual(header.nameWidth + 4 + header.metaWidth + 4 + 26, 275)
  }

  func testStackedTimeClearsMenuAndUsesWholeColumn() {
    for width in [CGFloat(160), 230, 360] {
      let header = TiebaFeedHeaderSizing(
        column: 220, menuSide: 26, gap: 4, name: 300, nameSize: 18,
        lineHeight: 21, meta: width, search: false
      )
      XCTAssertTrue(header.stacked)
      XCTAssertEqual(header.nameWidth, 190)
      XCTAssertEqual(header.metaWidth, 220)
      XCTAssertEqual(header.metaTop, 27)
    }
  }

  func testShortNameNoMenuAndForcedStacking() {
    func sizing(_ size: CGFloat, meta: CGFloat?, search: Bool = false) -> TiebaFeedHeaderSizing {
      TiebaFeedHeaderSizing(
        column: 220, menuSide: 0, gap: 4, name: 20, nameSize: size,
        lineHeight: 34, meta: meta, search: search
      )
    }
    let exactFit = sizing(22, meta: 196)
    XCTAssertFalse(exactFit.stacked)
    XCTAssertEqual(exactFit.nameWidth, 20)
    XCTAssertTrue(sizing(22, meta: 197).stacked)
    XCTAssertEqual(sizing(22, meta: nil).metaWidth, 0)
    XCTAssertTrue(sizing(14, meta: 50, search: true).stacked)
    XCTAssertEqual(sizing(28, meta: 50).metaTop, 35)
  }

  func testNoTimeUsesEntireNameBudgetAndEmptyColumnNeverGoesNegative() {
    for column in [CGFloat(0), 25, 220] {
      let nameOnly = TiebaFeedHeaderSizing(
        column: column, menuSide: 26, gap: 4, name: 300, nameSize: 18,
        lineHeight: 21, meta: nil, search: false
      )
      XCTAssertEqual(nameOnly.nameWidth, max(column - 30, 0))
      XCTAssertFalse(nameOnly.stacked)
      let withTime = TiebaFeedHeaderSizing(
        column: column, menuSide: 26, gap: 4, name: 0, nameSize: 18,
        lineHeight: 21, meta: 400, search: false
      )
      XCTAssertTrue(withTime.stacked)
      XCTAssertEqual(withTime.metaWidth, column)
    }
  }

  func testEveryButtonClearsFloatingControlAndContainsItsContent() throws {
    XCTAssertEqual(TiebaFeedActions.order, [1, 0, 2])
    for screen in [CGFloat(320), 375, 390, 430, 768] {
      for padding in [CGFloat(16), 28] {
        for number in [CGFloat(12), 180] {
          let actions = TiebaFeedActions(
            x: padding, visualTop: 100, width: screen - 2 * padding,
            iconSize: 19, iconGap: 5, textHeight: 30, reply: number, share: 36, like: number
          )
          let clearance = TiebaFeedActions.fabClearance
          var right = padding
          for index in TiebaFeedActions.order {
            let frames = try XCTUnwrap(actions.frames(at: index, rightClearance: clearance))
            let button = frames.button
            XCTAssertEqual(button.minX, right, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(button.width, 44)
            XCTAssertGreaterThanOrEqual(button.height, 44)
            XCTAssertTrue(button.contains(frames.icon))
            XCTAssertTrue(button.contains(frames.label))
            XCTAssertFalse(frames.icon.intersects(frames.label))
            right = button.maxX
          }
          XCTAssertEqual(right, screen - clearance, accuracy: 0.001)
          XCTAssertLessThan(right, screen - TiebaFeedActions.fabSide - TiebaFeedActions.fabInset)
          // 首页或设置为隐藏时恢复整宽，宽屏外侧空白也不重复扣。
          for inset in [CGFloat(0), padding] {
            let like = try XCTUnwrap(actions.frames(at: 2, rightClearance: inset))
            XCTAssertEqual(like.button.maxX, screen - padding, accuracy: 0.001)
          }
          XCTAssertNil(actions.frames(at: 3, rightClearance: clearance))
        }
      }
    }
  }
}
