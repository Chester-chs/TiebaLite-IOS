// 从 TiebaPostRowInline.swift 拆出（按类型分文件，纯搬运、整类型逐字搬走）。

import Foundation

// MARK: - 媒体互斥 / 离屏暂停（原 mediaBusStore 的原生等价）

@MainActor
final class TiebaThreadMediaCoordinator {
  static let shared = TiebaThreadMediaCoordinator()

  /// 在屏的页面，后上屏的在后面。各页报各的可见集，只有最上面那一页的算数：
  /// 楼中楼盖在帖子页上时听楼中楼的，关掉后回到帖子页最后报的那一份。
  private struct Page {
    let owner: ObjectIdentifier
    var keys: Set<String>?
  }

  private var pages: [Page] = []
  private var activeKey: String?
  private var visibleKeys: Set<String>?
  private var pauseHandlers: [String: () -> Void] = [:]
  private var resumeHandlers: [String: () -> Void] = [:]

  private init() {}

  func register(
    key: String,
    pause: @escaping () -> Void,
    resume: (() -> Void)? = nil
  ) {
    pauseHandlers[key] = pause
    if let resume { resumeHandlers[key] = resume }
    // 可见性已上报过后才注册的媒体（行复用时才 configure）：不在可视集就先暂停。
    if let visibleKeys, !visibleKeys.contains(key) { pause() }
  }

  func unregister(key: String) {
    pauseHandlers.removeValue(forKey: key)
    resumeHandlers.removeValue(forKey: key)
    if activeKey == key { activeKey = nil }
  }

  /// 抢占总线（后激活者胜）；旧的 active 立即暂停。
  func activate(key: String) {
    let previous = activeKey
    activeKey = key
    if let previous, previous != key {
      pauseHandlers[previous]?()
    }
  }

  func deactivate(key: String) {
    if activeKey == key { activeKey = nil }
  }

  /// 页面上屏。keys = 它最后报过的可见集；nil = 还没有可见的媒体，视为全部可见。
  func pageDidAppear(_ page: AnyObject, keys: Set<String>?) {
    let owner = ObjectIdentifier(page)
    pages.removeAll { $0.owner == owner }
    pages.append(Page(owner: owner, keys: keys))
    applyVisibleKeys(keys)
  }

  /// 页面离屏：它的媒体停下，改听下面那一页的。
  func pageWillDisappear(_ page: AnyObject) {
    let owner = ObjectIdentifier(page)
    pages.removeAll { $0.owner == owner }
    applyVisibleKeys(pages.last?.keys ?? [])
  }

  /// 列表层上报可视媒体 key。已经离屏的页面（关掉的楼中楼里晚到的回复）报了也不作数，
  /// 不然会把当前页正在放的停掉。
  func setVisibleKeys(_ keys: Set<String>, from page: AnyObject) {
    let owner = ObjectIdentifier(page)
    guard let index = pages.firstIndex(where: { $0.owner == owner }) else { return }
    pages[index].keys = keys
    if index == pages.count - 1 { applyVisibleKeys(keys) }
  }

  private func applyVisibleKeys(_ keys: Set<String>?) {
    visibleKeys = keys
    guard let keys else { return }
    for (key, pause) in pauseHandlers where !keys.contains(key) {
      pause()
    }
    for (key, resume) in resumeHandlers where keys.contains(key) {
      resume()
    }
  }

  /// 自动起播前查可见性：预取/复用的行可能已经上报过可视集且不在其中。
  func isVisible(key: String) -> Bool {
    guard let visibleKeys else { return true }
    return visibleKeys.contains(key)
  }
}
