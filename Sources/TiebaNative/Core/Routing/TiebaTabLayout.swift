/// rawValue 与 TiebaRoute.name 一致。显示顺序和路由号彼此独立。
enum TiebaMainTab: String, CaseIterable, Sendable {
  case explore, index, notifications, profile

  var title: String {
    switch self {
    case .explore: return "首页"
    case .index: return "关注的吧"
    case .notifications: return "消息"
    case .profile: return "我的"
    }
  }

  var symbol: String {
    switch self {
    case .explore: return "house"
    case .index: return "square.grid.2x2"
    case .notifications: return "bell"
    case .profile: return "person"
    }
  }
}

/// 延续旧 tabOrder 的逗号格式。隐藏项用减号标记并保留位置，一次写入就能保存整个布局。
struct TiebaTabLayout: Equatable, Sendable {
  static let key = "tabOrder"
  private(set) var order: [TiebaMainTab] = []
  private(set) var hidden: Set<TiebaMainTab> = []

  init(stored: String = "") {
    for token in stored.split(separator: ",") {
      let off = token.first == "-"
      let name = off ? token.dropFirst() : token
      guard let tab = TiebaMainTab(rawValue: String(name)), !order.contains(tab) else { continue }
      order.append(tab)
      if off { hidden.insert(tab) }
    }
    // 旧版顺序可能不完整。损坏的备份不能让所有页面都消失。
    for tab in TiebaMainTab.allCases where !order.contains(tab) { order.append(tab) }
    if hidden.count == order.count { hidden.removeAll() }
  }

  var stored: String {
    order.map { (hidden.contains($0) ? "-" : "") + $0.rawValue }.joined(separator: ",")
  }
  var visible: [TiebaMainTab] { order.filter { !hidden.contains($0) } }
  var profileShortcut: TiebaMainTab? { hidden.contains(.profile) ? visible.first : nil }

  func resolvedTab(_ preferred: String) -> TiebaMainTab {
    if let tab = TiebaMainTab(rawValue: preferred), !hidden.contains(tab) { return tab }
    return visible.first ?? .explore
  }

  @discardableResult
  mutating func setVisible(_ show: Bool, tab: TiebaMainTab) -> Bool {
    if show {
      hidden.remove(tab)
    } else {
      guard hidden.contains(tab) || visible.count > 1 else { return false }
      hidden.insert(tab)
    }
    return true
  }

  mutating func move(from: Int, to: Int) {
    guard order.indices.contains(from), order.indices.contains(to), from != to else { return }
    let tab = order.remove(at: from)
    order.insert(tab, at: to)
  }

  /// iPad 侧边栏只交回可见项的排列。隐藏项的位置保持不变。
  mutating func reorderVisible(_ names: [String]) {
    let reordered = names.compactMap(TiebaMainTab.init(rawValue:))
    let current = visible
    guard reordered.count == names.count, reordered.count == current.count,
          Set(reordered) == Set(current) else { return }
    let slots = order.indices.filter { !hidden.contains(order[$0]) }
    for (index, tab) in zip(slots, reordered) { order[index] = tab }
  }
}
