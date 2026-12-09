// TiebaTabBarScrollBehavior —— 滑动时底栏的三种行为（设置 → 导航与刷新 → 滑动时底栏）
//
// · fixed：底栏一直显示（tabBarMinimizeBehavior = .never）。
// · minimize：手指上滑时收成小胶囊（iOS 26 系统能力 .onScrollDown；17/18 上底栏常驻）。
// · hide：手指上滑时整条底栏藏起来，往回滑或回到顶部时出现（iOS 18 起的 setTabBarHidden）。
//
// 偏好键 tabBarScrollBehavior；没设置过时沿用旧开关 tabBarMinimizeEnabled（开 → minimize，关 → fixed）。
// hide 档只观察「当前 tab 根屏」的主滚动视图（TiebaRouteHostViewController.syncContentScrollView
// 交给 TiebaTabBarScrollHider）；二级页的底栏仍由 TiebaNavigator.syncTabChrome 统一管。
import UIKit

enum TiebaTabBarScrollBehavior: String, CaseIterable, Sendable {
  case fixed
  case minimize
  case hide

  static let preferenceKey = "tabBarScrollBehavior"
  /// 旧版「底栏滚动收纳」开关：只在新键缺失时用来推断。
  static let legacyPreferenceKey = "tabBarMinimizeEnabled"

  static var current: TiebaTabBarScrollBehavior {
    if let raw = TiebaPreferenceSnapshot.string(preferenceKey), let value = Self(rawValue: raw) {
      return value
    }
    return TiebaPreferenceSnapshot.bool(legacyPreferenceKey, default: true) ? .minimize : .fixed
  }

  /// 设置页选择器的档位（顺序即显示顺序）。
  static let options: [(value: String, label: String)] = [
    ("minimize", "收起"),
    ("hide", "隐藏"),
    ("fixed", "固定"),
  ]
}

/// 「隐藏」档的执行者：观察当前 tab 根屏主滚动视图的 contentOffset，
/// 手指上滑累计超过阈值就藏底栏，往回滑超过阈值或回到顶部就放出来。
@MainActor
final class TiebaTabBarScrollHider {
  static let shared = TiebaTabBarScrollHider()

  /// 真正改底栏可见性的地方（TiebaNavigator 注入：只在手机形态、根屏时调 setTabBarHidden）。
  var applyHidden: ((Bool) -> Void)?

  private weak var scrollView: UIScrollView?
  private var observation: NSKeyValueObservation?
  /// 方向判定的参照点：显示时记滑到过的最上沿，隐藏时记滑到过的最下沿。
  private var anchorY: CGFloat = 0
  private(set) var isHidden = false
  /// 累计滑动超过这个距离才翻转，避免手指抖动时底栏闪。
  private let threshold: CGFloat = 28

  private init() {}

  /// 跟踪某个滚动视图（同一个不重复挂）；不在「隐藏」档时停止跟踪并确保底栏显示。
  func track(_ newScrollView: UIScrollView?) {
    guard TiebaTabBarScrollBehavior.current == .hide else {
      stop()
      return
    }
    guard newScrollView !== scrollView else { return }
    observation = nil
    scrollView = newScrollView
    reveal()
    guard let newScrollView else { return }
    anchorY = newScrollView.contentOffset.y
    observation = newScrollView.observe(\.contentOffset, options: [.new]) { [weak self] observed, _ in
      MainActor.assumeIsolated {
        self?.handle(observed)
      }
    }
  }

  /// 停止跟踪并把底栏放出来（换档时）。
  func stop() {
    observation = nil
    scrollView = nil
    reveal()
  }

  /// 转场已经改了底栏可见性（进二级页藏、回根屏显示）：只同步记账，不再调 applyHidden。
  func syncExternal(hidden: Bool) {
    isHidden = hidden
    if let scrollView { anchorY = scrollView.contentOffset.y }
  }

  private func reveal() {
    guard isHidden else { return }
    isHidden = false
    applyHidden?(false)
  }

  private func handle(_ observed: UIScrollView) {
    let top = -observed.adjustedContentInset.top
    let bottom = max(
      top,
      observed.contentSize.height - observed.bounds.height + observed.adjustedContentInset.bottom
    )
    // 底部回弹区按最底处算：回弹往回走时不能被当成「往回滑」。
    let y = min(observed.contentOffset.y, bottom)
    // 贴顶（含下拉刷新）一律显示。
    if y <= top + 4 {
      anchorY = y
      reveal()
      return
    }
    // 只认用户的拖动与惯性：程序化改 offset（换数据、回顶动画）不触发隐藏。
    guard observed.isDragging || observed.isDecelerating else {
      anchorY = y
      return
    }
    if isHidden {
      anchorY = max(anchorY, y)
      if anchorY - y > threshold {
        anchorY = y
        reveal()
      }
    } else {
      anchorY = min(anchorY, y)
      if y - anchorY > threshold {
        anchorY = y
        isHidden = true
        applyHidden?(true)
      }
    }
  }
}
