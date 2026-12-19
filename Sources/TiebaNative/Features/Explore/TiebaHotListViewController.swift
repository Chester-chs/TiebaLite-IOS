// 发现 tab 的「热榜」段（旧实现）：热门话题
// 横向胶囊 + 分类 Tab + 排名帖列表；数据 TiebaFeedAPI.hotThreadList。
import UIKit

final class TiebaHotListViewController: UIViewController, TiebaTabReselectable {
  lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
  let refreshControl = UIRefreshControl()
  let stateView = TiebaStateContentView()
  /// 供发现页 chrome 收缩的只读滚动位置。
  var chromeScrollOffsetY: CGFloat = 0
  var onChromeScrollChange: ((CGFloat) -> Void)?
  /// 父页顶栏（状态栏 + 标题 + 分段）占掉的高度，由 TiebaExploreViewController 下发。
  var chromeTopInset: CGFloat = 0 {
    didSet {
      guard abs(oldValue - chromeTopInset) > 0.5 else { return }
      applyInsets()
    }
  }
  var needsTopAnchorAfterRefresh = false
  var topAnchorGeneration = 0

  var topics: [TiebaFeedAPI.Hot.Topic] = []
  var tabs: [TiebaFeedAPI.Hot.Tab] = []
  var threads: [TiebaFeedAPI.Hot.Thread] = []
  /// 切换中先高亮目标，成功后才替换列表归属。失败时退回原分类，页脚仍重试目标分类。
  var displayedTab = "all"
  var pendingTab: String?
  var retryTab: String?
  var activeTab: String { pendingTab ?? displayedTab }
  var hasListOrTabs: Bool { !threads.isEmpty || !tabs.isEmpty }
  var isReloading: Bool { pendingTab != nil && hasListOrTabs }
  /// 请求代号：加载中点第二个分类时旧响应必须丢弃（否则列表停在旧 tab）。
  var requestSeq = 0
  /// 空态和列表的淡入淡出也会被删行等本地操作打断，单独标记最后一次切换。
  var transitionSeq = 0

  var footerState: TiebaKindFooterState {
    guard hasListOrTabs else { return .hidden }
    if isReloading, threads.isEmpty { return .hidden }
    if retryTab != nil { return .retry }
    return threads.isEmpty ? .empty : .none
  }
  /// 首屏 fluid 入场（照帖子页/首页）：只在首次拿到内容的这一批可见行播一次，
  /// 滚动进屏不重播（与入口动画偏好无关，纯首屏装饰）。
  var entrancePending = false
  var hasPlayedEntrance = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    stateView.isDark = TiebaChromeTheme.current.dark
    stateView.tintColor = TiebaExploreSurface.brandForeground
    stateView.onButtonPress = { [weak self] _ in self?.reload() }
    stateView.isHidden = true
    // 热榜骨架：通用列表行（旧实现同款：row 变体、8 行）
    stateView.skeletonVariant = .row
    stateView.skeletonInsets = UIEdgeInsets(top: 8, left: 16, bottom: 0, right: 16)
    collectionView.backgroundColor = .clear
    collectionView.dataSource = self
    collectionView.delegate = self
    collectionView.alwaysBounceVertical = true
    collectionView.contentInsetAdjustmentBehavior = .never
    collectionView.decelerationRate = TiebaMotionSpec.Scroll.systemDecelerationRate
    collectionView.register(TiebaHotListCell.self, forCellWithReuseIdentifier: TiebaHotListCell.reuseIdentifier)
    collectionView.register(
      TiebaHotHeaderView.self,
      forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
      withReuseIdentifier: TiebaHotHeaderView.reuseIdentifier
    )
    collectionView.register(
      TiebaHotFooterView.self,
      forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
      withReuseIdentifier: TiebaHotFooterView.reuseIdentifier
    )
    refreshControl.tintColor = TiebaChromeTheme.current.tint
    refreshControl.addTarget(self, action: #selector(handleRefreshControl), for: .valueChanged)
    collectionView.refreshControl = refreshControl
    for subview in [collectionView, stateView] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    NSLayoutConstraint.activate([
      collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      collectionView.topAnchor.constraint(equalTo: view.topAnchor),
      collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.topAnchor.constraint(equalTo: view.topAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    reload()
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyInsets()
  }
}
