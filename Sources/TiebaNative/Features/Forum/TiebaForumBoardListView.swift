import JXPagingView
import UIKit

// MARK: - 板块子页列表（F-A：JXPagingView 的横向子页）

/// 一个板块子页 = 现有 `TiebaKindListContentView` 的薄包装。
///
/// 职责只有四件：
/// 1. 实现 `JXPagingViewListViewDelegate`，把 `TiebaKindListContentView` 内层的
///    collection view 交给 JXPagingView 做纵向手势联动；
/// 2. 把列表事件/滚动回调按板块下标转发给吧页 VC；
/// 3. 横滑落位（`listDidAppear`）时通知 VC 同步吸顶栏选中态与顶部页头；
/// 4. 触顶继续下拉的兜底回调交给 VC（列表顶部下拉展开吧头现由 JXPagingListRefreshView
///    配合主表同时识别的拖动手势原生完成；吧头完全展开（main == 0）后才轮到列表自己的下拉刷新）。
///
/// 列表渲染、行测量、分页页键全部复用 `TiebaKindListContentView`，本文件不允许
/// 出现任何行构造/布局逻辑（避免与吧页主列表出现两份实现）。
@MainActor
final class TiebaForumBoardListView: UIView, JXPagingViewListViewDelegate {
  /// 板块下标（与 `TiebaForumViewController.currentTab` 同一口径）。
  let boardIndex: Int

  /// 复用既有列表视图：行渲染/页键/页头/下拉刷新都在里面。
  let content: TiebaKindListContentView

  /// 列表事件（行点击、菜单、触底、刷新请求……）按板块下标转发。
  var onListEvent: ((Int, TiebaKindListEvent) -> Void)?
  /// 纵向滚动（FAB 显隐、触顶回弹、页头拉回都靠它）。
  var onScroll: ((Int, UIScrollView) -> Void)?
  /// 板块已经出现在可视区（横滑落位/程序化切换时触发）：VC 用来同步吸顶栏与首次加载。
  var onDidAppear: ((Int) -> Void)?
  /// 列表在顶部继续下拉：只是兜底，交给 VC 在主表没被拖时把 mainTableView 往 0 搬、恢复吧头。
  /// 正常路径由 JXPagingListRefreshView + 主表同时识别的拖动手势原生展开；吧头完全展开
  /// （main == 0）后，列表自己的下拉刷新才开始起作用。
  var onOverscrollTop: ((Int, UIScrollView) -> Void)?

  /// JXPagingView 在 `pagingView(_:initListAtIndex:)` 里注入的滚动回调。
  private var listScrollCallback: ((UIScrollView) -> Void)?
  /// 内层 collection view 缓存（listScrollView 会被 JXPagingView 高频调用）。
  private var cachedScrollView: UIScrollView?

  /// 本板块的加载 / 空 / 错提示。分页就绪后吧页不再用全屏状态页（会盖住吧头和板块栏），
  /// 而列表一条都没有时连页脚（转圈、重试）都不显示 —— 不挂这一层，首屏加载中、拿不到帖子、
  /// 加载失败三种情况看上去都是同一片空白，也没有重试入口。贴顶放，不随列表滚动。
  private var listState: (key: String, overlay: UIView)?

  init(boardIndex: Int) {
    self.boardIndex = boardIndex
    self.content = TiebaKindListContentView()
    super.init(frame: .zero)
    content.translatesAutoresizingMaskIntoConstraints = false
    addSubview(content)
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: leadingAnchor),
      content.trailingAnchor.constraint(equalTo: trailingAnchor),
      content.topAnchor.constraint(equalTo: topAnchor),
      content.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    content.horizontalInset = 0
    content.entranceAnimationEnabled = false
    content.onListEvent = { [weak self] event in
      guard let self else { return }
      self.onListEvent?(self.boardIndex, event)
    }
    content.onScroll = { [weak self] scrollView in
      guard let self else { return }
      self.onScroll?(self.boardIndex, scrollView)
      self.listScrollCallback?(scrollView)
      let minY = -scrollView.adjustedContentInset.top
      if scrollView.isDragging, scrollView.contentOffset.y < minY - 1 {
        self.onOverscrollTop?(self.boardIndex, scrollView)
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // MARK: - 列表外壳接口

  func scrollToTop(animated: Bool) {
    content.scrollToTop(animated: animated)
  }

  func endRefreshing() {
    content.endRefreshing()
  }

  /// 挂一条提示（空 / 错，见 TiebaContentUnavailable）。`key` 相同且已在显示就不重设：
  /// 每次发布行都会重算提示，重设同一份配置会让转圈重新开始、按钮闪一下。
  func showListState(_ configuration: UIContentUnavailableConfiguration, key: String) {
    guard listState?.key != key else { return }
    showOverlay(UIContentUnavailableView(configuration: configuration), key: key)
  }

  /// 首屏只提供一个可读的「正在加载」。空态、错误态仍用系统视图，保留重试按钮。
  func showLoadingState() {
    guard listState?.key != "loading" else { return }
    showOverlay(TiebaForumLoadingView(frame: .zero), key: "loading")
  }

  private func showOverlay(_ overlay: UIView, key: String) {
    removeStateOverlay()
    overlay.translatesAutoresizingMaskIntoConstraints = false
    addSubview(overlay)
    NSLayoutConstraint.activate([
      overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
      overlay.topAnchor.constraint(equalTo: topAnchor, constant: 24),
      overlay.heightAnchor.constraint(equalToConstant: 280),
    ])
    listState = (key, overlay)
    notifyStateChange()
  }

  func hideListState() {
    guard listState != nil else { return }
    removeStateOverlay()
    notifyStateChange()
  }

  private func notifyStateChange() {
    guard window != nil, !accessibilityElementsHidden else { return }
    UIAccessibility.post(notification: .layoutChanged, argument: nil)
  }

  private func removeStateOverlay() {
    guard let overlay = listState?.overlay else { return }
    (overlay as? TiebaForumLoadingView)?.stop()
    overlay.accessibilityElementsHidden = true
    overlay.isHidden = true
    overlay.removeFromSuperview()
    listState = nil
  }

  /// 内层 collection view（JXPagingView 需要它做纵向滚动接管）。
  func scrollView() -> UIScrollView {
    if let cachedScrollView { return cachedScrollView }
    // 列表尚未完成布局时的兜底（正常不会走到：ContentView init 即挂 collection）。
    let found = findScrollView(in: content) ?? UIScrollView()
    cachedScrollView = found
    return found
  }

  private func findScrollView(in root: UIView) -> UIScrollView? {
    if let scrollView = root as? UIScrollView { return scrollView }
    for subview in root.subviews {
      if let found = findScrollView(in: subview) { return found }
    }
    return nil
  }

  // MARK: - JXPagingViewListViewDelegate

  func listView() -> UIView { self }

  func listScrollView() -> UIScrollView { scrollView() }

  func listViewDidScrollCallback(callback: @escaping (UIScrollView) -> Void) {
    listScrollCallback = callback
  }

  func listScrollViewWillResetContentOffset() {
    // JXPagingView 把子列表滚回顶部时（页头展开态）：只重置偏移，不清数据。
  }

  func listWillAppear() {
    // 首次创建 / 横滑将出现：不主动加载，由 onDidAppear 统一触发（避免拖动中途发请求）。
  }

  func listDidAppear() {
    onDidAppear?(boardIndex)
  }

  func listWillDisappear() {}

  func listDidDisappear() {}
}

/// 分页器外层表格可能保留系统占位视图的转圈和标签。用自己持有的两个控件，
/// 在撤下前清空它们的内容，避免读屏同时报出加载提示和已经显示的帖子。
private final class TiebaForumLoadingView: UIView {
  private let spinner = UIActivityIndicatorView(style: .large)
  private let label = UILabel()

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    spinner.isAccessibilityElement = false
    label.text = "正在加载"
    label.font = .preferredFont(forTextStyle: .body)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .secondaryLabel
    label.numberOfLines = 0
    label.textAlignment = .center
    label.isAccessibilityElement = true
    let stack = UIStackView(arrangedSubviews: [spinner, label])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
    ])
    spinner.startAnimating()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func stop() {
    spinner.stopAnimating()
    label.isAccessibilityElement = false
    label.accessibilityLabel = nil
    label.text = nil
  }
}
