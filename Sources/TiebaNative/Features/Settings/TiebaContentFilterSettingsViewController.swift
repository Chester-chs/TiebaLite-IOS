// TiebaContentFilterSettingsViewController —— 设置 → 内容过滤（「只看好帖」）
//
// 参照 cilicili 的「推荐过滤」：几个门槛选择器（第一档「不过滤」）+ 作用范围开关；
// 屏蔽的吧参照 Oolong（推荐卡片菜单里也能直接「屏蔽吧」）。
// 门槛与屏蔽吧的逻辑在 Core/Models/TiebaQualityFilter.swift，偏好键见 TiebaQualityFilter.Key。
// 门槛按数值落库（write(_:number:)），开关与「使用习惯」页同键同默认值。
import UIKit

final class TiebaContentFilterSettingsViewController: TiebaFormPageController {
  private typealias Key = TiebaQualityFilter.Key

  private static let thresholdKeys: Set<String> = [
    Key.minReplies, Key.minAgrees, Key.minViews, Key.minAuthorLevel,
  ]
  private static let forumInputRow = "forumInput"
  private static let addForumRow = "addForum"
  private static let forumRowPrefix = "forum:"
  private static let blockSettingsRow = "blockSettings"

  /// 「添加屏蔽的吧」输入框的当前内容（页面内状态，不落库）。
  private var forumInput = ""

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "内容过滤"
    navigationItem.largeTitleDisplayMode = .never
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    [
      thresholdSection(),
      addForumSection(),
      blockedForumListSection(),
      otherFiltersSection(),
      homeSegmentsSection(),
      moreSection(),
    ]
  }

  // MARK: - 分组

  private func thresholdSection() -> TiebaFormSection {
    TiebaFormSection(
      title: "推荐过滤",
      footer: "门槛默认只对首页「推荐」生效。拿不到浏览量或作者等级的帖子不按这两项过滤；置顶帖不受门槛影响。",
      rows: [
        thresholdPicker(
          Key.minReplies, "最低回复数", values: TiebaQualityFilter.replyThresholdOptions,
          icon: "text.bubble", label: { "≥ \($0) 条" }),
        thresholdPicker(
          Key.minAgrees, "最低点赞数", values: TiebaQualityFilter.agreeThresholdOptions,
          icon: "hand.thumbsup", label: { "≥ \($0) 个" }),
        thresholdPicker(
          Key.minViews, "最低浏览量", values: TiebaQualityFilter.viewThresholdOptions,
          icon: "eye", label: { "≥ \($0)" }),
        thresholdPicker(
          Key.minAuthorLevel, "作者最低等级", values: TiebaQualityFilter.authorLevelOptions,
          icon: "person.crop.circle.badge.checkmark", label: { "Lv.\($0) 及以上" }),
        toggle(
          Key.applyToHotList, "应用到热榜", "flame", default: false,
          subtitle: "热榜本身已经挑过，默认不套门槛"),
        toggle(
          Key.applyToForum, "应用到吧内列表", "list.bullet.rectangle", default: false,
          subtitle: "进吧后也只显示达到门槛的帖子"),
        toggle(
          Key.forumOpensGood, "进吧默认看精品", "star", default: false,
          subtitle: "吧里有精品板块时，进吧直接打开精品"),
      ]
    )
  }

  private func addForumSection() -> TiebaFormSection {
    TiebaFormSection(
      title: "添加屏蔽的吧",
      rows: [
        TiebaFormRow(
          id: Self.forumInputRow,
          kind: .textField,
          value: forumInput,
          placeholder: "输入吧名，例如：抽卡",
          maxLength: TiebaQualityFilter.maxForumNameLength
        ),
        TiebaFormRow(id: Self.addForumRow, kind: .button, title: "添加", icon: "plus.circle.fill"),
      ]
    )
  }

  private func blockedForumListSection() -> TiebaFormSection {
    let names = TiebaQualityFilter.blockedForumNames()
    var rows = names.map { name in
      TiebaFormRow(
        id: Self.forumRowPrefix + name,
        kind: .menu,
        title: Self.displayName(name),
        menuItems: [TiebaFormMenuItem(id: "delete", title: "取消屏蔽", destructive: true)]
      )
    }
    if rows.isEmpty {
      rows = [TiebaFormRow(id: "forumEmpty", kind: .text, title: "还没有屏蔽的吧")]
    }
    return TiebaFormSection(
      title: "屏蔽的吧（\(names.count)）",
      footer: "推荐、关注动态和热榜里不再出现这些吧的帖子；进到吧里照常显示。也可以在推荐卡片的菜单里直接点「屏蔽吧」。",
      rows: rows
    )
  }

  /// 与「使用习惯 → 首页与列表」同键同默认值：两处改的是同一个开关。
  private func otherFiltersSection() -> TiebaFormSection {
    TiebaFormSection(
      title: "其他过滤",
      rows: [
        toggle("filterAdThreads", "过滤广告与直播贴", "cup.and.saucer.fill", default: true),
        toggle("filterDeletedThreads", "过滤已删除的动态帖", "trash.slash.fill", default: true),
        toggle("filterReplyFeedCards", "过滤回复类推荐卡", "text.bubble", default: true),
        toggle("blockVideo", "不显示视频贴", "video.slash.fill", default: false),
      ]
    )
  }

  private func homeSegmentsSection() -> TiebaFormSection {
    TiebaFormSection(
      title: "首页顶部分段",
      footer: "推荐和热榜固定显示。改完重新打开 App 后生效。",
      rows: [
        toggle(
          "exploreShowConcern", "显示「关注」", "person.2", default: false,
          subtitle: "关注的人发的帖，不套质量门槛"),
        toggle("exploreShowSquare", "显示「广场」", "square.grid.3x3", default: false),
      ]
    )
  }

  private func moreSection() -> TiebaFormSection {
    TiebaFormSection(
      title: "更多屏蔽",
      rows: [
        TiebaFormRow(
          id: Self.blockSettingsRow,
          kind: .link,
          title: "屏蔽词与屏蔽用户",
          subtitle: "关键词（支持正则、白名单）、用户、云端黑名单",
          icon: "hand.raised"
        )
      ]
    )
  }

  // MARK: - 行构造

  /// 门槛选择器：行 id = 偏好键，选项值是整数字面量，第一档 0 显示「不过滤」。
  private func thresholdPicker(
    _ key: String, _ title: String, values: [Int], icon: String, label: (Int) -> String
  ) -> TiebaFormRow {
    // 先夹在 0…1_000_000 再转 Int：坏值（NaN / 超大数）不能让设置页崩。
    let raw = TiebaPreferences.number(key, default: 0)
    let stored = raw.isFinite ? Int(min(max(raw, 0), 1_000_000)) : 0
    // 存的值不在档位里（档位调整过）时显示不超过它的最高一档。
    let shown = values.last(where: { $0 <= stored }) ?? 0
    let table = values.map { (value: String($0), label: $0 == 0 ? "不过滤" : label($0)) }
    return TiebaFormRow(
      id: key,
      kind: .picker,
      title: title,
      icon: icon,
      value: String(shown),
      options: options(table)
    )
  }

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

  private static func displayName(_ name: String) -> String {
    name.hasSuffix("吧") ? name : name + "吧"
  }

  // MARK: - 动作

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .pick(let id, let value):
      if id.hasPrefix(Self.forumRowPrefix) {
        // 行尾菜单的「取消屏蔽」
        if value == "delete" { unblock(String(id.dropFirst(Self.forumRowPrefix.count))) }
        return
      }
      guard Self.thresholdKeys.contains(id), let number = Double(value) else { return }
      TiebaSceneHaptics.fire("toggle")
      write(id, number: number)
    case .toggle(let id, let value):
      // 行 id = 偏好键；触觉由行内控件发，页面层不补发。
      write(id, bool: value)
    case .text(let id, let value):
      if id == Self.forumInputRow { forumInput = value }
    case .press(let id):
      if id == Self.addForumRow {
        addForum()
      } else if id == Self.blockSettingsRow {
        TiebaSettingsForm.push(.blockSettings)
      } else if id.hasPrefix(Self.forumRowPrefix) {
        promptUnblock(String(id.dropFirst(Self.forumRowPrefix.count)))
      }
    default:
      super.handle(event)
    }
  }

  private func addForum() {
    let name = forumInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !TiebaQualityFilter.normalizedForumName(name).isEmpty else {
      TiebaToast.show("请输入吧名", success: false)
      return
    }
    guard name.count <= TiebaQualityFilter.maxForumNameLength else {
      TiebaToast.show("吧名太长了", success: false)
      return
    }
    if TiebaQualityFilter.load().isForumBlocked(name) {
      TiebaToast.show("\(Self.displayName(name)) 已经在屏蔽列表里", success: false)
      return
    }
    guard TiebaQualityFilter.blockForum(name) else {
      reportWriteFailure()
      return
    }
    TiebaSceneHaptics.fire("action-success")
    forumInput = ""
    view.endEditing(true)
    reload()
  }

  private func promptUnblock(_ name: String) {
    let alert = UIAlertController(
      title: "取消屏蔽 \(Self.displayName(name))？",
      message: "取消后，这个吧的帖子会重新出现在推荐、关注动态和热榜里。",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "取消屏蔽", style: .destructive) { [weak self] _ in
      self?.unblock(name)
    })
    present(alert, animated: true)
  }

  private func unblock(_ name: String) {
    guard TiebaQualityFilter.unblockForum(name) else {
      reportWriteFailure()
      return
    }
    TiebaSceneHaptics.fire("action-success")
    reload()
  }
}
