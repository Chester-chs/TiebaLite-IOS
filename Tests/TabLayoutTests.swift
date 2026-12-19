import XCTest

final class TabLayoutTests: XCTestCase {
  func testDefaultAndPreviousSidebarOrder() {
    XCTAssertEqual(TiebaTabLayout().visible, [.explore, .index, .notifications, .profile])
    let previous = TiebaTabLayout(stored: "profile,index,explore,notifications")
    XCTAssertEqual(previous.visible, [.profile, .index, .explore, .notifications])
    XCTAssertEqual(previous.stored, "profile,index,explore,notifications")
  }

  func testHideFollowedThenMoveRestoreAndRestart() {
    var layout = TiebaTabLayout()
    XCTAssertTrue(layout.setVisible(false, tab: .index))
    XCTAssertEqual(layout.visible, [.explore, .notifications, .profile])
    XCTAssertEqual(layout.resolvedTab("index"), .explore)
    layout.move(from: 3, to: 0)
    XCTAssertEqual(layout.visible, [.profile, .explore, .notifications])
    XCTAssertEqual(layout.resolvedTab("notifications"), .notifications)
    XCTAssertEqual(layout.resolvedTab("index"), .profile)
    var restored = TiebaTabLayout(stored: layout.stored)
    XCTAssertEqual(restored, layout)
    restored.setVisible(true, tab: .index)
    XCTAssertEqual(restored.visible, [.profile, .explore, .index, .notifications])
  }

  func testHiddenProfileAlwaysHasAnEntryAndLastItemCannotDisappear() {
    var layout = TiebaTabLayout()
    XCTAssertNil(layout.profileShortcut)
    layout.setVisible(false, tab: .profile)
    XCTAssertEqual(layout.profileShortcut, .explore)
    layout.setVisible(false, tab: .explore)
    XCTAssertEqual(layout.profileShortcut, .index)
    layout.setVisible(false, tab: .index)
    XCTAssertFalse(layout.setVisible(false, tab: .notifications))
    XCTAssertEqual(layout.visible, [.notifications])
    XCTAssertEqual(layout.profileShortcut, .notifications)
    layout.setVisible(true, tab: .profile)
    XCTAssertNil(layout.profileShortcut)
  }

  func testCorruptImportedSettingsCannotLosePages() {
    let imported = TiebaTabLayout(stored: "profile,profile,unknown,-index,-profile")
    XCTAssertEqual(imported.visible, [.profile, .explore, .notifications])
    XCTAssertEqual(imported.hidden, [.index])
    XCTAssertEqual(TiebaTabLayout(stored: "-explore,-index,-notifications,-profile"), TiebaTabLayout())
    XCTAssertEqual(TiebaTabLayout(stored: "unknown,,,"), TiebaTabLayout())
  }

  func testSidebarReordersVisibleSlotsOnly() {
    var layout = TiebaTabLayout(stored: "explore,-index,notifications,profile")
    layout.reorderVisible(["profile", "explore", "notifications"])
    XCTAssertEqual(layout.stored, "profile,-index,explore,notifications")
    let expected = layout
    layout.reorderVisible(["profile", "profile", "notifications"])
    layout.reorderVisible(["profile", "unknown", "notifications"])
    layout.reorderVisible(["profile"])
    layout.move(from: -1, to: 3)
    layout.move(from: 0, to: 4)
    XCTAssertEqual(layout, expected)
  }

  func testAllOrdersAndVisibilityMasks() {
    func visit(_ order: [TiebaMainTab], _ remaining: [TiebaMainTab]) {
      if !remaining.isEmpty {
        for tab in remaining { visit(order + [tab], remaining.filter { $0 != tab }) }
        return
      }
      for mask in 1..<(1 << order.count) {
        var layout = TiebaTabLayout(stored: order.map(\.rawValue).joined(separator: ","))
        for (index, tab) in order.enumerated() where mask & (1 << index) == 0 {
          XCTAssertTrue(layout.setVisible(false, tab: tab))
        }
        let restored = TiebaTabLayout(stored: layout.stored)
        XCTAssertEqual(restored, layout)
        XCTAssertEqual(restored.visible.count, mask.nonzeroBitCount)
        for tab in order {
          XCTAssertTrue(restored.visible.contains(restored.resolvedTab(tab.rawValue)))
        }
      }
    }
    visit([], TiebaMainTab.allCases)
  }
}
