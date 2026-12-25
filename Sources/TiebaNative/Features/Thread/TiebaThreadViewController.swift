// 帖子详情（旧实现）：数据 TiebaThreadAPI，列表 = 
// TiebaKindListContentView 的 post 行（TiebaPostRowMetrics/TiebaPostRowView），
// 主贴 + 回复工具栏是第 0 行，浮动胶囊/更多 sheet/跳页全在原生。
//
// 旧实现的三个全局 store 均有原生替身：会话/Cookie = TiebaBackgroundSnapshot，
// 楼中楼父帖 = 楼中楼页自行从 pbFloor 响应取（旧实现父帖缓存只是跳转前
// 快照），媒体互斥/离屏暂停 = TiebaThreadMediaCoordinator。
import UIKit

final class TiebaThreadViewController: TiebaPostListPageController, TiebaNativeScreen {
  var screenTitle: String? { nil }
  var screenRightBarItems: [UIBarButtonItem]? { forumBarItems() }

  let threadId: String
  /// 进帖定位锚点（回复 pid，可能是楼中楼的）。首包落地、或找不到这条回复，就清空（见 reload / apply）：
  /// 一直带着它，下拉刷新回不到第 1 页。
  var postId: String?
  /// 首包里找到的锚点楼层，等行落地后滚过去。
  var landingPostId: String?
  /// 锚点首包从页中间开始，跳到当前页也要取回这一页前面的回复。
  var isPartialAnchorPage = false
  /// 按锚点找不到那条回复，正在不带锚点重取；取到了才提示没能定位到。
  private var isRetryingWithoutAnchor = false
  let fromFavorites: Bool
  let knownSnapshot: TiebaThreadSnapshot?
  /// 右上角吧名栏的构建缓存：每次 apply/loadMore 都走 syncNativeScreenChrome →
  /// forumBarItems()，若每次都新建 customView，头像会重新走一遍异步加载而闪一下
  ///（用户实证"加载更多时右上角闪"）。签名（吧名|头像|是否显示吧名）不变就复用同一组 item。
  var cachedForumBarSignature: String?
  var cachedForumBarItems: [UIBarButtonItem]?
  var seeLz: Bool
  /// 回复排序（三档：热门/正序/倒序）。默认热门——服务端三档里热门是"按热度看帖"
  /// 最常用的入口，正/倒序是浏览顺序。
  var sort: TiebaThreadSort = .hot
  /// 屏上这份列表实际对应的档位。换档成功才跟上；失败时 seeLz / sort 退回到它，
  /// 不然会拿新条件接着翻旧列表。
  var landedSeeLz = false
  var landedSort: TiebaThreadSort = .hot
  var isCollected: Bool
  /// 从收藏页进来的一定已收藏，但只对进帖时的账号成立。在本页点过收藏就清空：
  /// 之后以账本和服务端为准，不然取消收藏后一刷新星标又亮了。
  var favoritesHintUid: String?

  let floatingBar = TiebaThreadFloatingBar()
  #if DEBUG
  /// 无头 UI 冒烟：自动打开第一条有楼中楼的回复，供楼中楼页截图验收。
  var didAutoOpenSubposts = false
  #endif

  var thread: TiebaThreadInfo?
  /// 回复（不含主贴）。
  var posts: [TiebaThreadPost] = []
  /// 钉住的主贴（旧实现同款）：正序/倒序、只看楼主、翻页都不动它，
  /// 只有整页跳转/首包才更新；否则"切排序"会把主贴卡一起换掉甚至换没。
  var mainPost: TiebaThreadPost?
  var totalPages = 0
  /// 当前列表的首包是什么时候从服务端取回的。翻页不用比它更早的缓存。
  var listFetchedAt: Int64 = 0
  var recordedVisit = false
  private var moreSignalToken: UUID?
  /// 长帖保留上限（原 MAX_POSTS）：头楼保留，其余丢弃最早追加的尾部之外的头。
  static let maxPosts = 400
  /// 上一轮 publish 的模型 + 行指纹（键 = post id）：行内容未变的行直接复用
  /// 模型实例——feed 族有 isSameRaw 逐行复用，post 族此前每次 publish 都全量
  /// 重造整页（触底加载 400 楼全部重测，后台数百 ms 与滚动抢 CPU）。
  var lastPublishedModels: [TiebaPostRowModel] = []
  var lastPublishedFingerprints: [String: String] = [:]
  /// 上一轮交给列表的行身份（与行下标对应）：单行重建只换自己那一个，其余行原样交回。
  var lastPublishedIdentities: [TiebaRowDiff.Entry.Identity] = []
  var lastPublishedWidth: CGFloat = 0
  var lastPublishedToolbar = ""
  /// 首屏尾批任务（B5 两段发布的第二段）。
  var firstScreenTailTask: Task<Void, Never>?
  /// 首屏两段发布是否处于「头批已发、尾批未发」的窗口（首次填充时短暂为 true）。
  var firstScreenStagingActive = false
  /// 首个页面是否已落地：渐进发布只发生在它之前（之后的 fresh 换页说明已有内容、
  /// 骨架早撤了，再做截断只会让已渲染的列表闪一下缺行）。
  var hasLandedFirstPage = false
  /// 这次换页只是裁掉了开头的楼层：落地后把正在读的那一楼放回原处。
  var restoresReadingPosition = false
  /// 整页回复都被屏蔽时连着自动翻了几页（见 landBlockedPage）。
  var autoFilledPages = 0
  static let maxAutoFilledPages = 3
  /// 手上这批回复还没全部处理完（头几楼被屏蔽、后面的没量；或者量完全被屏蔽时又在跳页、
  /// 换档）：那次没成功的话要补上。
  var owesBlockedLanding = false
  /// `posts` 每换一批或接上一页加一。
  var postsRevision = 0
  /// 换了只看楼主 / 排序：落地后如果回复开头已经滚过去了，就回到那里。
  var scrollsToReplies = false
  /// 显示设置（现读偏好；布局路径不重复查 KV）。
  private var showShortcut = true
  /// 控制浮条入场只在该次 appear 后触发一次，避免 viewWillAppear 的
  /// applyChromeVisibility 与 viewDidAppear 各推一次。
  private var hasAppeared = false
  /// 首屏入场是否已经播过：`hasAppeared` 在 viewWillDisappear 会复位（浮条/chrome 需要它），
  /// 不能拿它判"首次露出"——否则从楼中楼 pop 回来会把列表入场动画重播一遍（用户报「退出闪一下」）。
  private var hasPlayedFirstScreenEntrance = false

  override var skeletonCount: Int { 5 }
  /// 旧实现 Toast 的 pill 停在 bottom = insets.bottom + 96。
  override var pillBottomInset: CGFloat { 96 }
  override var emptySecondaryText: String { "还没有人回复这个帖子" }

  /// 类型化入口：参数由 TiebaNativeRouteTable 从 TiebaRoute.thread 解好，
  /// 页面不再自己从字符串读回。
  init(threadId: String, postId: String?, seeLz: Bool, fromFavorites: Bool) {
    self.threadId = threadId
    // 快照只在首帧消费一次（一次性交付）：未命中/深链进来都返回 nil。
    self.knownSnapshot = TiebaThreadSnapshots.consume(id: threadId)
    self.postId = postId
    self.fromFavorites = fromFavorites
    let collectSeeLz = TiebaPreferenceSnapshot.bool("collectSeeLz", default: true)
    let collectDescSort = TiebaPreferenceSnapshot.bool("collectDescSort", default: false)
    let initialSeeLz = seeLz || (fromFavorites && collectSeeLz)
    self.seeLz = initialSeeLz
    self.landedSeeLz = initialSeeLz
    // 默认回复排序（issue #10）：偏好键 defaultPostSort，value = TiebaThreadSort.rawValue。
    // 收藏页的"倒序查看"优先于全局默认档。
    let defaultPostSort = TiebaThreadSort(
      rawValue: Int(
        TiebaPreferences.string("defaultPostSort", allowed: ["2", "0", "1"], default: "2")
      ) ?? TiebaThreadSort.hot.rawValue
    ) ?? .hot
    let initialSort: TiebaThreadSort = (fromFavorites && collectDescSort) ? .desc : defaultPostSort
    self.sort = initialSort
    self.landedSort = initialSort
    let uid = TiebaSession.activeUid
    // 刚在帖子页取消过收藏、收藏页还没刷新就又点进来：以刚才那次操作为准。
    let collected = TiebaThreadLedger.shared.value(
      for: TiebaThreadLedger.Key(uid: uid, threadId: threadId, item: .collect), since: 0)
    let hintUid = fromFavorites && collected != false ? uid : nil
    self.favoritesHintUid = hintUid
    self.isCollected = collected ?? (hintUid != nil)
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    if let moreSignalToken {
      Task { @MainActor in TiebaThreadMoreSignal.shared.remove(moreSignalToken) }
    }
  }

  // MARK: - 生命周期

  override func viewDidLoad() {
    super.viewDidLoad()
    applyPalette()
    installSharedSubviews()
    // 进帖直接显示骨架屏（需求）：不再用列表快照预渲染"已知主贴卡"。
    // knownSnapshot 仅保留给右上角吧名首帧展示（见 forumBarItems）。
    configureSharedList()
    // 没有已知主贴卡后，进帖转场走系统原生 push（Hero 配对目标已不存在，
    // 见 TiebaNavigator.armHero），也不再整页压暗；骨架行按常规入场动画出现。
    list.onScroll = { [weak self] scrollView in self?.handleScroll(scrollView) }
    // C1：松手落点若停在"顶部静止位往下 8pt"之内，直接落到静止位。
    // 移植自上游 submodules/ScrollComponent/Sources/ScrollComponent.swift:100-105（contentOffsetWillCommit）：
    // 本页两处判据都是"是否已在顶部"——浮动栏的 y < contentInset.top + 10 与回顶刷新的
    // isAtTop——落点差几 pt 就会"内容看着到顶了、状态却没到"。8pt 是吸合带宽，只朝顶部生效。
    list.contentOffsetWillCommit = { scrollView, target in
      let top = -scrollView.adjustedContentInset.top
      if target.y > top, target.y - top <= 8 {
        target.y = top
      }
    }
    floatingBar.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(floatingBar)
    // 手机维持屏宽 72%（iPhone 375 → 270）；iPad 上 72% 会到 737pt（四个 184pt
    // 空槽），故 72% 降为高位、再由浮动条上限收窄（360 ≈ 四个图标按钮的舒适宽）。
    let barWidth = floatingBar.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.72)
    barWidth.priority = .defaultHigh
    NSLayoutConstraint.activate([
      floatingBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      floatingBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -2),
      barWidth,
      floatingBar.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
      floatingBar.heightAnchor.constraint(equalToConstant: 54),
    ])
    floatingBar.onAction = { [weak self] action in self?.handleBarAction(action) }
    moreSignalToken = TiebaThreadMoreSignal.shared.observe { [weak self] threadId, action in
      guard let self, threadId.isEmpty || threadId == self.threadId else { return }
      // sheet 在自身 viewDidDisappear（收起转场结束）后才会发动作，这里直接执行。
      self.handleMoreAction(action)
    }
    showShortcut = TiebaPreferenceSnapshot.bool("showShortcutInThread", default: true)
    floatingBar.isHidden = !showShortcut
    // [B5] 容器宽先交给 driver：数据比首帧布局先到时不必等布局趟再补发（见方法注释）。
    primeDriverWidthIfNeeded()
    reload()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // 首帧入场只播一次：hasAppeared 从 false → true 的这一趟才算"首次露出"，
    // 之后从回复页返回 / 后台回来都不再重播（不然每次返回列表都在动，很廉价）。
    let isFirstAppearance = !hasAppeared
    hasAppeared = true
    // Hero 返回/首次落位完成后，浮条再做 10pt 的短浮入；它只动 chrome，
    // 不抢主贴卡目标几何，也不会与导航转场同时抢第一帧。
    floatingBar.playEntranceIfNeeded()
    scrollToLandingPostIfNeeded()
    if isFirstAppearance, !hasPlayedFirstScreenEntrance {
      hasPlayedFirstScreenEntrance = true
      playFirstScreenEntrance()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    hasAppeared = false
    super.viewWillDisappear(animated)
  }

  /// 偏好/主题可能在本屏离开期间被改（设置页）：每次出现现读。
  override func refreshPreferences() {
    showShortcut = TiebaPreferenceSnapshot.bool("showShortcutInThread", default: true)
  }

  /// 列表自带 refreshControl 且 contentInsetAdjustmentBehavior = .never：顶部内白自补。
  /// 底部让位浮动胶囊（旧实现 paddingBottom = insets.bottom + 80/12 同值）。
  override func applyInsets() {
    applyBaseInsets()
    list.contentInsetBottom = view.safeAreaInsets.bottom + (showShortcut ? 78 : 12)
  }

  /// 状态视图/列表切换后同步浮动胶囊（隐藏时也要跟着藏，避免压在状态块上）。
  override func applyChromeVisibility() {
    let shouldShow = list.isHidden == false && showShortcut
    let wasHidden = floatingBar.isHidden
    floatingBar.isHidden = shouldShow == false
    // 首次内容落地或从状态页恢复时补一次浮入；返回子页由 viewDidAppear 负责。
    if shouldShow, wasHidden, hasAppeared {
      floatingBar.playEntranceIfNeeded()
    }
  }

  // MARK: - 账本与账号归属

  override var ledgerThreadId: String { threadId }

  override func showLedgerValue(_ value: Bool, for item: TiebaThreadLedger.Item) {
    switch item {
    case .threadLike:
      // 只动浮条：主贴行不画赞，不必为它重建一次主贴卡。
      setThreadAgreed(value)
    case .postLike(let postId):
      guard let post = sourcePost(id: postId), post.isAgree != value else { return }
      setAgreed(value, postId: postId)
      republishRow(postId: postId)
    case .collect:
      applyCollectedState(value)
    }
  }

  /// 档位、进帖锚点和浏览记录不分账号，留着。
  override func clearContent() {
    cancelFirstScreenStaging()
    discardReuseMemoForAppearance()
    thread = nil
    mainPost = nil
    posts = []
    currentPage = 1
    totalPages = 0
    hasMore = false
    listFetchedAt = 0
    landingPostId = nil
    isPartialAnchorPage = false
    isRetryingWithoutAnchor = false
    hasLandedFirstPage = false
    restoresReadingPosition = false
    scrollsToReplies = false
    owesBlockedLanding = false
    isCollected = favoritesHintUid == accountUid
  }

  override func showNotice(success: Bool, text: String) {
    TiebaStatusPill.shared.show(message: text, style: success ? .success : .error)
  }

  // MARK: - 数据

  override func reload() {
    // 先取走：这次加载要是被换档接管，迟到的收尾不能清掉新一次下拉的标记。
    let isPulled = isUserRefresh
    isUserRefresh = false
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    guard !threadId.isEmpty else {
      list.endRefreshing()
      showState(.error("缺少帖子 ID"))
      return
    }
    isLoading = true
    // 在途的翻页到此作废，由这次请求接手翻页标记和页脚。
    isLoadingMore = false
    loadGeneration += 1
    let generation = loadGeneration
    let edits = editRevision
    if !hasContent { showState(.loading) }
    Task { @MainActor in
      defer {
        // 期间被更新的代际（切排序/切只看楼主/换号）接管：收尾全归它，
        // 迟到的这一次不能停掉它的转圈。
        if generation == self.loadGeneration {
          self.isLoading = false
          self.list.endRefreshing()
        }
      }
      // 首次进入 / 返回本页：先拿缓存，命中即出内容（SWR 再后台补新）。
      // 只有下拉刷新才绕过缓存。
      let preferCache = !isPulled
      // 断网时下拉也不退回旧缓存：那会把已经翻过的楼层顶掉，还当成刷新成功。
      let cacheNotBefore = isPulled && self.hasContent ? TiebaPageCache.nowMilliseconds() : 0
      do {
        let page: TiebaThreadPage
        if let anchor = self.postId, !anchor.isEmpty {
          let located = try await TiebaThreadAPI.page(
            startingAt: anchor,
            threadId: self.threadId,
            seeLz: self.seeLz,
            preferCache: preferCache,
            cacheNotBefore: cacheNotBefore
          )
          guard self.isCurrent(generation) else { return }
          // 那条回复可能已被删除（推荐流/搜索里「回复：…」卡点进来也走这条路径）：清掉锚点
          // 重取一次，帖子本体还在就正常打开，只是落不到那一楼。断网、超时、换了账号
          // 走下面的 catch：锚点留着，重试还能落到那一楼。
          guard let located else {
            self.postId = nil
            self.isRetryingWithoutAnchor = true
            self.isLoading = false
            self.reload()
            return
          }
          // 这一页是按楼层顺序取的，排序跟着换成正序，往后翻才接得上。
          self.postId = located.floorId
          self.sort = .asc
          page = located.page
        } else {
          page = try await TiebaThreadAPI.page(
            threadId: self.threadId,
            page: TiebaThreadPaging.first(descending: self.sort == .desc),
            postId: nil,
            seeLz: self.seeLz,
            sort: self.sort,
            preferCache: preferCache,
            cacheNotBefore: cacheNotBefore
          )
          guard self.isCurrent(generation) else { return }
        }
        self.apply(page, replacing: true, generation: generation, editsBefore: edits)
        if isPulled, self.isOnScreen {
          TiebaSceneHaptics.fire("toggle")
        }
        if self.isRetryingWithoutAnchor {
          self.isRetryingWithoutAnchor = false
          // 错误码没有说明是不是回复被删，只说确定的那部分。
          if self.isOnScreen {
            TiebaStatusPill.shared.show(message: "没能定位到这条回复，已打开帖子", style: .info)
          }
        }
      } catch {
        guard self.isCurrent(generation) else { return }
        self.isRetryingWithoutAnchor = false
        if self.hasContent {
          self.recoverAfterFailedReplace()
          if self.isOnScreen { self.showNotice(success: false, text: "加载失败") }
        } else {
          self.showState(.error(error.localizedDescription))
        }
      }
    }
  }

  override func loadMore() {
    guard hasMore, !isLoading, !isLoadingMore, currentPage > 0 else { return }
    // 新列表还没摆好位置（见 settleScrollPosition）：这时的触底是旧滚动量压出来的，不算数。
    guard !scrollsToReplies, !restoresReadingPosition else { return }
    isLoadingMore = true
    list.footerState = .loading
    let generation = loadGeneration
    let edits = editRevision
    Task { @MainActor in
      var didFail = false
      defer {
        // 代际不符 = 期间已整页替换（只看楼主/倒序/跳页）：翻页标记和 footer 都归新代际。
        // 失败时留一颗可点的「重试」：.more 态没有按钮，用户只能来回划着碰运气。
        if generation == self.loadGeneration {
          self.isLoadingMore = false
          self.list.footerState = didFail ? .retry : self.restingFooter
        }
      }
      do {
        var cursor = self.currentPage
        let descending = self.landedSort == .desc
        for skipped in 0...Self.maxAutoFilledPages {
          let requested = TiebaThreadPaging.next(after: cursor, descending: descending)
          let page = try await TiebaThreadAPI.page(
            threadId: self.threadId,
            page: requested,
            postId: nil,
            seeLz: self.landedSeeLz,
            sort: self.landedSort,
            cacheNotBefore: self.listFetchedAt
          )
          guard self.isCurrent(generation) else { return }
          guard TiebaThreadPaging.matches(requested: requested, current: page.current, total: page.total)
          else { throw TiebaForumAPIError.invalidResponse }
          var known = Set(self.posts.map(\.id))
          if let main = self.mainPost { known.insert(main.id) }
          if TiebaThreadPaging.overlapsEntirePage(page.posts.map(\.id), known: known, hasMore: page.hasMore) {
            if skipped < Self.maxAutoFilledPages {
              cursor = page.current
              continue
            }
            // 连着几页全是旧楼层时停下来，保留可以点的页脚。
            didFail = true
          }
          self.apply(page, replacing: false, generation: generation, editsBefore: edits)
          break
        }
      } catch {
        guard self.isCurrent(generation) else { return }
        didFail = true
        // 一行都没有时列表是藏着的，页脚的「重试」看不见。
        if self.rowPosts.isEmpty, self.list.isHidden { self.showState(.blocked(canLoadMore: true)) }
        if self.isOnScreen { self.showNotice(success: false, text: "加载失败") }
      }
    }
  }

  override func continueBlockedPage() {
    // 正在跳页或换档：由那一次决定显示什么，这里切成骨架就没人撤了。
    guard !isLoading else { return }
    autoFilledPages = 0
    showState(.loading)
    loadMore()
  }

  /// 刷新、跳页、换档没成功，留着原来的内容。
  func recoverAfterFailedReplace() {
    list.footerState = restingFooter
    if owesBlockedLanding {
      owesBlockedLanding = false
      publish(fresh: false)
    } else if rowPosts.isEmpty, list.isHidden {
      showState(.blocked(canLoadMore: hasMore))
    }
  }

  /// 已经有东西可看（只有主贴、一条回复都没有也算）：刷新和失败都不能把它换成整页状态。
  var hasContent: Bool { mainPost != nil || !posts.isEmpty }

  /// 没有请求在途时页脚该有的样子。
  var restingFooter: TiebaKindFooterState {
    posts.isEmpty ? .empty : (hasMore ? .more : .none)
  }

  /// 字号、作者栏显示偏好或媒体布局变化时，下一趟整页按新几何重测。
  override func discardReuseMemoForAppearance() {
    lastPublishedModels = []
    lastPublishedFingerprints = [:]
    lastPublishedIdentities = []
    lastPublishedWidth = 0
    lastPublishedToolbar = ""
  }

  override var driverKeyPrefix: String { "thread-\(threadId)" }

  /// 行模型构建 + 两族度量。
  ///
  /// 页键 / 宽度闸门 / 发布序号 / 回主双守卫都交给 `TiebaRowPageDriver.publishPrepared`；
  /// 本方法只剩两件事：`prepare` 里造模型 + 整页测量，`land` 里落地（页记录 / setPage /
  /// 工具栏刷新 / 媒体可见性）。
  override func publish(fresh: Bool) {
    publish(fresh: fresh, samePageAppend: false)
  }

  // MARK: - 首屏两段发布（B5）

  /// 首屏第一段发布的回复数（不含主贴）：主贴 + 前 4 楼先落地，骨架据此先撤。
  static let firstScreenReplyHeadCount = 4
  /// 尾批让帧间隔（约一帧 @60Hz）：把控制权交回布局/CA 提交，尾批测量不与首帧抢核。
  static let firstScreenFrameDelay: Duration = .milliseconds(16)

  // MARK: - 列表事件

  override func handlePostEvent(_ index: Int, _ event: TiebaPostRowEvent) {
    guard rowPosts.indices.contains(index) else { return }
    let post = rowPosts[index]
    switch event {
    case .avatar:
      guard !post.authorId.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: post.authorId))
    case .agree:
      toggleAgree(post)
    case .copyContent:
      TiebaSceneHaptics.fire("press")
      TiebaClipboard.setString(post.plainText.isEmpty ? "[图片/视频/音频]" : post.plainText)
      TiebaSceneHaptics.fire("action-success")
      TiebaStatusPill.shared.show(message: "已复制", style: .success)
    case .copyTitle:
      let title = (thread?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard title.isEmpty == false else { return }
      TiebaClipboard.setString(title)
      TiebaSceneHaptics.fire("action-success")
      TiebaStatusPill.shared.show(message: "已复制标题", style: .success)
    case .share:
      share(post: post)
    case .copyLink:
      copyLink(postId: post.id)
    case .delete:
      // 本 App 只读，不提供删除写的入口；旧事件保留兼容但无动作。
      break
    case .subPosts:
      openSubPosts(post)
    case .image(let mediaIndex, let rect):
      openImageBrowser(post: post, index: mediaIndex, rect: rect)
    case .link(let url):
      TiebaLinkOpener.open(url)
    case .user(let uid):
      guard !uid.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: uid))
    case .toggleSeeLz:
      seeLz.toggle()
      // 明确告诉用户切到了哪一档（药丸本身也会填色）。
      TiebaStatusPill.shared.show(message: seeLz ? "只看楼主" : "显示全部回复", style: .info)
      reloadReplies()
    case .selectSort(let next):
      guard next != sort else { return }
      sort = next
      TiebaSceneHaptics.fire("toggle")
      reloadReplies()
    }
  }
}
