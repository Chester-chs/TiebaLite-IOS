// 楼中楼（旧实现）：数据 TiebaThreadAPI.floor（pbFloor）。
// 视觉结构 = 固定父楼上下文摘要 + 子回复无连线列表；父楼不再占主列表第 0 行，
// 子回复用 TiebaPostRowView 的 reply role（头像列 + body 列 + 楼层徽标）渲染。
// 分页/点赞/父楼图片查看器/顶栏回顶全在原生；媒体互斥沿用 TiebaThreadMediaCoordinator。
import UIKit

final class TiebaSubpostsViewController: TiebaPostListPageController, TiebaNativeScreen {
  var screenTitle: String? {
    displayFloor.isEmpty ? "楼中楼" : "第\(displayFloor)楼"
  }
  /// 表单顶栏（照 cilicili「评论回复」弹窗）：左关闭、右刷新；「打开原帖」排在刷新左边。
  /// 栏按钮只建一次：宿主每次同步顶栏都会来取，现造新对象会让它每次都当成"变了"重设一遍。
  var screenLeftBarItems: [UIBarButtonItem]? { retinted([closeItem]) }
  var screenRightBarItems: [UIBarButtonItem]? { retinted([refreshItem] + openThreadItems) }
  /// 按钮只建一次，颜色却要跟着主题 / 深浅色走：宿主每次来取时对一下。
  private func retinted(_ items: [UIBarButtonItem]) -> [UIBarButtonItem] {
    let tint = TiebaChromeTheme.current.navTint
    for item in items where item.tintColor != tint { item.tintColor = tint }
    return items
  }
  private lazy var closeItem = closeBarItem()
  private lazy var refreshItem = refreshBarItem()
  private lazy var openThreadItems = openThreadBarItem() ?? []

  private let threadId: String
  private let postId: String
  private let forumId: String
  private let threadAuthorId: String
  private let forumName: String
  private let threadTitle: String

  /// 父楼（pbFloor 的 floorPost；旧实现父帖缓存的权威替代）。
  private var floorPost: TiebaThreadPost?
  private var subPosts: [TiebaThreadPost] = []
  /// 服务端给的楼中楼总条数，随每页更新，0 = 未下发。
  private var replyCount = 0
  private var displayFloor = ""
  /// 会话区一条都显示不出来时，已经自动往后找了几页（见 fillEmptyConversation）。
  private var autoFilledPages = 0
  private static let maxAutoFilledPages = 3

  /// 父楼作为固定上下文摘要，不参与主列表行排布；子回复才进入 conversation list。
  private let topBackdrop = UIView()
  private let parentHost = UIView()
  private let parentSurface = UIView()
  private let parentRow = TiebaPostRowView()
  private let emptySurface = UIView()
  private let conversationEmptyView = UIContentUnavailableView(configuration: .empty())
  private var parentModel: TiebaPostRowModel?
  private var parentHeightConstraint: NSLayoutConstraint?
  private var parentLeadingConstraint: NSLayoutConstraint?
  private var parentTrailingConstraint: NSLayoutConstraint?
  /// 父楼当前的上移量（= 列表滚动量，钳在 0…父楼高）。见 updateParentHeaderOffset。
  private var lastParentTravel: CGFloat = 0
  private var emptyLeadingConstraint: NSLayoutConstraint?
  private var emptyTrailingConstraint: NSLayoutConstraint?

  /// 父楼摘要下方的回复计数与父楼一同滑走。
  private let parentSectionHeader = UIView()
  private let parentSectionLabel = UILabel()
  /// E6 父楼展开态：父楼模型会因宽度/主题变化重建，用户点过「展开全文」不该被折回去。
  private var parentContextExpanded = false
  /// 转场（push/pop 动画）或离屏期间收到的主题变化不立刻整表刷新：只记一笔，
  /// 等下一次 viewDidAppear 再落地。刷新会重建行视图与富文本配色，叠在转场帧上就是
  /// 用户看到的「退出楼中楼时闪一下」；转场期间只允许等动画结束后补。
  private var pendingThemeRepublish = false

  private enum ParentHeaderMetrics {
    static let sectionHeight: CGFloat = 32
    /// 有父楼但无子回复的空态：左右/上 16、底 24（安全区之上）、最小高度 220。
    static let emptyHorizontalInset: CGFloat = TiebaDesignSystem.Space.m
    static let emptyTopInset: CGFloat = TiebaDesignSystem.Space.m
    static let emptyBottomInset: CGFloat = TiebaDesignSystem.Space.l
    static let emptyMinHeight: CGFloat = 220
  }

  private var parentChromeHeight: CGFloat { ParentHeaderMetrics.sectionHeight }

  override var skeletonVariant: TiebaSkeletonVariant { .subpost }
  /// 浮条停靠位 = 安全区底 + Space.l(24)，与基类默认一致但不再靠魔法数。
  override var pillBottomInset: CGFloat { TiebaDesignSystem.Space.l }

  override var reachEndThreshold: CGFloat { 0.5 }
  override var emptySecondaryText: String { "成为第一个加入这场对话的人" }

  /// 类型化入口：floor = nil 表示楼层未知（显示「第?楼」，首包后由 floorPost.floor 补）。
  init(
    threadId: String,
    postId: String,
    forumId: String,
    floor: Int?,
    threadAuthorId: String,
    forumName: String,
    threadTitle: String
  ) {
    self.threadId = threadId
    self.postId = postId
    self.forumId = forumId
    self.displayFloor = floor.map(String.init) ?? ""
    self.threadAuthorId = threadAuthorId
    self.forumName = forumName
    self.threadTitle = threadTitle
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func installParentContext() {
    // 顶栏/状态栏区域先铺一层不透明页面底色：列表仍可滚到父楼下方，
    // 但绝不会从透明导航栏和父楼卡片上方穿出来。
    topBackdrop.translatesAutoresizingMaskIntoConstraints = false
    topBackdrop.backgroundColor = .systemGroupedBackground
    topBackdrop.isUserInteractionEnabled = false
    view.addSubview(topBackdrop)

    parentHost.translatesAutoresizingMaskIntoConstraints = false
    parentHost.isHidden = true
    // 父楼宿主遮住下方滚动内容，圆角卡面由 parentRow 自己画。
    parentHost.backgroundColor = .systemGroupedBackground
    view.addSubview(parentHost)

    parentSurface.translatesAutoresizingMaskIntoConstraints = false
    parentSurface.backgroundColor = .clear
    parentHost.addSubview(parentSurface)

    parentRow.translatesAutoresizingMaskIntoConstraints = false
    parentRow.onEvent = { [weak self] event in
      self?.handleParentContextEvent(event)
    }
    // E6：父楼正文默认 5 行（截断与「展开全文」几何由 TiebaPostRowPlan 量），点展开时
    // 原地换成 contextExpanded 模型，不重新请求、不重建列表。
    parentRow.onExpandContext = { [weak self] in
      self?.expandParentContext()
    }
    parentSurface.addSubview(parentRow)

    // 父楼底部 chrome：32pt 计数条（「全部 N 条回复」），直接铺在页面画布上。
    parentSectionHeader.translatesAutoresizingMaskIntoConstraints = false
    parentSectionHeader.backgroundColor = .clear
    parentSectionHeader.isUserInteractionEnabled = false
    parentHost.addSubview(parentSectionHeader)
    parentSectionLabel.translatesAutoresizingMaskIntoConstraints = false
    parentSectionLabel.font = TiebaFont.with(size: TiebaDesignSystem.Typography.meta, weight: .medium)
    parentSectionLabel.textColor = .secondaryLabel
    parentSectionLabel.text = "全部回复"
    parentSectionLabel.accessibilityTraits = .header
    parentSectionHeader.addSubview(parentSectionLabel)

    let height = parentHost.heightAnchor.constraint(
      equalToConstant: parentChromeHeight
    )
    // 父楼与子回复共用列表宽度，外边和头像列都由行模型决定。
    let leading = parentSurface.leadingAnchor.constraint(
      equalTo: parentHost.leadingAnchor,
      constant: 0
    )
    let trailing = parentSurface.trailingAnchor.constraint(
      equalTo: parentHost.trailingAnchor,
      constant: 0
    )
    parentHeightConstraint = height
    parentLeadingConstraint = leading
    parentTrailingConstraint = trailing
    NSLayoutConstraint.activate([
      topBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
      topBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topBackdrop.bottomAnchor.constraint(equalTo: parentHost.topAnchor),
      parentHost.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      parentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      parentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      height,
      parentSurface.topAnchor.constraint(equalTo: parentHost.topAnchor),
      parentSurface.bottomAnchor.constraint(equalTo: parentSectionHeader.topAnchor),
      parentSectionHeader.leadingAnchor.constraint(equalTo: parentHost.leadingAnchor),
      parentSectionHeader.trailingAnchor.constraint(equalTo: parentHost.trailingAnchor),
      parentSectionHeader.heightAnchor.constraint(
        equalToConstant: ParentHeaderMetrics.sectionHeight
      ),
      parentSectionLabel.leadingAnchor.constraint(
        equalTo: parentSurface.leadingAnchor,
        constant: TiebaPostRowLayout.cardMarginH + TiebaPostRowLayout.cardPadding
      ),
      parentSectionLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: parentSurface.trailingAnchor,
        constant: -(TiebaPostRowLayout.cardMarginH + TiebaPostRowLayout.cardPadding)
      ),
      parentSectionLabel.centerYAnchor.constraint(equalTo: parentSectionHeader.centerYAnchor),
      parentSectionHeader.bottomAnchor.constraint(equalTo: parentHost.bottomAnchor),
      leading,
      trailing,
      parentRow.leadingAnchor.constraint(equalTo: parentSurface.leadingAnchor),
      parentRow.trailingAnchor.constraint(equalTo: parentSurface.trailingAnchor),
      parentRow.topAnchor.constraint(equalTo: parentSurface.topAnchor),
      parentRow.bottomAnchor.constraint(equalTo: parentSurface.bottomAnchor),
    ])

    emptySurface.translatesAutoresizingMaskIntoConstraints = false
    // 空态与回复计数条使用同一分组底。
    emptySurface.backgroundColor = .clear
    emptySurface.layer.cornerRadius = 0
    emptySurface.layer.cornerCurve = .continuous
    emptySurface.layer.borderWidth = 0
    emptySurface.layer.borderColor = UIColor.clear.cgColor
    emptySurface.clipsToBounds = false
    emptySurface.isHidden = true
    view.addSubview(emptySurface)

    conversationEmptyView.configuration = makeEmptyConfiguration()
    conversationEmptyView.backgroundColor = .clear
    conversationEmptyView.translatesAutoresizingMaskIntoConstraints = false
    emptySurface.addSubview(conversationEmptyView)

    let emptyLeading = emptySurface.leadingAnchor.constraint(
      equalTo: view.leadingAnchor,
      constant: ParentHeaderMetrics.emptyHorizontalInset
    )
    let emptyTrailing = emptySurface.trailingAnchor.constraint(
      equalTo: view.trailingAnchor,
      constant: -ParentHeaderMetrics.emptyHorizontalInset
    )
    emptyLeadingConstraint = emptyLeading
    emptyTrailingConstraint = emptyTrailing
    let emptyBottom = emptySurface.bottomAnchor.constraint(
      equalTo: view.safeAreaLayoutGuide.bottomAnchor,
      constant: -ParentHeaderMetrics.emptyBottomInset
    )
    emptyBottom.priority = .defaultHigh
    let emptyMinHeight = emptySurface.heightAnchor.constraint(
      greaterThanOrEqualToConstant: ParentHeaderMetrics.emptyMinHeight
    )
    emptyMinHeight.priority = .defaultHigh
    NSLayoutConstraint.activate([
      emptySurface.topAnchor.constraint(
        equalTo: parentHost.bottomAnchor,
        constant: ParentHeaderMetrics.emptyTopInset
      ),
      emptyLeading,
      emptyTrailing,
      emptyBottom,
      emptyMinHeight,
      conversationEmptyView.leadingAnchor.constraint(equalTo: emptySurface.leadingAnchor),
      conversationEmptyView.trailingAnchor.constraint(equalTo: emptySurface.trailingAnchor),
      conversationEmptyView.topAnchor.constraint(equalTo: emptySurface.topAnchor),
      conversationEmptyView.bottomAnchor.constraint(equalTo: emptySurface.bottomAnchor),
    ])
    // 状态栏那块底色必须压在最上：父楼会随滚动上移，不挡住它就会从
    // 半透明导航栏下面穿出来。
    view.bringSubviewToFront(topBackdrop)
    // 固定父楼/空态/浮条都是阅读层；toast 必须始终在最上。
    view.bringSubviewToFront(pill)
  }

  /// 父楼摘要落地：`nil` = 没有父楼（藏宿主并把高度压到只剩固定 chrome）。
  ///
  /// 高度 = 父楼行高 + 回复计数条，与
  /// `installParentContext` 里的约束一一对应；只改约束常量、不重建视图，所以
  /// 点赞/主题切换/展开全文都不会重绑父楼行。
  private func applyParentContext(model: TiebaPostRowModel?) {
    parentModel = model
    guard let model else {
      parentHost.isHidden = true
      parentHeightConstraint?.constant = parentChromeHeight
      return
    }
    parentHost.isHidden = false
    parentRow.apply(model: model)
    // E6 32pt 吸顶计数条：楼层本体在这个接口里常不带条数，总数在分页信息里。只用已加载的
    // 条数会把「86 条」显示成第一页的「27」。
    let total = max(replyCount, model.post.subPostNum, subPosts.count)
    parentSectionLabel.text = total > 0 ? "全部回复 · \(total)" : "全部回复"
    parentHeightConstraint?.constant = model.measuredHeight + parentChromeHeight
    // 高度变了要按新高度重新钳一次上移量：点赞/换字号/展开全文会让父楼长高，
    // 此时如果已经滚走，直接 isHidden=false 会把父楼"弹"回屏幕。
    applyParentHeaderOffset()
  }

  /// E6：父楼正文默认 5 行（Plan 负责截断），点「展开全文」原地展开 ——
  /// 不重新请求、不重建列表，只把父楼模型换成 `contextExpanded` 版本并重算固定上下文高度。
  private func expandParentContext() {
    guard let model = parentModel, model.contextExpanded == false else { return }
    parentContextExpanded = true
    let expanded = model.expandedContext()
    parentModel = expanded
    parentRow.apply(model: expanded)
    parentHeightConstraint?.constant = expanded.measuredHeight + parentChromeHeight
    applyParentHeaderOffset()
    // 列表顶部让位的高度必须跟着长高：不重算 contentInset，子回复会被展开的父楼盖住。
    applyInsets()
    view.setNeedsLayout()
  }

  /// 按 lastParentTravel 落一次父楼位移与显隐（高度变化后也要重算）。
  private func applyParentHeaderOffset() {
    guard parentModel != nil else { return }
    let height = parentHeightConstraint?.constant ?? 0
    guard height > 0 else { return }
    let travel = min(lastParentTravel, height)
    parentHost.transform = CGAffineTransform(translationX: 0, y: -travel)
    // 完全滑出后藏起来：列表回弹时父楼不该在内容上再露一条边。
    parentHost.isHidden = travel >= height - 0.5
  }

  /// 有父楼但没有楼中楼：父楼摘要继续钉在顶部，只有 conversation 区换空态。
  /// 不走 `showState(.empty)`——那是整页空态，会把父楼一起藏掉。
  private func showEmptyConversation() {
    stateView.isHidden = true
    skeletonView.isHidden = true
    list.isHidden = true
    conversationEmptyView.configuration = makeEmptyConfiguration()
    emptySurface.isHidden = false
    applyChromeVisibility()
  }

  /// 拿到的回复全被屏蔽规则藏起来了：列表没有行就不会报触底，只能在这里接着往后找。
  /// 连着几页都没有就停下，由用户点「继续加载」。
  private func fillEmptyConversation() {
    guard hasMore, !isLoading, !isLoadingMore, autoFilledPages < Self.maxAutoFilledPages else { return }
    autoFilledPages += 1
    loadMore()
  }

  /// 主题变化（含跟随系统时的实时切换）→ 重取主题重刷自绘色（页面底色/列表色板/页头）。
  /// 转场动画中或视图已离屏时只挂起，等 `viewDidAppear` 再整表刷新：转场帧里改背景色 /
  /// 重建行视图会闪一下（退出楼中楼的观感问题），而离屏时刷新本来也没人看。
  func screenThemeDidChange() {
    guard view.window != nil, transitionCoordinator == nil else {
      pendingThemeRepublish = true
      return
    }
    applyPaletteAndRepublish()
  }

  /// 主题落地：重刷自绘色 + 重建父楼/子回复模型（父楼在 list 之外，只换 label 颜色不够）。
  private func applyPaletteAndRepublish() {
    applyPalette()
    parentModel = nil
    // 宽度闸门与"宽度未就位就暂存"都归 driver，这里只判"已经发布过一页"。
    if pageKey.isEmpty == false {
      publish(fresh: false)
    }
  }

  /// 转场期间积压的主题刷新在动画结束后补一次（只补最后状态，不排队）。
  private func flushPendingThemeRepublishIfNeeded() {
    guard pendingThemeRepublish else { return }
    pendingThemeRepublish = false
    applyPaletteAndRepublish()
  }

  override func applyPalette() {
    super.applyPalette()
    parentSectionLabel.textColor = .secondaryLabel
    emptySurface.backgroundColor = .clear
    emptySurface.layer.borderColor = UIColor.clear.cgColor
    // 空态刷新键是配置值，主题切换后要重建配置才会换 tint。
    conversationEmptyView.configuration = makeEmptyConfiguration()
  }

  /// 空态配置（含跟随主题 tint 的按钮）：装配、换主题、翻页前后都从这里取，色值不漂移。
  private func makeEmptyConfiguration() -> UIContentUnavailableConfiguration {
    if isLoadingMore {
      var loading = UIContentUnavailableConfiguration.loading()
      loading.text = "正在加载后面的回复"
      return loading
    }
    let canLoadMore = hasMore
    var empty = UIContentUnavailableConfiguration.empty()
    empty.image = UIImage(systemName: "bubble.left.and.bubble.right")
    if canLoadMore {
      empty.text = "前面的回复都没能显示"
      empty.secondaryText = "后面还有，可以接着加载"
    } else if !subPosts.isEmpty {
      empty.text = "回复都被屏蔽了"
      empty.secondaryText = "关闭「隐藏屏蔽内容」后可以看到"
    } else {
      empty.text = "还没有楼中楼"
      empty.secondaryText = "成为第一个加入这场对话的人"
    }
    var retry = UIButton.Configuration.filled()
    retry.title = canLoadMore ? "继续加载" : "刷新"
    // E6：空态刷新键跟随主题 tint，不再写死 #0A6CFF（夜间/琥珀主题下会突兀）。
    retry.baseBackgroundColor = TiebaChromeTheme.current.tint
    retry.baseForegroundColor = .white
    empty.button = retry
    empty.buttonProperties.primaryAction = UIAction { [weak self] _ in
      guard let self else { return }
      TiebaSceneHaptics.fire("press")
      if canLoadMore {
        self.autoFilledPages = 0
        self.loadMore()
      } else {
        self.reload()
      }
    }
    return empty
  }

  // MARK: - 生命周期

  override func viewDidLoad() {
    super.viewDidLoad()
    applyPalette()
    installSharedSubviews()
    installParentContext()
    configureSharedList()
    list.onScroll = { [weak self] scrollView in
      self?.updateParentHeaderOffset(scrollView)
    }
    reload()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // 转场期间挂起的主题刷新在这里落地：此时 push/pop 动画已结束，刷新不会闪转场帧。
    flushPendingThemeRepublishIfNeeded()
  }

  /// 列表自带 refreshControl 且 contentInsetAdjustmentBehavior = .never：顶部内白自补。
  override func applyInsets() {
    applyBaseInsets()
    let contextHeight = parentModel == nil ? 0 : (parentHeightConstraint?.constant ?? 0)
    // 顶部让出父楼那一块（父楼随后会随滚动一起滑走，见 updateParentHeaderOffset）。
    list.contentInsetTop = view.safeAreaInsets.top + contextHeight
    list.contentInsetBottom = view.safeAreaInsets.bottom + TiebaDesignSystem.Space.l
    // 父楼与列表同一内容列：不再额外收 12pt（收窄会让父楼比下面的楼中楼窄一圈、
    // 头像/正文整体右偏 12pt —— 用户报的"严重右偏"就是这个）。
    let inset = list.horizontalInset
    parentLeadingConstraint?.constant = inset
    parentTrailingConstraint?.constant = -inset
    emptyLeadingConstraint?.constant = inset
    emptyTrailingConstraint?.constant = -inset
  }

  /// 顶部父楼随列表一起滚走。
  ///
  /// 父楼仍是"列表之外的固定视图"（不进行排布，分页/命中索引都不用动），
  /// 但每帧按滚动量整体上移，位移与内容顶严格同步 —— 观感与"父楼是列表第一行"
  /// 完全一致：用户要求它滑出屏幕，而不是常显。
  private func updateParentHeaderOffset(_ scrollView: UIScrollView) {
    guard parentModel != nil else { return }
    let height = parentHeightConstraint?.constant ?? 0
    guard height > 0 else { return }
    let travel = min(max(scrollView.contentOffset.y + scrollView.contentInset.top, 0), height)
    guard abs(travel - lastParentTravel) > 0.5 else { return }
    lastParentTravel = travel
    applyParentHeaderOffset()
  }

  // MARK: - 数据

  /// 拉一页楼中楼。只带请求要用的值、不碰页面：关窗后请求就不再留着这一页，
  /// 迟到的回复也不会再测量、上屏、停掉别的页面正在放的媒体。
  private static func fetch(
    threadId: String,
    postId: String,
    forumId: String,
    page: Int
  ) async -> Result<TiebaThreadFloorPage, any Error> {
    do {
      return .success(
        try await TiebaThreadAPI.floor(
          threadId: threadId, postId: postId, forumId: forumId, page: page))
    } catch {
      return .failure(error)
    }
  }

  override func reload() {
    // 先取走：这次加载要是被别的加载接管，迟到的收尾不能清掉新一次下拉的标记。
    let isPulled = isUserRefresh
    isUserRefresh = false
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    guard !threadId.isEmpty, !postId.isEmpty else {
      list.endRefreshing()
      showState(.error("缺少帖子或楼层 ID"))
      return
    }
    isLoading = true
    // 在途的翻页到此作废，由这次请求接手翻页标记和页脚。
    isLoadingMore = false
    loadGeneration += 1
    let generation = loadGeneration
    let edits = editRevision
    if rowPosts.isEmpty {
      emptySurface.isHidden = true
      showState(.loading)
    }
    let tid = threadId, pid = postId, fid = forumId
    Task { @MainActor [weak self] in
      let result = await Self.fetch(threadId: tid, postId: pid, forumId: fid, page: 1)
      guard let self, self.isCurrent(generation) else { return }
      defer {
        self.isLoading = false
        self.list.endRefreshing()
      }
      switch result {
      case .success(let page):
        self.apply(page, replacing: true, generation: generation, editsBefore: edits)
        if isPulled, self.isOnScreen { TiebaSceneHaptics.fire("toggle") }
      case .failure(let error):
        if self.rowPosts.isEmpty, self.parentModel == nil {
          self.emptySurface.isHidden = true
          self.showState(.error(error.localizedDescription))
        } else {
          if self.rowPosts.isEmpty {
            self.showEmptyConversation()
          }
          self.list.footerState = self.restingFooter
          self.pill.showResult(success: false, text: "加载失败")
        }
      }
    }
  }

  override func loadMore() {
    guard hasMore, !isLoading, !isLoadingMore, currentPage > 0 else { return }
    isLoadingMore = true
    list.footerState = .loading
    // 会话区空着时看不到页脚，加载中要写在空态里。
    if !emptySurface.isHidden { showEmptyConversation() }
    let generation = loadGeneration
    let edits = editRevision
    let nextPage = currentPage + 1
    let tid = threadId, pid = postId, fid = forumId
    Task { @MainActor [weak self] in
      let result = await Self.fetch(threadId: tid, postId: pid, forumId: fid, page: nextPage)
      // 期间已整页替换：翻页标记和 footer 都交给新代际。
      guard let self, self.isCurrent(generation) else { return }
      switch result {
      case .success(let page):
        self.apply(page, replacing: false, generation: generation, editsBefore: edits)
        self.isLoadingMore = false
      case .failure:
        self.isLoadingMore = false
        // 失败时留一颗可点的「重试」：.more 态没有按钮。
        self.list.footerState = .retry
        if !self.emptySurface.isHidden { self.showEmptyConversation() }
        self.pill.showResult(success: false, text: "加载失败")
      }
    }
  }

  /// 没有请求在途时页脚该有的样子。
  private var restingFooter: TiebaKindFooterState {
    subPosts.isEmpty ? .none : (hasMore ? .more : .none)
  }

  /// editsBefore = 发请求时的 editRevision：之后在本机点的赞，响应里还没有。
  private func apply(
    _ response: TiebaThreadFloorPage,
    replacing: Bool,
    generation: Int,
    editsBefore: Int
  ) {
    guard generation == loadGeneration else { return }
    var page = response
    // 楼层号要先定下来：父楼是不是首楼、赞记在哪一条上都看它（见 parentLikeItem）。
    if displayFloor.isEmpty, let floor = page.floorPost?.floor, floor > 0 {
      displayFloor = String(floor)
      if let host = parent as? TiebaRouteHostViewController { host.syncNativeScreenChrome() }
    }
    restoreLocalState(in: &page, since: editsBefore)
    if replacing {
      // 服务端偶尔不带楼层本体：已有的父楼留着，不能一刷新就没了。
      floorPost = page.floorPost ?? floorPost
      subPosts = Self.uniquePosts(page.subPosts, excluding: [])
      autoFilledPages = 0
    } else {
      // 服务端每页会回吐楼层本体：仅在本页缺父楼时补上（按 id 去重回复）。
      if floorPost == nil { floorPost = page.floorPost }
      let known = Set(subPosts.map(\.id))
      subPosts.append(contentsOf: Self.uniquePosts(page.subPosts, excluding: known))
    }
    currentPage = page.current
    hasMore = page.hasMore
    if replacing || page.replyCount > 0 { replyCount = page.replyCount }
    // 父楼是钉住的：没有父楼才走整页空态；有父楼但没有楼中楼时用固定上下文 +
    // conversation 空态，父楼摘要不能消失。
    if floorPost == nil, subPosts.isEmpty {
      emptySurface.isHidden = true
      parentHost.isHidden = true
      showState(.empty)
      return
    }
    // 空态留到新的行落地再撤：翻到的这一页也可能一条都显示不出来，先撤会空白着闪一下。
    list.footerState = restingFooter
    // 只有整页替换才换页键；loadMore 同页键追加，避免重绑可见子回复。
    publish(fresh: replacing)
  }

  /// 请求在途时本机点过的赞，响应里还是点之前的样子：这些楼层以账本为准。
  private func restoreLocalState(in page: inout TiebaThreadFloorPage, since revision: Int) {
    let ledger = TiebaThreadLedger.shared
    if let id = page.floorPost?.id,
       let liked = ledger.value(for: ledgerKey(parentLikeItem(id: id)), since: revision) {
      page.floorPost?.setAgree(liked)
    }
    for index in page.subPosts.indices {
      let key = ledgerKey(.postLike(page.subPosts[index].id))
      guard let liked = ledger.value(for: key, since: revision) else { continue }
      page.subPosts[index].setAgree(liked)
    }
  }

  override func clearContent() {
    floorPost = nil
    subPosts = []
    replyCount = 0
    currentPage = 1
    hasMore = false
    autoFilledPages = 0
    lastParentTravel = 0
    parentHost.transform = .identity
    applyParentContext(model: nil)
    emptySurface.isHidden = true
  }

  // MARK: - 账本

  override var ledgerThreadId: String { threadId }

  /// 父楼是首楼时，赞它就是赞整帖：服务端不认对首楼的楼层赞（见帖子页 toggleAgree）。
  private var isParentFirstFloor: Bool { displayFloor == "1" }

  private func parentLikeItem(id: String) -> TiebaThreadLedger.Item {
    isParentFirstFloor ? .threadLike : .postLike(id)
  }

  override func showLedgerValue(_ value: Bool, for item: TiebaThreadLedger.Item) {
    let target: String?
    switch item {
    case .postLike(let id): target = id
    case .threadLike: target = isParentFirstFloor ? floorPost?.id : nil
    case .collect: target = nil
    }
    guard let id = target, let post = currentPost(id: id), post.isAgree != value else { return }
    setAgreed(value, postId: id)
    refreshRow(postId: id)
  }

  /// 外观/字号/网格开关变化后重推之前：父楼模型单独挂在列表之外，它的重建判据
  /// 只有宽度与楼层内容，看不见这些偏好 —— 不清掉就会拿旧几何顶回去。
  override func discardReuseMemoForAppearance() {
    parentModel = nil
  }

  override var driverKeyPrefix: String { "subposts-\(threadId)-\(postId)" }

  /// 一次后台测量的结果。每次测量各返回一份，互不共享。
  private struct PreparedSubpostsPage: Sendable {
    var models: [TiebaPostRowModel]
    var posts: [TiebaThreadPost]
    var parent: TiebaPostRowModel?
    var identities: [TiebaRowDiff.Entry.Identity]
  }

  /// 行模型构建：父楼模型单独挂在固定上下文宿主上，主列表只承载子回复。
  ///
  /// 页键 / 宽度闸门 / 发布序号 / 回主守卫归 `TiebaRowPageDriver.publishPrepared`。
  override func publish(fresh: Bool) {
    // 首包之前、换号清空之后也会因为宽度或主题变化走到这里：没有内容就不发布空页。
    guard floorPost != nil || !subPosts.isEmpty else { return }
    let source = subPosts
    // 字号或作者栏偏好变化会整页重测，即使 id 不变也要让可见行拿到新模型。
    let parentPost = floorPost
    let authorId = threadAuthorId
    let forum = forumName
    let preferences = TiebaPostPreferences.load()
    let blockFilter = TiebaPostBlockFilter.load()
    let palette = list.palette.base
    let accountUid = TiebaBackgroundSnapshot.shared.uid
    let hideBlocked = TiebaPreferenceSnapshot.bool("hideBlockedContent", default: false)
    let existingParent = parentModel
    // E6：父楼展开态是用户选择，跨「宽度/主题重建」保留。
    let contextExpanded = parentContextExpanded
    let editsBefore = editRevision
    let epoch = accountEpoch
    let prepare: @Sendable (String, CGFloat) -> PreparedSubpostsPage = { key, width in
      let parentKey = "\(key)-parent"
      var models: [TiebaPostRowModel] = []
      var kept: [TiebaThreadPost] = []
      var identities: [TiebaRowDiff.Entry.Identity] = []
      for post in source {
        if hideBlocked {
          if blockFilter.isUserBlocked(uid: post.authorId, name: post.authorName) { continue }
          if blockFilter.isContentBlocked(post.plainText) { continue }
        }
        models.append(TiebaPostRowModel(
          pageKey: key,
          index: models.count,
          post: post,
          isMain: false,
          canDelete: accountUid.isEmpty == false && post.authorId == accountUid,
          threadAuthorId: authorId,
          toolbar: nil,
          preferences: preferences,
          blockFilter: blockFilter,
          palette: palette,
          forumName: forum,
          containerWidth: width,
          // 子回复用小一档的头像及上下内边距。
          compactReply: true
        ))
        kept.append(post)
        identities.append(TiebaPostRowIdentity.make(post))
      }
      let parent: TiebaPostRowModel?
      if let parentPost {
        // 宽度和内容都没变才沿用上一份父楼模型（内容要比全，只比楼层 id 会把旧的点赞数留在屏上）。
        if !fresh, let existingParent, existingParent.containerWidth == width,
           TiebaPostRowIdentity.fingerprint(of: existingParent.post)
             == TiebaPostRowIdentity.fingerprint(of: parentPost)
        {
          parent = existingParent
        } else {
          parent = TiebaPostRowModel(
            pageKey: parentKey,
            index: 0,
            post: parentPost,
            isMain: true,
            canDelete: false,
            threadAuthorId: authorId,
            toolbar: nil,
            preferences: preferences,
            blockFilter: blockFilter,
            palette: palette,
            forumName: forum,
            containerWidth: width,
            title: "",
            // E6：父楼正文默认 5 行；用户点过「展开全文」后重建也保持展开。
            contextExpanded: contextExpanded
          )
        }
      } else {
        parent = nil
      }
      return PreparedSubpostsPage(
        models: models, posts: kept, parent: parent, identities: identities)
    }
    let land: @MainActor (String, PreparedSubpostsPage) -> Void = { [weak self] key, prepared in
      // 测量途中换了账号：这份还是上一个账号的。
      guard let self, self.accountEpoch == epoch else { return }
      var page = prepared
      // 测量期间点的赞、展开的父楼只改了数据源：先补上再上屏。
      self.refreshEditedRows(in: &page, since: editsBefore)
      // 落地这一刻还在顶部才贴顶：测量期间用户已经往下划，就不拽回去。
      let shouldStickToTop = self.list.isHidden || self.list.isAtTop
      self.rowPosts = page.posts
      self.applyParentContext(model: page.parent)
      TiebaPostRowMetrics.shared.prepare(pageKey: key, models: page.models)
      if page.models.isEmpty {
        self.showEmptyConversation()
        self.fillEmptyConversation()
      } else {
        self.autoFilledPages = 0
        self.emptySurface.isHidden = true
        TiebaKindRowPages.shared.publish(
          pageKey: key,
          kinds: Array(repeating: .post, count: page.models.count)
        )
        self.list.setPage(pageKey: key, identities: page.identities)
        self.showList()
      }
      self.applyInsets()
      if shouldStickToTop {
        self.list.scrollToTop(animated: false)
      }
      self.view.setNeedsLayout()
      self.refreshMediaVisibility()
    }
    driver.publishPrepared(
      fresh: fresh,
      appendOnly: !fresh,
      prepare: prepare,
      land: land,
      // 重推按当前数据重新发布：这次的闭包里装的是旧数据，原样再跑会把之后点的赞退回去。
      replay: { [weak self] in self?.publish(fresh: false) }
    )
  }

  /// 把测量期间改过的行换成当前状态（通常只有一两行，直接在主线程补测）。
  private func refreshEditedRows(in page: inout PreparedSubpostsPage, since revision: Int) {
    if editRevision != revision {
      for index in page.posts.indices where isEdited(page.posts[index].id, since: revision) {
        guard let current = currentPost(id: page.posts[index].id),
              !current.hasSameInteraction(as: page.posts[index])
        else { continue }
        page.models[index] = TiebaPostRowModel(replacing: page.models[index], post: current)
        page.posts[index] = current
        page.identities[index] = TiebaPostRowIdentity.make(current)
      }
      if let parent = page.parent, let current = floorPost, current.id == parent.post.id,
         !current.hasSameInteraction(as: parent.post) {
        page.parent = TiebaPostRowModel(replacing: parent, post: current)
      }
    }
    if parentContextExpanded, let parent = page.parent, !parent.contextExpanded {
      page.parent = parent.expandedContext()
    }
  }

  // MARK: - 列表事件

  override func handlePostEvent(_ index: Int, _ event: TiebaPostRowEvent) {
    guard rowPosts.indices.contains(index) else { return }
    let post = rowPosts[index]
    switch event {
    case .avatar:
      guard post.authorId.isEmpty == false else { return }
      TiebaNavigator.shared.navigate(.user(uid: post.authorId))
    case .agree:
      toggleAgree(post, isParent: false)
    case .copyContent:
      copyContent(post)
    case .copyTitle:
      copyTitle()
    case .share:
      share(post: post)
    case .copyLink:
      TiebaClipboard.setString(threadURL(postId: post.id))
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制")
    case .delete:
      // 只读客户端：保留事件兼容，无写动作。
      break
    case .subPosts:
      break
    case .image(let mediaIndex, let rect):
      openImageBrowser(post: post, index: mediaIndex, rect: rect)
    case .link(let url):
      TiebaLinkOpener.open(url)
    case .user(let uid):
      guard uid.isEmpty == false else { return }
      TiebaNavigator.shared.navigate(.user(uid: uid))
    case .toggleSeeLz, .selectSort:
      break
    }
  }

  /// 固定父楼摘要是独立的阅读上下文，事件仍走同一组语义闭包。
  private func handleParentContextEvent(_ event: TiebaPostRowEvent) {
    guard let post = floorPost else { return }
    switch event {
    case .avatar:
      guard post.authorId.isEmpty == false else { return }
      TiebaNavigator.shared.navigate(.user(uid: post.authorId))
    case .user(let uid):
      guard uid.isEmpty == false else { return }
      TiebaNavigator.shared.navigate(.user(uid: uid))
    case .agree:
      toggleAgree(post, isParent: true)
    case .copyContent:
      copyContent(post)
    case .copyTitle:
      copyTitle()
    case .share:
      share(post: post)
    case .copyLink:
      TiebaClipboard.setString(threadURL(postId: post.id))
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制")
    case .image(let mediaIndex, let rect):
      openParentImageBrowser(index: mediaIndex, rect: rect)
    case .link(let url):
      TiebaLinkOpener.open(url)
    case .delete, .subPosts, .toggleSeeLz, .selectSort:
      break
    }
  }

  private func copyContent(_ post: TiebaThreadPost) {
    TiebaSceneHaptics.fire("press")
    TiebaClipboard.setString(post.plainText.isEmpty ? "[图片/视频/音频]" : post.plainText)
    TiebaSceneHaptics.fire("action-success")
    pill.showResult(success: true, text: "已复制")
  }

  /// 本页没有标题块（父楼是 context 角色、不画标题），标题取自进页时带的 threadTitle。
  private func copyTitle() {
    let title = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard title.isEmpty == false else { return }
    TiebaClipboard.setString(title)
    TiebaSceneHaptics.fire("action-success")
    pill.showResult(success: true, text: "已复制标题")
  }

  // MARK: - 动作

  /// 单行重发（点赞用）：只重建这一行的模型并替换页内那一条，**不整页 publish**。
  /// 改前点赞走 publish(fresh: false)：整页行会被重新测量一遍（几十行 TextKit），
  /// 而这次改动只有红心与计数两个字段。与帖子页 republishRow 同一通道。
  private func republishChildRow(postId: String) {
    guard let index = rowPosts.firstIndex(where: { $0.id == postId }),
      let current = TiebaPostRowMetrics.shared.row(pageKey: pageKey, index: index),
      let updated = subPosts.first(where: { $0.id == postId })
    else { return }
    let key = pageKey
    Task { @MainActor in
      let model = await Task.detached(priority: .userInitiated) {
        TiebaPostRowModel(replacing: current, post: updated)
      }.value
      // 期间这一行又改过：后一次重建会带着最新状态来，这份作废。整页重发已经带上的也不用再做。
      guard self.pageKey == key,
        let latest = self.currentPost(id: postId), latest.hasSameInteraction(as: updated),
        let row = self.rowPosts.firstIndex(where: { $0.id == postId }),
        !self.rowPosts[row].hasSameInteraction(as: updated)
      else { return }
      // 期间整页重发过，换了宽度或挪了行号：按新的那一份重新来。
      guard TiebaPostRowMetrics.shared.row(pageKey: key, index: row) === current else {
        self.republishChildRow(postId: postId)
        return
      }
      self.rowPosts[row] = updated
      TiebaPostRowMetrics.shared.replace(pageKey: key, index: row, model: model)
      self.list.setPage(
        pageKey: key,
        identities: self.rowPosts.map { TiebaPostRowIdentity.make($0) }
      )
    }
  }

  private func republishParentRow() {
    guard let current = parentModel, let updated = floorPost else { return }
    let key = pageKey
    Task { @MainActor in
      let model = await Task.detached(priority: .userInitiated) {
        TiebaPostRowModel(replacing: current, post: updated)
      }.value
      guard self.pageKey == key,
        let latest = self.floorPost, latest.id == updated.id,
        latest.hasSameInteraction(as: updated),
        let shown = self.parentModel, !shown.post.hasSameInteraction(as: updated)
      else { return }
      // 期间展开过全文、换过宽度：在新的那一份上重做，不然会把展开折回去。
      guard shown === current else {
        self.republishParentRow()
        return
      }
      self.applyParentContext(model: model)
      self.applyInsets()
      self.view.setNeedsLayout()
    }
  }

  private func refreshRow(postId: String) {
    if floorPost?.id == postId {
      republishParentRow()
    } else {
      republishChildRow(postId: postId)
    }
  }

  private func currentPost(id: String) -> TiebaThreadPost? {
    if let child = subPosts.first(where: { $0.id == id }) { return child }
    if let parent = floorPost, parent.id == id { return parent }
    return nil
  }

  /// 点赞 / 取消。改显示、失败退回都由账本经 showLedgerValue 送回来，帖子页同一层也会跟着变。
  private func toggleAgree(_ post: TiebaThreadPost, isParent: Bool) {
    guard requireLogin() else { return }
    submitLike(
      !(currentPost(id: post.id) ?? post).isAgree,
      item: isParent ? parentLikeItem(id: post.id) : .postLike(post.id),
      postId: post.id,
      objType: isParent ? (isParentFirstFloor ? 3 : 1) : 2,
      total: Double((currentPost(id: post.id) ?? post).agreeNum)
    )
  }

  private func setAgreed(_ agreed: Bool, postId: String) {
    if let index = subPosts.firstIndex(where: { $0.id == postId }) {
      subPosts[index].setAgree(agreed)
    } else if floorPost?.id == postId {
      floorPost?.setAgree(agreed)
    } else {
      return
    }
    markEdited(postId)
  }

  private func share(post: TiebaThreadPost) {
    TiebaSceneHaptics.fire("press")
    let url = threadURL(postId: post.id)
    // 分享文案 = 标题 + 吧名 + 链接（与帖子页同一口径）。
    var lines: [String] = []
    let title = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if title.isEmpty == false { lines.append(title) }
    let forum = forumName.trimmingCharacters(in: .whitespacesAndNewlines)
    if forum.isEmpty == false { lines.append("\(forum)吧") }
    lines.append(url)
    TiebaShareSheet.present(text: lines.joined(separator: "\n"), from: presenterViewController)
  }

  private func threadURL(postId: String) -> String {
    postId.isEmpty
      ? "https://tieba.baidu.com/p/\(threadId)"
      : "https://tieba.baidu.com/p/\(threadId)?pid=\(postId)"
  }

  private func openImageBrowser(post: TiebaThreadPost, index: Int, rect: CGRect) {
    presentImageBrowser(
      post: post,
      index: index,
      rect: rect,
      contextTitle: Self.floorSummary(post)
    )
  }

  /// 固定父楼不在 list 里，查看器来源几何直接问父楼行视图；退出时仍按该行现算。
  private func openParentImageBrowser(index: Int, rect: CGRect) {
    guard let post = floorPost, let model = parentModel else { return }
    let items = model.images.compactMap {
      TiebaPhotoItem(image: $0, preferences: model.preferences)
    }
    guard items.isEmpty == false else { return }
    let contextTitle = threadTitle.isEmpty ? Self.floorSummary(post) : threadTitle
    let source: TiebaPhotoBrowser.SourceFrameProvider = { [weak self] pageIndex in
      guard let self, let local = self.parentRow.imageRect(at: pageIndex) else { return nil }
      return self.parentRow.convert(local, to: nil)
    }
    TiebaPhotoBrowser.present(
      items: items,
      initialIndex: index,
      transition: TiebaPhotoTransition(frame: rect, contextTitle: contextTitle),
      sourceFrameProvider: source
    )
  }

  private func openThread() {
    guard !threadId.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: threadId))
  }

  // MARK: - 顶栏

  /// 关闭：本页现在是底部升起的表单。万一哪条路径仍把它压进栈里，退回普通返回。
  private func closeBarItem() -> UIBarButtonItem {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "xmark"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "关闭"
    item.primaryAction = UIAction { [weak self] _ in
      guard let self else { return }
      TiebaSceneHaptics.fire("press")
      if self.presentingViewController != nil {
        self.dismiss(animated: true)
      } else {
        TiebaNavigator.shared.goBack()
      }
    }
    item.tintColor = TiebaChromeTheme.current.navTint
    return item
  }

  /// 刷新：表单里下拉容易和"下拉收起表单"打架，给一个明确的按钮（列表的下拉刷新仍在）。
  private func refreshBarItem() -> UIBarButtonItem {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "arrow.clockwise"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "刷新回复"
    item.primaryAction = UIAction { [weak self] _ in
      guard let self, self.isLoading == false else { return }
      TiebaSceneHaptics.fire("press")
      // 与下拉刷新同一条路径：转圈露出来、成功后给一次触感，用户看得见"刷新了"。
      self.isUserRefresh = true
      self.list.beginRefreshing()
      self.reload()
    }
    item.tintColor = TiebaChromeTheme.current.navTint
    return item
  }

  private func openThreadBarItem() -> [UIBarButtonItem]? {
    guard !threadId.isEmpty else { return nil }
    let item = UIBarButtonItem(
      image: UIImage(systemName: "doc.text"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "打开原帖"
    item.accessibilityHint = "返回帖子详情上下文"
    item.primaryAction = UIAction { [weak self] _ in self?.openThread() }
    item.tintColor = TiebaChromeTheme.current.navTint
    return [item]
  }
}
