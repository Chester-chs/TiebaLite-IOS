// TiebaHabitSettingsViewController —— 浏览习惯类设置（首页与导航 / 看帖与回复 / 隐私设置）
//
// [2026-12-10 设置页重排] 用户：「外观就是外观，内容就是内容，现在的设置页面很杂」。
// 三个子页按「一页只管一类事」重新切分，设置首页直接进子页：
//   首页与导航：启动默认页、滑动时底栏、双击顶栏回顶（原在设置首页）、首页分段、关注的吧、吧与收藏；
//   看帖与回复：贴内展示项、回复排序、时间格式、内置浏览器；
//   隐私设置：无痕模式、隐藏屏蔽内容、账号同步。
// 原「媒体与隐私」页里的图片类开关搬到了「图片与流量」，卡片排版两项搬到了「外观与显示」。
// 数据面（键名、默认档、白名单清洗、写盘/回推约定）一字未改，只是换了页。
//
// 全部行直接经 TiebaPreferences 读写；枚举选择器的当前值必须过白名单（脏值不得直通消费侧）；
// 行 id 与偏好键逐字同名。
import UIKit

// MARK: - 顶层（三个入口；路由 settings/habit 仍指向这里，设置首页不再经过它）

final class TiebaHabitSettingsViewController: TiebaFormPageController {
  private typealias Detail = TiebaHabitSettingsDetailViewController

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    [
      TiebaFormSection(
        title: "使用习惯",
        rows: [
          TiebaFormRow(
            id: "habit.homeAndNav",
            kind: .link,
            title: Detail.Page.homeAndNav.title,
            subtitle: Detail.summary(for: .homeAndNav),
            icon: "house.fill"
          ),
          TiebaFormRow(
            id: "habit.reading",
            kind: .link,
            title: Detail.Page.reading.title,
            subtitle: Detail.summary(for: .reading),
            icon: "text.book.closed.fill"
          ),
          TiebaFormRow(
            id: "habit.privacy",
            kind: .link,
            title: Detail.Page.privacy.title,
            subtitle: Detail.summary(for: .privacy),
            icon: "lock.fill"
          ),
        ]
      )
    ]
  }

  override func handle(_ event: TiebaFormEvent) {
    guard case .press(let id) = event else { return }
    let page: Detail.Page
    switch id {
    case "habit.homeAndNav": page = .homeAndNav
    case "habit.reading": page = .reading
    case "habit.privacy": page = .privacy
    default: return
    }
    TiebaSceneHaptics.fire("press")
    let detail = Detail(page: page)
    if let nav = navigationController {
      nav.pushViewController(detail, animated: true)
    } else {
      present(UINavigationController(rootViewController: detail), animated: true)
    }
  }
}

// MARK: - 子页

final class TiebaHabitSettingsDetailViewController: TiebaFormPageController {
  enum Page {
    case homeAndNav
    case reading
    case privacy

    var title: String {
      switch self {
      case .homeAndNav: return "首页与导航"
      case .reading: return "看帖与回复"
      case .privacy: return "隐私设置"
      }
    }
  }

  static var startTabs: [(value: String, label: String)] {
    TiebaTabLayout.saved.visible.map { ($0.rawValue, $0.title) }
  }
  private var layoutObserver: TiebaPreferenceObservation?
  private static let sortTypes: [(value: String, label: String)] = [
    ("0", "按回复时间"), ("1", "按发贴时间"),
  ]
  /// 帖子页回复默认排序（issue #10）；value = TiebaThreadSort.rawValue。
  private static let postSortTypes: [(value: String, label: String)] = [
    ("2", "热门"), ("0", "正序"), ("1", "倒序"),
  ]
  private static let fabFunctions: [(value: String, label: String)] = [
    ("refresh", "刷新"), ("back_to_top", "回到顶部"), ("hide", "不显示"),
  ]
  private static let timestampStyles: [(value: String, label: String)] = [
    // 档位名要短：选择器把当前值画在行尾，长了会压到左边的标题上（例子放在副标题里）。
    ("relative", "相对时间"), ("absolute", "绝对时间"),
  ]

  /// 三页合计展示的全部偏好键（行 id 与键逐字同名；在屏时被别处改写要即时回推）。
  /// 跨页共用一份：详情页各自只渲染自己那页的行，setValue 对不在屏的行无害。
  private static let preferenceKeys = [
    "startTab", TiebaTabBarScrollBehavior.preferenceKey, "navBarDoubleTapToTop",
    TiebaFollowedFeed.modeKey, "exploreShowConcern", "exploreShowSquare",
    "homePageShowHistoryForum", "forumListSingle",
    "defaultSortType", "collectSeeLz", "collectDescSort",
    "showBothUsername", "showShortcutInThread", "defaultPostSort", "threadShowForumName",
    "forumFabFunction", "timestampStyle", "showIpLocation", "showLevelBadge", "showLevelTitle",
    "useBuiltInBrowser",
    "incognitoMode", "hideBlockedContent",
  ]

  private let page: Page

  /// 偏好订阅句柄：TiebaPreferenceObservation 释放即自动注销（RAII），
  /// 页面不再在 deinit 里手写 removeObserver。
  private var prefToken: TiebaPreferenceObservation?

  init(page: Page) {
    self.page = page
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = page.title
    navigationItem.largeTitleDisplayMode = .never
    // 在屏时被别处改写就就地回推行值（枚举仍过白名单，脏值不进选择器）。
    prefToken = TiebaPreferenceChange.observe(keys: Self.preferenceKeys) { [weak self] in
      self?.refreshDisplayedValues()
    }
    if case .homeAndNav = page {
      layoutObserver = TiebaPreferenceChange.observe(key: TiebaTabLayout.key) { [weak self] in
        self?.reload()
      }
    }
  }

  // MARK: - 当前值（白名单清洗；makeSections、回推、首页摘要共用一份）

  private static func currentStartTab() -> String {
    TiebaTabLayout.saved.startTab.rawValue
  }

  private static func currentSortType() -> String {
    TiebaPreferences.string("defaultSortType", allowed: sortTypes.map(\.value), default: "0")
  }

  private static func currentPostSort() -> String {
    TiebaPreferences.string("defaultPostSort", allowed: postSortTypes.map(\.value), default: "2")
  }

  private static func currentFabFunction() -> String {
    TiebaPreferences.string(
      "forumFabFunction", allowed: fabFunctions.map(\.value), default: "refresh")
  }

  private static func currentTimestampStyle() -> String {
    TiebaPreferences.string(
      "timestampStyle", allowed: timestampStyles.map(\.value), default: "relative")
  }

  private static func label(_ table: [(value: String, label: String)], _ value: String) -> String {
    table.first { $0.value == value }?.label ?? value
  }

  /// 设置首页入口行的第二行：这一页现在是什么状态。
  static func summary(for page: Page) -> String {
    switch page {
    case .homeAndNav:
      let tab = label(startTabs, currentStartTab())
      let bar = label(
        TiebaTabBarScrollBehavior.options, TiebaTabBarScrollBehavior.current.rawValue)
      return "启动页：\(tab) · 滑动时底栏：\(bar)"
    case .reading:
      let sort = label(postSortTypes, currentPostSort())
      let time = label(timestampStyles, currentTimestampStyle())
      return "回复排序：\(sort) · \(time)"
    case .privacy:
      let incognito = TiebaPreferences.bool("incognitoMode", default: false)
      return incognito ? "无痕模式已开启" : "无痕模式未开启"
    }
  }

  /// 行 id 与偏好键同名，就地回推即可；本页没有增删行，不整表重建。
  /// 默认档与 makeSections 逐行同值（键缺失时界面显示的就是默认档）。
  private func refreshDisplayedValues() {
    form.setValue(id: "startTab", value: Self.currentStartTab())
    form.setValue(
      id: TiebaTabBarScrollBehavior.preferenceKey,
      value: TiebaTabBarScrollBehavior.current.rawValue)
    setFlag("navBarDoubleTapToTop", default: true)
    form.setValue(id: TiebaFollowedFeed.modeKey, value: TiebaFollowedFeed.mode)
    setFlag("exploreShowConcern", default: false)
    setFlag("exploreShowSquare", default: false)
    setFlag("homePageShowHistoryForum", default: true)
    setFlag("forumListSingle", default: true)
    form.setValue(id: "defaultSortType", value: Self.currentSortType())
    setFlag("collectSeeLz", default: true)
    setFlag("collectDescSort", default: false)
    setFlag("showBothUsername", default: false)
    setFlag("showShortcutInThread", default: true)
    form.setValue(id: "defaultPostSort", value: Self.currentPostSort())
    setFlag("threadShowForumName", default: true)
    form.setValue(id: "forumFabFunction", value: Self.currentFabFunction())
    form.setValue(id: "timestampStyle", value: Self.currentTimestampStyle())
    setFlag("showIpLocation", default: true)
    setFlag("showLevelBadge", default: true)
    setFlag("showLevelTitle", default: false)
    setFlag("useBuiltInBrowser", default: true)
    setFlag("incognitoMode", default: false)
    setFlag("hideBlockedContent", default: false)
  }

  private func setFlag(_ id: String, default fallback: Bool) {
    form.setValue(id: id, value: TiebaPreferences.bool(id, default: fallback) ? "1" : "0")
  }

  /// 默认值必须与旧实现的偏好默认表（DEFAULT_PREFERENCES）一致：
  /// 键缺失（用户从未改过）时界面显示的就是默认档。
  private func toggle(
    _ id: String, _ title: String, _ icon: String, default fallback: Bool,
    subtitle: String? = nil
  ) -> TiebaFormRow {
    var row = TiebaFormRow(
      id: id,
      kind: .toggle,
      title: title,
      icon: icon,
      value: TiebaPreferences.bool(id, default: fallback) ? "1" : "0"
    )
    row.subtitle = subtitle
    return row
  }

  private func picker(
    _ id: String, _ title: String, table: [(value: String, label: String)], value: String,
    icon: String, subtitle: String? = nil
  ) -> TiebaFormRow {
    // 图标：同组 toggle 行都有 29pt 图槽，picker 不给图标会导致同组文字左边缘锯齿。
    var row = TiebaFormRow(
      id: id,
      kind: .picker,
      title: title,
      icon: icon,
      value: value,
      options: options(table)
    )
    row.subtitle = subtitle
    return row
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    switch page {
    case .homeAndNav:
      return homeAndNavSections()
    case .reading:
      return readingSections()
    case .privacy:
      return privacySections()
    }
  }

  private func homeAndNavSections() -> [TiebaFormSection] {
    [
      TiebaFormSection(
        title: "启动与底栏",
        footer: "「收起」是 iOS 26 自带效果，底栏缩成小胶囊；「隐藏」会把整条底栏藏起来，往回滑或回到顶部时出现。",
        rows: [
          TiebaFormRow(
            id: "customizeTabs", kind: .link, title: "自定义底栏",
            subtitle: TiebaTabLayout.saved.visible.map(\.title).joined(separator: " · "),
            icon: "rectangle.bottomthird.inset.filled"
          ),
          picker(
            "startTab", "启动默认页", table: Self.startTabs, value: Self.currentStartTab(),
            icon: "square.grid.2x2.fill", subtitle: "冷启动后直接落在的底栏页面"),
          picker(
            TiebaTabBarScrollBehavior.preferenceKey, "滑动时底栏",
            table: TiebaTabBarScrollBehavior.options,
            value: TiebaTabBarScrollBehavior.current.rawValue,
            icon: "menubar.rectangle", subtitle: "往下浏览时底栏怎么处理"),
          toggle(
            "navBarDoubleTapToTop", "双击顶栏回顶", "arrow.up.circle", default: true,
            subtitle: "双击页面顶部回到列表开头"),
        ]
      ),
      TiebaFormSection(
        title: "推荐内容",
        footer: "长按首页的「推荐」可临时切换内容。选「关注的吧为主」时，每 3 条关注帖穿插 1 条系统推荐。这里的更改在重新打开 App 后生效。",
        rows: [
          picker(
            TiebaFollowedFeed.modeKey, "首页内容", table: TiebaFollowedFeed.modeOptions,
            value: TiebaFollowedFeed.mode,
            icon: "house.fill", subtitle: "打开首页时「推荐」的内容来源"),
          toggle(
            "exploreShowConcern", "长按菜单显示「关注的人」", "person.2", default: false,
            subtitle: "你关注的人发的帖，不套质量门槛"),
          toggle(
            "exploreShowSquare", "长按菜单显示「广场」", "square.grid.3x3", default: false,
            subtitle: "从推荐菜单进入广场"),
        ]
      ),
      TiebaFormSection(
        title: "关注的吧",
        rows: [
          toggle("homePageShowHistoryForum", "显示历史吧", "clock.fill", default: true),
          toggle("forumListSingle", "关注吧列表单列", "list.bullet", default: true),
        ]
      ),
      TiebaFormSection(
        title: "吧与收藏",
        rows: [
          // 吧默认排序也走白名单（TiebaForumViewController 直接消费，脏值不能直通）。
          picker(
            "defaultSortType", "吧默认排序方式", table: Self.sortTypes,
            value: Self.currentSortType(),
            icon: "arrow.up.arrow.down",
            subtitle: "进入贴吧列表时默认使用的排序"),
          toggle("collectSeeLz", "收藏贴子只看楼主", "person.fill", default: true),
          toggle("collectDescSort", "收藏贴子倒序查看", "arrow.up.arrow.down", default: false),
        ]
      ),
    ]
  }

  private func readingSections() -> [TiebaFormSection] {
    [
      TiebaFormSection(
        title: "回复与按钮",
        rows: [
          // 帖子页回复默认排序白名单（issue #10）。
          picker(
            "defaultPostSort", "帖子排序规则", table: Self.postSortTypes,
            value: Self.currentPostSort(),
            icon: "arrow.up.arrow.down.circle",
            subtitle: "打开帖子页时回复的默认顺序"),
          toggle("showShortcutInThread", "贴内显示快捷按钮", "bolt.fill", default: true),
          picker(
            "forumFabFunction", "悬浮按钮功能", table: Self.fabFunctions,
            value: Self.currentFabFunction(),
            icon: "hand.point.up.left.fill",
            subtitle: "帖子页右下角悬浮按钮执行的动作"),
        ]
      ),
      TiebaFormSection(
        title: "贴内显示",
        rows: [
          toggle(
            "threadShowForumName", "帖子页显示吧名", "textformat", default: true,
            subtitle: "帖子页右上角吧头像旁显示当前吧名（如「iphone吧」）；关闭后只显示头像"),
          picker(
            "timestampStyle", "时间显示格式", table: Self.timestampStyles,
            value: Self.currentTimestampStyle(),
            icon: "clock.fill",
            subtitle: "相对：刚刚、x 分钟前；绝对：年-月-日 时:分"),
          toggle("showBothUsername", "显示两个用户名", "person.2.fill", default: false),
          toggle("showIpLocation", "显示 IP 属地", "location.fill", default: true),
          toggle("showLevelBadge", "显示等级徽标", "shield.fill", default: true),
          toggle(
            "showLevelTitle", "等级后显示头衔", "tag.fill", default: false,
            subtitle: "如「Lv.5 F2.8」；头衔取该吧自定义等级名（服务端随作者下发）"),
        ]
      ),
      TiebaFormSection(
        title: "链接",
        rows: [
          toggle("useBuiltInBrowser", "使用内置浏览器", "safari.fill", default: true)
        ]
      ),
    ]
  }

  private func privacySections() -> [TiebaFormSection] {
    [
      TiebaFormSection(
        title: "隐私",
        // 广告/直播、已删除动态、回复类推荐卡、视频贴这几个过滤开关在「设置 → 内容过滤」里。
        rows: [
          toggle("incognitoMode", "无痕模式", "theatermasks.fill", default: false),
          toggle("hideBlockedContent", "隐藏屏蔽内容", "nosign", default: false),
        ]
      ),
      TiebaFormSection(
        title: "账号同步",
        footer: "以本地为准：只把本地新增的条目推到云端，云端多出来的不会写回、也不会删除本地数据；"
          + "单条推送失败不影响本地。每次同步都会记录时间。",
        rows: [
          TiebaFormRow(
            id: Self.syncBlacklistRowID,
            kind: .link,
            title: "同步账号黑名单",
            subtitle: syncSubtitle(.blacklist, rowID: Self.syncBlacklistRowID),
            icon: "person.crop.circle.badge.xmark"
          ),
          TiebaFormRow(
            id: Self.syncDislikeRowID,
            kind: .link,
            title: "同步反感吧",
            subtitle: syncSubtitle(.dislikeForums, rowID: Self.syncDislikeRowID),
            icon: "hand.thumbsdown.fill"
          ),
        ]
      ),
    ]
  }

  // MARK: - 账号同步（F-E）

  private static let syncBlacklistRowID = "accountSync.blacklist"
  private static let syncDislikeRowID = "accountSync.dislikeForums"
  private var syncingRowIDs: Set<String> = []

  private func syncSubtitle(_ kind: TiebaAccountSyncService.Kind, rowID: String) -> String {
    if syncingRowIDs.contains(rowID) { return "同步中…" }
    return TiebaAccountSyncService.statusText(kind)
  }

  /// 手动同步：不影响本地数据；结果用 pill 提示，行副标题回推上次同步时间。
  private func startSync(_ kind: TiebaAccountSyncService.Kind, rowID: String) {
    guard !syncingRowIDs.contains(rowID) else { return }
    guard TiebaAccountSyncService.isLoggedIn else {
      TiebaSceneHaptics.fire("action-fail")
      TiebaStatusPill.shared.show(message: "登录后才能同步\(kind.title)", style: .error)
      return
    }
    TiebaSceneHaptics.fire("press")
    syncingRowIDs.insert(rowID)
    reload()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.syncingRowIDs.remove(rowID)
        self.reload()
      }
      do {
        let summary: TiebaAccountSyncService.Summary
        switch kind {
        case .blacklist: summary = try await TiebaAccountSyncService.syncBlacklist()
        case .dislikeForums: summary = try await TiebaAccountSyncService.syncDislikeForums()
        }
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: Self.successText(summary), style: .success)
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "\(kind.title)同步失败，本地数据未受影响", style: .error)
      }
    }
  }

  private static func successText(_ summary: TiebaAccountSyncService.Summary) -> String {
    var parts: [String] = []
    if summary.pushed > 0 { parts.append("推送 \(summary.pushed) 条") }
    if summary.fetched > 0 { parts.append("补全 \(summary.fetched) 条") }
    if summary.failed > 0 { parts.append("失败 \(summary.failed) 条") }
    let detail = parts.isEmpty ? "已是最新" : parts.joined(separator: "，")
    return "\(summary.kind.title)同步完成：\(detail)"
  }

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .press(let id):
      if id == "customizeTabs" {
        TiebaSceneHaptics.fire("press")
        let editor = TiebaTabLayoutViewController()
        let nav = UINavigationController(rootViewController: editor)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
      } else if id == Self.syncBlacklistRowID {
        startSync(.blacklist, rowID: id)
      } else if id == Self.syncDislikeRowID {
        startSync(.dislikeForums, rowID: id)
      } else {
        super.handle(event)
      }
    case .toggle(let id, let value):
      // 触觉不在页面层补发：行内控件（cell.toggleChanged）拨动时已经发过一次，
      // 再补一次就是背靠背两次相同 pattern（用户口径「手感发糊」）。
      write(id, bool: value)
    case .pick(let id, let value):
      TiebaSceneHaptics.fire("toggle")
      handlePick(id, value)
    default:
      super.handle(event)
    }
  }

  /// 行 id 与偏好键逐字同名。两个选择器写完要顺手做一件事（原在设置首页，随行搬过来）：
  /// 「滑动时底栏」立刻应用到底栏；「首页内容」提示什么时候生效。其余只落库 + 回推。
  private func handlePick(_ id: String, _ value: String) {
    switch id {
    case TiebaTabBarScrollBehavior.preferenceKey:
      guard let behavior = TiebaTabBarScrollBehavior(rawValue: value) else { return }
      guard write(id, string: value) else { return }
      TiebaNavigator.shared.applyTabBarScrollBehavior(behavior)
    case TiebaFollowedFeed.modeKey:
      guard TiebaFollowedFeed.modeOptions.contains(where: { $0.value == value }) else { return }
      guard write(id, string: value) else { return }
      TiebaStatusPill.shared.show(message: "重新打开 App 后使用新的推荐来源", style: .info)
    case "startTab":
      guard Self.startTabs.contains(where: { $0.value == value }) else { return }
      write(id, string: value)
    default:
      write(id, string: value)
    }
  }
}
