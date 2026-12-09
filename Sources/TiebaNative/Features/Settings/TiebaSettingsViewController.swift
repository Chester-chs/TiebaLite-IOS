// TiebaSettingsViewController —— 设置首页
//
// 分组参照 cilicili（扁平两层：首页直达常用项，细项进子页）：
// 外观与主题 / 导航与刷新 / 内容过滤 / 浏览 / 振动与签到 / 账号与安全 / 通用。
// 「浏览」三行直接进 TiebaHabitSettingsDetailViewController 的三个子页（原「使用习惯」中间页不再从这里进）。
import UIKit

final class TiebaSettingsViewController: TiebaFormPageController {
  /// 本页开关/选择器的偏好键（行 id 是 /pref/<键>，回推要显式给行 id）。
  private static let preferenceKeys = [
    "hapticFeedback", "autoCheckUpdate", "navBarDoubleTapToTop", "exploreShowConcern",
    "exploreShowSquare", "startTab", TiebaTabBarScrollBehavior.preferenceKey,
    TiebaFollowedFeed.modeKey,
  ]
  /// 本页开关的默认档（与各自消费方的默认值一致）。
  private static let toggleDefaults: [(key: String, fallback: Bool)] = [
    ("hapticFeedback", true), ("autoCheckUpdate", true), ("navBarDoubleTapToTop", true),
    ("exploreShowConcern", false), ("exploreShowSquare", false),
  ]

  /// 偏好订阅句柄：TiebaPreferenceObservation 释放即自动注销（RAII）。
  private var prefToken: TiebaPreferenceObservation?

  override func viewDidLoad() {
    super.viewDidLoad()
    prefToken = TiebaPreferenceChange.observe(keys: Self.preferenceKeys) { [weak self] in
      self?.refreshDisplayedValues()
    }
  }

  /// 行 id 是 /pref/<键>，与偏好键不同名：回推必须显式给行 id。
  private func refreshDisplayedValues() {
    for item in Self.toggleDefaults {
      form.setValue(
        id: "/pref/" + item.key,
        value: TiebaPreferences.bool(item.key, default: item.fallback) ? "1" : "0")
    }
    form.setValue(
      id: "/pref/" + TiebaTabBarScrollBehavior.preferenceKey,
      value: TiebaTabBarScrollBehavior.current.rawValue)
    form.setValue(id: "/pref/startTab", value: Self.currentStartTab())
    form.setValue(id: "/pref/" + TiebaFollowedFeed.modeKey, value: TiebaFollowedFeed.mode)
  }

  private static func currentStartTab() -> String {
    TiebaPreferences.string(
      "startTab", allowed: TiebaHabitSettingsDetailViewController.startTabs.map(\.value),
      default: "explore")
  }

  private func isDefaultTheme(dark: Bool) -> Bool {
    TiebaThemePalette.themeName(dark: dark) == "default"
  }

  private func rowTint(_ color: String, dark: Bool) -> String {
    isDefaultTheme(dark: dark) ? color : TiebaSettingsForm.tintHex(dark: dark) ?? color
  }

  private func iconRow(
    _ id: String, _ title: String, _ subtitle: String, _ icon: String, _ color: String, dark: Bool
  ) -> TiebaFormRow {
    TiebaFormRow(
      id: id,
      kind: .link,
      title: title,
      subtitle: subtitle,
      icon: icon,
      iconTint: TiebaFormColor.resolve(rowTint(color, dark: dark))
    )
  }

  private func toggleRow(
    _ id: String, _ title: String, _ subtitle: String, _ icon: String, _ color: String,
    on: Bool, dark: Bool
  ) -> TiebaFormRow {
    TiebaFormRow(
      id: id,
      kind: .toggle,
      title: title,
      subtitle: subtitle,
      icon: icon,
      iconTint: TiebaFormColor.resolve(rowTint(color, dark: dark)),
      value: on ? "1" : "0",
      switchRowTap: false
    )
  }

  private func pickerRow(
    _ id: String, _ title: String, _ subtitle: String, _ icon: String, _ color: String,
    table: [(value: String, label: String)], value: String, dark: Bool
  ) -> TiebaFormRow {
    TiebaFormRow(
      id: id,
      kind: .picker,
      title: title,
      subtitle: subtitle,
      icon: icon,
      iconTint: TiebaFormColor.resolve(rowTint(color, dark: dark)),
      value: value,
      options: options(table)
    )
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    let hapticFeedback = TiebaPreferences.bool("hapticFeedback", default: true)
    let autoCheckUpdate = TiebaPreferences.bool("autoCheckUpdate", default: true)
    let doubleTapToTop = TiebaPreferences.bool("navBarDoubleTapToTop", default: true)
    let showConcern = TiebaPreferences.bool("exploreShowConcern", default: false)
    let showSquare = TiebaPreferences.bool("exploreShowSquare", default: false)

    return [
      TiebaFormSection(
        title: "外观与主题",
        rows: [
          iconRow("/settings/theme", "个性化", "深浅色外观、字号、导航栏样式", "paintpalette.fill", "#AF52DE", dark: dark)
        ]
      ),
      TiebaFormSection(
        title: "导航与刷新",
        footer: "「收起」是 iOS 26 自带效果，底栏缩成小胶囊；「隐藏」会把整条底栏藏起来，往回滑或回到顶部时出现。首页内容「关注的吧为主」是每 3 条关注的吧帖子夹 1 条推荐；选「系统推荐」时首页先打开「推荐」。首页分段改完重新打开 App 生效。",
        rows: [
          pickerRow(
            "/pref/" + TiebaTabBarScrollBehavior.preferenceKey, "滑动时底栏", "往下浏览时底栏怎么处理",
            "menubar.rectangle", "#007AFF", table: TiebaTabBarScrollBehavior.options,
            value: TiebaTabBarScrollBehavior.current.rawValue, dark: dark),
          pickerRow(
            "/pref/startTab", "启动默认页", "冷启动后直接落在的底栏页面", "square.grid.2x2.fill",
            "#5856D6", table: TiebaHabitSettingsDetailViewController.startTabs,
            value: Self.currentStartTab(), dark: dark),
          toggleRow(
            "/pref/navBarDoubleTapToTop", "双击顶栏回顶", "双击页面顶部回到列表开头", "arrow.up.circle",
            "#34C759", on: doubleTapToTop, dark: dark),
          pickerRow(
            "/pref/" + TiebaFollowedFeed.modeKey, "首页内容", "首页「关注」里的帖子从哪来",
            "house.fill", "#FF2D55", table: TiebaFollowedFeed.modeOptions,
            value: TiebaFollowedFeed.mode, dark: dark),
          toggleRow(
            "/pref/exploreShowConcern", "首页显示「关注的人」", "你关注的人发的帖，不套质量门槛", "person.2",
            "#FF9500", on: showConcern, dark: dark),
          toggleRow(
            "/pref/exploreShowSquare", "首页显示「广场」", "推荐、热榜之外的广场分段", "square.grid.3x3",
            "#FF9500", on: showSquare, dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "内容过滤",
        rows: [
          iconRow(
            "/settings/content-filter", "内容过滤", "只看好帖的门槛、屏蔽的吧",
            "line.3.horizontal.decrease.circle", "#FF2D55", dark: dark),
          iconRow("/settings/block", "屏蔽设置", "屏蔽词、屏蔽用户、云端黑名单", "hand.raised", "#FF9500", dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "浏览",
        rows: [
          iconRow("/settings/habit/homeAndList", "首页与列表", "历史吧、关注吧列表、吧默认排序与收藏", "house.fill", "#007AFF", dark: dark),
          iconRow("/settings/habit/reading", "看帖", "无痕浏览、内置浏览器、贴内展示项与排序", "text.book.closed.fill", "#FF9500", dark: dark),
          iconRow("/settings/habit/mediaPrivacy", "媒体与隐私", "图片布局与渐显、搜索卡样式、账号同步", "photo.on.rectangle.angled", "#34C759", dark: dark),
          iconRow("/settings/image", "图片与流量", "图片加载策略、水印、清晰度与流量", "photo.on.rectangle", "#30B0C7", dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "振动与签到",
        rows: [
          toggleRow(
            "/pref/hapticFeedback", "振动反馈", "点击、长按、成功/失败等操作反馈",
            "iphone.radiowaves.left.and.right", "#8E8E93", on: hapticFeedback, dark: dark
          ),
          iconRow("/settings/haptics", "振动设置", "预设方案（清脆/克制/关闭）与按场景微调", "waveform", "#FF9500", dark: dark),
          iconRow("/settings/oksign", "一键签到", "自动签到关注的贴吧", "checkmark.circle", "#34C759", dark: dark),
        ]
      ),
      TiebaFormSection(
        title: "账号与安全",
        rows: [
          iconRow("/settings/account", "账号管理", "登录账号、退出登录", "person.circle", "#4477E0", dark: dark)
        ]
      ),
      TiebaFormSection(
        title: "通用",
        rows: [
          toggleRow(
            "/pref/autoCheckUpdate", "自动检测更新", "启动时检查 GitHub 最新 Release（关于页可手动检查）",
            "arrow.triangle.2.circlepath", "#4477E0", on: autoCheckUpdate, dark: dark
          ),
          iconRow("/settings/more", "更多设置", "缓存与数据、外部链接、日志与关于", "ellipsis.circle", "#8E8E93", dark: dark),
        ]
      ),
    ]
  }

  // MARK: - 动作

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .press(let id):
      // 行 id 仍是 /settings/… 字符串（它是表格行的身份），在这里换成类型化路由。
      switch id {
      case "/settings/theme":
        TiebaSettingsForm.push(.settingsTheme)
      case "/settings/habit/homeAndList":
        pushHabitPage(.homeAndList)
      case "/settings/habit/reading":
        pushHabitPage(.reading)
      case "/settings/habit/mediaPrivacy":
        pushHabitPage(.mediaPrivacy)
      case "/settings/haptics":
        TiebaSettingsForm.push(.settingsHaptics)
      case "/settings/oksign":
        TiebaSettingsForm.push(.settingsOKSign)
      case "/settings/image":
        TiebaSettingsForm.push(.settingsImage)
      case "/settings/block":
        TiebaSettingsForm.push(.blockSettings)
      case "/settings/content-filter":
        TiebaSettingsForm.push(.settingsContentFilter)
      case "/settings/account":
        TiebaSettingsForm.push(.account)
      case "/settings/more":
        TiebaSettingsForm.push(.settingsMore)
      default:
        break
      }
    case .toggle(let id, let value):
      handleToggle(id, value)
    case .pick(let id, let value):
      handlePick(id, value)
    default:
      break
    }
  }

  /// 「浏览」三行直达子页（与原「使用习惯」中间页的压栈方式一致）。
  private func pushHabitPage(_ page: TiebaHabitSettingsDetailViewController.Page) {
    TiebaSceneHaptics.fire("press")
    let detail = TiebaHabitSettingsDetailViewController(page: page)
    if let nav = navigationController {
      nav.pushViewController(detail, animated: true)
    } else {
      present(UINavigationController(rootViewController: detail), animated: true)
    }
  }

  /// ⚠️ 行 id 是 /pref/… 路径，偏好键在斜杠后：写入时显式给 row（不能按 id 同名落库）。
  private func handleToggle(_ id: String, _ value: Bool) {
    switch id {
    case "/pref/hapticFeedback":
      guard write("hapticFeedback", bool: value, row: id) else { return }
      TiebaChrome.setHapticChromeHapticsEnabled(value)
      if value {
        TiebaHaptics.warmUp()
        // 这一发必须留在页面层：写盘前触觉是关着的，cell 层那一发会被偏好闸掉，
        // 写盘后补发才是「开启触觉时立刻能感到一下」。
        TiebaSceneHaptics.fire("toggle")
      } else {
        TiebaHaptics.shutdown()
      }
    case "/pref/autoCheckUpdate":
      guard write("autoCheckUpdate", bool: value, row: id) else { return }
      // 触觉由行内控件层统一发，页面层不补发（同帧双发手感发糊）。
      TiebaStatusPill.shared.show(message: value ? "已开启自动检测更新" : "已关闭自动检测更新", style: .success)
    case "/pref/navBarDoubleTapToTop", "/pref/exploreShowConcern", "/pref/exploreShowSquare":
      write(String(id.dropFirst("/pref/".count)), bool: value, row: id)
    default:
      break
    }
  }

  private func handlePick(_ id: String, _ value: String) {
    switch id {
    case "/pref/" + TiebaTabBarScrollBehavior.preferenceKey:
      guard let behavior = TiebaTabBarScrollBehavior(rawValue: value) else { return }
      TiebaSceneHaptics.fire("toggle")
      guard write(TiebaTabBarScrollBehavior.preferenceKey, string: value, row: id) else { return }
      TiebaNavigator.shared.applyTabBarScrollBehavior(behavior)
    case "/pref/startTab":
      guard TiebaHabitSettingsDetailViewController.startTabs.contains(where: { $0.value == value })
      else { return }
      TiebaSceneHaptics.fire("toggle")
      write("startTab", string: value, row: id)
    case "/pref/" + TiebaFollowedFeed.modeKey:
      guard TiebaFollowedFeed.modeOptions.contains(where: { $0.value == value }) else { return }
      TiebaSceneHaptics.fire("toggle")
      guard write(TiebaFollowedFeed.modeKey, string: value, row: id) else { return }
      TiebaStatusPill.shared.show(message: "下拉刷新「关注」即生效；默认分段重新打开 App 后生效", style: .info)
    default:
      break
    }
  }
}
