// TiebaSettingsViewController —— 设置首页
//
// 用户 2026-12-10：「设置页面很清晰，外观就是外观，内容就是内容，现在的设置页面很杂，
// 多个改动放到一起了」。版式参照 Rone89/cilicili（GPL-3.0）的设置首页，按本仓表单组件重写：
// 首页只放入口行（彩色图标 + 标题 + 一行当前值摘要），开关和选择器都在各自的子页里。
//
// 分组：体验与浏览 / 内容与隐私 / 账号与签到 / 存储与高级 / 关于 / 退出登录。
//
// 原首页上那些开关和选择器的去向（只搬位置，键名、默认值、生效逻辑都没改）：
//   滑动时底栏、启动默认页、双击顶栏回顶、首页内容、首页显示「关注的人」/「广场」→ 首页与导航；
//   振动反馈（总开关）→ 振动反馈页；
//   自动检测更新 → 本页「关于」分组（全页唯一的开关，和「检查更新」放在一起）。
// 原「更多设置」拆成：消息通知 / 缓存与数据 / 闪退与日志（直达）；原「媒体与隐私」拆进
// 图片与流量、外观与显示（帖子卡片）和隐私设置。
import UIKit

/// 「我的」和齿轮页共用分组、摘要和动作。个人页已有账号卡和快捷操作，不重复列出。
class TiebaSettingsViewController: TiebaFormPageController {
  enum Overview: Equatable {
    case settings
    case profile(canEdit: Bool)
  }

  var overview: Overview { .settings }

  private enum Row {
    static let hiddenHome = "home.hiddenExplore"
    static let hiddenMessages = "home.hiddenMessages"
    static let editProfile = "home.editProfile"
    static let theme = "home.theme"
    static let homeAndNav = "home.homeAndNav"
    static let reading = "home.reading"
    static let image = "home.image"
    static let contentFilter = "home.contentFilter"
    static let block = "home.block"
    static let privacy = "home.privacy"
    static let account = "home.account"
    static let okSign = "home.okSign"
    static let notifications = "home.notifications"
    static let haptics = "home.haptics"
    static let storage = "home.storage"
    static let backup = "home.backup"
    static let diagnostics = "home.diagnostics"
    static let about = "home.about"
    static let checkUpdate = "home.checkUpdate"
    static let autoCheckUpdate = "home.autoCheckUpdate"
    static let project = "home.project"
    static let logout = "home.logout"
  }

  private static let projectURL = "https://github.com/Chester-chs/TiebaLite-IOS"

  private let updateService = TiebaUpdateService.shared
  /// 更新检查状态的订阅（「检查更新」行的副标题跟着变）；离开页面就摘掉。
  private var updateObserver: UUID?

  // 各行摘要都是进页面时现读（基类 viewWillAppear 会 reload），从子页返回即是最新值，
  // 所以本页不需要再订阅偏好变化。
  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    if updateObserver == nil {
      updateObserver = updateService.addObserver { [weak self] in self?.reload() }
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if let updateObserver {
      updateService.removeObserver(updateObserver)
      self.updateObserver = nil
    }
  }

  // MARK: - 行

  /// 「默认」主题下行图标各用各的颜色；选了具体主题后统一跟主色（与原首页同一条规则）。
  private func tint(_ color: String, dark: Bool) -> UIColor? {
    let isDefaultTheme = TiebaThemePalette.themeName(dark: dark) == "default"
    return TiebaFormColor.resolve(
      isDefaultTheme ? color : TiebaSettingsForm.tintHex(dark: dark) ?? color)
  }

  private func link(
    _ id: String, _ title: String, _ subtitle: String, _ icon: String, _ color: String, dark: Bool
  ) -> TiebaFormRow {
    TiebaFormRow(
      id: id,
      kind: .link,
      title: title,
      subtitle: subtitle,
      icon: icon,
      iconTint: tint(color, dark: dark)
    )
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    typealias Habit = TiebaHabitSettingsDetailViewController
    var sections: [TiebaFormSection] = []
    if case .profile = overview {
      let layout = TiebaTabLayout.saved
      let shortcuts: [TiebaFormRow] = layout.order.compactMap { tab in
        guard layout.hidden.contains(tab) else { return nil }
        switch tab {
        case .explore:
          return link(Row.hiddenHome, tab.title, "推荐与热榜", "house.fill", "#007AFF", dark: dark)
        case .notifications:
          return link(Row.hiddenMessages, tab.title, "回复、提到和赞", "bell.fill", "#FF3B30", dark: dark)
        case .index, .profile: return nil
        }
      }
      if !shortcuts.isEmpty { sections.append(TiebaFormSection(title: "更多页面", rows: shortcuts)) }
    }
    let notifications = link(
      Row.notifications, "消息通知", TiebaMoreSettingsViewController.notificationSummary(),
      "bell.badge", "#FF3B30", dark: dark)
    if case .profile(let canEdit) = overview {
      // 游客和资料还没取到时没有可编辑的内容，换成账号管理，这一组始终保留。
      let account = canEdit
        ? link(Row.editProfile, "编辑资料", "昵称、头像与简介", "pencil.line", "#007AFF", dark: dark)
        : link(
          Row.account, "账号管理", Self.accountSummary(), "person.circle", "#4477E0", dark: dark)
      sections.append(TiebaFormSection(title: "账号与通知", rows: [account, notifications]))
    }
    sections += [
      TiebaFormSection(
        title: "体验与浏览",
        rows: [
          link(
            Row.theme, "外观与显示", Self.themeSummary(), "paintpalette.fill", "#AF52DE",
            dark: dark),
          link(
            Row.homeAndNav, "首页与导航", Habit.summary(for: .homeAndNav), "house.fill", "#007AFF",
            dark: dark),
          link(
            Row.reading, "看帖与回复", Habit.summary(for: .reading), "text.book.closed.fill",
            "#FF9500", dark: dark),
          link(
            Row.image, "图片与流量", TiebaImageSettingsViewController.summary(),
            "photo.on.rectangle", "#30B0C7", dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "内容与隐私",
        rows: [
          link(
            Row.contentFilter, "内容过滤", Self.filterSummary(),
            "line.3.horizontal.decrease.circle", "#FF2D55", dark: dark),
          link(Row.block, "屏蔽名单", Self.blockSummary(), "hand.raised", "#FF9500", dark: dark),
          link(
            Row.privacy, "隐私设置", Habit.summary(for: .privacy), "lock.fill", "#34C759",
            dark: dark),
        ]
      ),
    ]
    if overview == .settings {
      sections.append(TiebaFormSection(
        title: "账号与签到",
        rows: [
          link(
            Row.account, "账号管理", Self.accountSummary(), "person.circle", "#4477E0", dark: dark),
          link(Row.okSign, "一键签到", "自动签到关注的贴吧", "checkmark.circle", "#34C759", dark: dark),
          notifications,
          link(
            Row.haptics, "振动反馈",
            TiebaPreferences.bool("hapticFeedback", default: true) ? "已开启" : "已关闭",
            "iphone.radiowaves.left.and.right", "#8E8E93", dark: dark),
        ]
      ))
    }
    sections += [
      TiebaFormSection(
        title: "存储与高级",
        rows: [
          link(
            Row.storage, "缓存与数据", TiebaMoreSettingsViewController.storageSummary(),
            "externaldrive", "#5856D6", dark: dark),
          link(
            Row.backup, "设置备份与恢复", "导出、导入设置；更新后保持登录",
            "tray.and.arrow.down.fill", "#30B0C7", dark: dark),
          link(
            Row.diagnostics, "闪退与日志", "查看、复制闪退记录与最近操作", "stethoscope", "#FF9500",
            dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "关于",
        rows: [
          link(
            Row.about, "关于 Tieba", "版本 \(TiebaReleaseAPI.currentVersion())", "info.circle",
            "#007AFF", dark: dark),
          link(
            Row.checkUpdate, "检查更新", updateSummary(), "arrow.triangle.2.circlepath", "#34C759",
            dark: dark),
          TiebaFormRow(
            id: Row.autoCheckUpdate,
            kind: .toggle,
            title: "启动时自动检查更新",
            subtitle: "打开 App 时看一眼 GitHub 上有没有新版本",
            icon: "clock.arrow.circlepath",
            iconTint: tint("#4477E0", dark: dark),
            value: TiebaPreferences.bool("autoCheckUpdate", default: true) ? "1" : "0",
            switchRowTap: false
          ),
          link(
            Row.project, "项目地址", "github.com/Chester-chs/TiebaLite-IOS",
            "chevron.left.forwardslash.chevron.right", "#8E8E93", dark: dark),
        ]
      ),
    ]
    // 退出登录仅放在完整设置页。
    guard overview == .settings else { return sections }
    if TiebaSession.isLoggedIn {
      sections.append(
        TiebaFormSection(
          rows: [
            TiebaFormRow(
              id: Row.logout,
              kind: .confirm,
              title: "退出登录",
              icon: "rectangle.portrait.and.arrow.right",
              destructive: true,
              confirmTitle: "退出登录",
              confirmMessage: "退出当前账号。如果还登录了其他账号，会自动切换过去。",
              confirmLabel: "退出登录"
            )
          ]
        ))
    }
    return sections
  }

  // MARK: - 摘要（每行第二行显示的当前值）

  private static func themeSummary() -> String {
    let appearance: String
    if TiebaPreferences.bool("followSystemDarkMode", default: true) {
      appearance = "跟随系统外观"
    } else {
      appearance = TiebaPreferences.bool("darkMode", default: false) ? "深色" : "浅色"
    }
    let size = Int(TiebaTypography.snapshot().bodySize.rounded())
    return "\(appearance) · 正文字号 \(size)"
  }

  private static func filterSummary() -> String {
    let filter = TiebaQualityFilter.load()
    let thresholds = filter.hasThresholds ? "已设置只看好帖的门槛" : "没有设置门槛"
    let forums = filter.blockedForums.count
    return forums > 0 ? "\(thresholds) · 屏蔽了 \(forums) 个吧" : thresholds
  }

  private static func blockSummary() -> String {
    "屏蔽词 \(TiebaBlockStore.words().count) 个 · 屏蔽用户 \(TiebaBlockStore.users().count) 个"
  }

  private static func accountSummary() -> String {
    guard TiebaSession.isLoggedIn else { return "还没有登录" }
    guard let account = TiebaSession.currentAccount() else { return "已登录" }
    return "已登录：\(account.displayName)"
  }

  private func updateSummary() -> String {
    switch updateService.status {
    case .checking:
      return "正在检查…"
    case .done:
      guard let release = updateService.release else { return "看看有没有新版本" }
      return updateService.hasUpdate ? "发现新版本 v\(release.version)" : "暂无可用更新"
    case .error:
      return "上次检查失败，点一下重试"
    case .idle:
      return "看看有没有新版本"
    }
  }

  // MARK: - 动作

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .press(let id):
      handlePress(id)
    case .toggle(let id, let value):
      guard id == Row.autoCheckUpdate else { return }
      // 行 id 与偏好键不同名：显式给 row，写失败时才能把开关拨回去。
      guard write("autoCheckUpdate", bool: value, row: id) else { return }
      TiebaStatusPill.shared.show(
        message: value ? "已开启自动检测更新" : "已关闭自动检测更新", style: .success)
    case .confirm(let id):
      if id == Row.logout { logout() }
    default:
      break
    }
  }

  private func handlePress(_ id: String) {
    switch id {
    case Row.hiddenHome:
      TiebaSettingsForm.push(.explore)
    case Row.hiddenMessages:
      TiebaSettingsForm.push(.notifications(initialTab: nil))
    case Row.editProfile:
      guard overview == .profile(canEdit: true) else { return }
      TiebaSettingsForm.push(.editProfile)
    case Row.theme:
      TiebaSettingsForm.push(.settingsTheme)
    case Row.homeAndNav:
      push(TiebaHabitSettingsDetailViewController(page: .homeAndNav))
    case Row.reading:
      push(TiebaHabitSettingsDetailViewController(page: .reading))
    case Row.image:
      TiebaSettingsForm.push(.settingsImage)
    case Row.contentFilter:
      TiebaSettingsForm.push(.settingsContentFilter)
    case Row.block:
      TiebaSettingsForm.push(.blockSettings)
    case Row.privacy:
      push(TiebaHabitSettingsDetailViewController(page: .privacy))
    case Row.account:
      TiebaSettingsForm.push(.account)
    case Row.okSign:
      TiebaSettingsForm.push(.settingsOKSign)
    case Row.notifications:
      push(TiebaMoreSettingsViewController(page: .notifications))
    case Row.haptics:
      TiebaSettingsForm.push(.settingsHaptics)
    case Row.storage:
      push(TiebaMoreSettingsViewController(page: .storage))
    case Row.backup:
      push(TiebaBackupSettingsViewController())
    case Row.diagnostics:
      push(TiebaDiagnosticsViewController())
    case Row.about:
      TiebaSettingsForm.push(.settingsAbout)
    case Row.checkUpdate:
      checkUpdate()
    case Row.project:
      TiebaSceneHaptics.fire("press")
      TiebaLinkOpener.open(Self.projectURL)
    default:
      break
    }
  }

  /// 没有登记成路由的子页直接压栈（与原首页「浏览」三行的做法一致）。
  private func push(_ detail: UIViewController) {
    TiebaSceneHaptics.fire("press")
    if let nav = navigationController {
      nav.pushViewController(detail, animated: true)
    } else {
      present(UINavigationController(rootViewController: detail), animated: true)
    }
  }

  /// 与「关于」页的「检查更新」同一套：拉一次最新 Release，然后弹结果窗。
  private func checkUpdate() {
    TiebaSceneHaptics.fire("press")
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.updateService.check()
      guard self.presentedViewController == nil, self.view.window != nil else { return }
      self.present(TiebaUpdateDialogViewController(), animated: true)
    }
  }

  private func logout() {
    TiebaSceneHaptics.fire("destructive")
    Task { @MainActor [weak self] in
      do {
        _ = try await TiebaSession.logout()
        TiebaSceneHaptics.fire("action-success")
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: error.localizedDescription, style: .error)
      }
      self?.reload()
    }
  }
}
