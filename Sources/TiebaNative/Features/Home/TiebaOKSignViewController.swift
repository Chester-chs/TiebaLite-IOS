// TiebaOKSignViewController —— 一键签到设置（旧实现）
// 签到复用 TiebaSignService（首页同一条 msign 通道）；自动签到走
// TiebaBackgroundSync 的 BGTask 登记；进度观察走 addProgressObserver。
//
// 动效接线（见 docs/uikit-migration/22-接线-display-nodes.md）：
//   · D2-6：签到完成不再放 3 秒彩带 / 对勾浮层 —— 只给一次成功触觉 + 主 CTA 的柔和微光。
//   · 右上角「?」= 原生 UIAlertController 说明 Sheet，承载原先表尾的长免责文案；
//     首次进入自动展开一次（记进偏好），之后随时可点。
import UIKit

final class TiebaOKSignViewController: UIViewController {
  private let form = TiebaSettingsForm.makeForm()
  private let service = TiebaSignService.shared
  private var observerID: UUID?
  private var statusObservers: [TiebaPreferenceObservation] = []
  private var resultDismissed = false
  private var isScheduled = false
  /// 正在取关注列表的那一代。换号会换代，旧请求回来时对不上就不算数。
  private var loadingForumsGeneration: UInt?
  /// 上一拍是否在签到中：只抓「进行中 → 结束」这一拍（进度观察者每个吧都会回调一次，
  /// 不这样判会连给几十次成功触觉）。
  private var wasSigning = false
  /// 本次签到是否已经反馈过（取消/重试等重复回调都会落回这里去重）。
  private var didCelebrate = false
  /// 导航栏「?」按钮：既是首次引导气泡的锚点，也是随时再看的入口。
  private var helpButton: UIButton?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    form.onRowPress = { [weak self] id in self?.handleRowPress(id) }
    form.onToggle = { [weak self] id, value in self?.handleToggle(id, value) }
    form.onPick = { [weak self] id, value in self?.handlePick(id, value) }
    view.addSubview(form)
    TiebaSettingsForm.pin(form, in: view)
    installHelpButton()
    observerID = service.addProgressObserver { [weak self] in self?.reload() }
    for name in [
      TiebaSession.didChangeNotification,
      UIApplication.didBecomeActiveNotification,
      UIApplication.significantTimeChangeNotification,
    ] {
      let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.reload()
          self?.loadForumsIfNeeded()
        }
      }
      statusObservers.append(TiebaPreferenceObservation(observer: token))
    }
    reload()
  }

  // 观察者要在主 actor 上摘（TiebaSignService 是 @MainActor 单例）。
  // 用 isolated deinit 而不是在 nonisolated deinit 里 assumeIsolated：
  // 前者由编译器保证 deinit 跑在主 actor 上，后者是「断言此刻已在」的绕过写法。
  isolated deinit {
    guard let observerID else { return }
    TiebaSignService.shared.removeProgressObserver(observerID)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // 首次进入给一次锚定引导（一次性，与站内其它引导同款记偏好）。
    if !TiebaPreferences.bool("okSignGuideShown", default: false) {
      TiebaPreferences.set("okSignGuideShown", bool: true)
      presentAboutSheet()
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // 冷启动点「签到完成」通知会直接落到本页，那时登录快照可能还没读进内存。
    TiebaUserAPI.refreshLoginSnapshot()
    isScheduled = TiebaBackgroundSync.shared.isAutoSignRegistered()
    reload()
    loadForumsIfNeeded()
  }

  /// 冷启动直接进本页时内存里还没有关注列表，要取一次才有今日已签数（优先用磁盘缓存）。
  private func loadForumsIfNeeded() {
    guard TiebaUserAPI.isLoggedIn, TiebaFollowedForums.currentSnapshot() == nil else {
      loadingForumsGeneration = nil
      return
    }
    // 本轮签到自己会取列表。换号后旧的一轮还没停下时不能算，否则新账号的列表一直没人取。
    guard !(service.isSigning && service.hasCurrentRun) else { return }
    let generation = TiebaFollowedForums.generation
    guard loadingForumsGeneration != generation else { return }
    loadingForumsGeneration = generation
    reload()
    Task { @MainActor [weak self] in
      _ = try? await TiebaFollowedForums.fetchAll()
      guard let self, self.loadingForumsGeneration == generation else { return }
      self.loadingForumsGeneration = nil
      self.reload()
    }
  }

  // MARK: - 数据

  private func reload() {
    let dark = TiebaSettingsForm.isDark(in: self)
    TiebaSettingsForm.reload(form, isDark: dark)

    let accent = TiebaSettingsForm.tintHex(dark: dark)
      ?? TiebaThemePalette.accent(themeName: "default", customPrimary: nil, isDark: dark)
    let loggedIn = TiebaUserAPI.isLoggedIn
    let current = loggedIn && service.hasCurrentRun
    let isSigning = current && service.isSigning
    // 换号或跨天后，旧的一轮要等手上的请求返回才会停，这期间按钮点不了，得写明原因。
    let isStopping = loggedIn && service.isSigning && !current
    let summary = current ? service.summary : nil

    // 抓「进行中 → 结束」这一拍：有成功结果且没出错才庆祝（见属性注释）。
    if wasSigning && !isSigning {
      if current, service.shouldCelebrate, !didCelebrate {
        didCelebrate = true
        playSignSuccess()
      }
    }
    wasSigning = isSigning
    if isSigning {
      didCelebrate = false
      resultDismissed = false
    }
    let autoSign = TiebaPreferences.bool("autoSign", default: false)
    let autoSignTime = TiebaPreferences.string("autoSignTime", default: "08:00")

    // 首屏 hero（D2-2）：一行「今日签到状态汇总」+ 一颗主 CTA。
    // 勾号在整轮结束时才写回，进行中直接展示已确认的当日数字。
    let progress = isSigning ? summary : nil
    let loaded = TiebaFollowedForums.currentSnapshot()
    // 刚点签到时由签到自己取列表，也算加载中。
    let isLoadingForums = loadingForumsGeneration != nil || (isSigning && summary == nil)
    let snapshot: [TiebaForumInfo] = progress == nil ? loaded ?? [] : []
    let signedCount = progress?.signedToday ?? snapshot.filter(\.isSign).count
    let forumCount = progress?.total ?? snapshot.count
    var statusRow = TiebaFormRow(
      id: "todayStatus",
      kind: .status,
      title: loggedIn ? "今日签到" : "一键签到",
      statusItems: loggedIn && forumCount > 0
        ? [TiebaFormStatusItem(
            icon: "checkmark.circle.fill",
            text: "\(signedCount) / \(forumCount) 个吧",
            color: TiebaFormColor.resolve("systemGreen")
          )]
        : []
    )
    statusRow.trailingText = loggedIn
      ? (forumCount > 0 ? nil : (isLoadingForums ? "加载中" : (loaded == nil ? "暂无关注吧数据" : "还没有关注的吧")))
      : "登录后可用"
    let heroRows: [TiebaFormRow] = [
      statusRow,
      TiebaFormRow(
        id: "manualSign",
        kind: .prominentButton,
        title: loggedIn ? (isStopping ? "正在停止上一轮签到" : "一键签到") : "请先登录",
        icon: "checkmark.circle.fill",
        disabled: !loggedIn || service.isSigning,
        override: TiebaFormColor.resolve(accent),
        buttonLarge: true
      ),
    ]
    var sections = [TiebaFormSection(title: nil, rows: heroRows)]

    if isSigning {
      var rows: [TiebaFormRow] = []
      if let summary, summary.targetCount > 0 {
        rows.append(TiebaFormRow(
          id: "signingText", kind: .text, title: "本次已处理 \(summary.done) / \(summary.targetCount)"
        ))
        rows.append(TiebaFormRow(
          id: "signingProgress", kind: .progress, progress: Double(summary.done) / Double(summary.targetCount)
        ))
        rows.append(progressSummaryRow(summary))
      } else {
        rows.append(TiebaFormRow(id: "signingText", kind: .text, title: summary?.todayText ?? "正在加载关注列表"))
      }
      rows.append(TiebaFormRow(
        id: "cancelSign",
        kind: .prominentButton,
        title: "取消签到",
        icon: "xmark.circle.fill",
        override: TiebaFormColor.resolve("systemRed"),
        buttonStyle: "bordered"
      ))
      sections.append(TiebaFormSection(title: "签到进度", rows: rows))
    } else if current, let error = service.lastError, !resultDismissed {
      sections.append(TiebaFormSection(
        title: "签到出错",
        rows: [
          TiebaFormRow(
            id: "errorTitle",
            kind: .text,
            title: "签到出错",
            override: TiebaFormColor.resolve("systemRed"),
            titleWeight: "semibold"
          ),
          TiebaFormRow(
            id: "errorText",
            kind: .text,
            title: summary.map { "\($0.resultText)\n\(error)" } ?? error,
            override: TiebaFormColor.resolve("secondaryLabel"),
            textStyle: "subheadline"
          ),
          TiebaFormRow(id: "dismissResult", kind: .button, title: "关闭", icon: "xmark"),
        ]
      ))
    } else if !resultDismissed, let summary {
      sections.append(TiebaFormSection(
        title: "签到结果",
        rows: [
          TiebaFormRow(
            id: "doneTitle",
            kind: .text,
            title: summary.title,
            override: TiebaFormColor.resolve(summary.allSigned ? "systemGreen" : "systemOrange"),
            titleWeight: "semibold"
          ),
          TiebaFormRow(
            id: "doneSummary",
            kind: .text,
            title: service.failureReason.map { "\(summary.resultText)\n原因：\($0)" } ?? summary.resultText,
            override: TiebaFormColor.resolve("secondaryLabel"),
            textStyle: "subheadline"
          ),
          TiebaFormRow(id: "dismissResult", kind: .button, title: "完成", icon: "checkmark"),
        ]
      ))
    }

    // 展示位只有灵动岛：通知栏那条进度横幅实测永远停在 0/N（投递后无人更新），
    // 已连同 signDisplayMode 偏好一起删除（用户 2026-09-15 报）。
    let displayRows = [
      TiebaFormRow(
        id: "liveActivitySignEnabled",
        kind: .toggle,
        title: "灵动岛实时进度",
        subtitle: "关闭后签到进度不再显示在灵动岛，后台静默完成",
        value: TiebaPreferences.bool("liveActivitySignEnabled", default: true) ? "1" : "0"
      ),
      TiebaFormRow(
        id: "signSilent",
        kind: .toggle,
        title: "静默显示",
        subtitle: "后台自动签到的完成通知不发声，横幅照常显示",
        value: TiebaPreferences.bool("signSilent", default: false) ? "1" : "0"
      ),
    ]
    var autoRows = [
      TiebaFormRow(
        id: "autoSign",
        kind: .toggle,
        title: "每日自动签到",
        subtitle: "在每天指定时间尝试后台自动签到",
        value: autoSign ? "1" : "0"
      )
    ]
    if autoSign {
      autoRows.append(TiebaFormRow(id: "autoSignTime", kind: .datePicker, title: "签到时间", value: autoSignTime))
    }
    if isScheduled {
      autoRows.append(TiebaFormRow(
        id: "scheduledHint",
        kind: .text,
        title: "将在每天 \(autoSignTime) 自动签到",
        override: TiebaFormColor.resolve("secondaryLabel"),
        textStyle: "caption"
      ))
    }
    // D2-2：常驻配置只留两组 —— 「自动签到」与「签到策略」（进度显示并入自动签到）。
    autoRows.append(contentsOf: displayRows)
    sections.append(TiebaFormSection(title: "自动签到", rows: autoRows))

    sections.append(TiebaFormSection(
      title: "签到策略",
      rows: [
        TiebaFormRow(
          id: "slowSignMode",
          kind: .toggle,
          title: "慢速模式",
          subtitle: "降低签到速度，减少被限制的风险",
          value: TiebaPreferences.bool("slowSignMode", default: false) ? "1" : "0"
        ),
        TiebaFormRow(
          id: "failAutoStop",
          kind: .toggle,
          title: "失败自动停止",
          subtitle: "遇到签到失败时立即停止",
          value: TiebaPreferences.bool("failAutoStop", default: true) ? "1" : "0"
        ),
        TiebaFormRow(
          id: "useOfficialSign",
          kind: .toggle,
          title: "使用官方批量签到",
          subtitle: "优先使用贴吧官方批量签到接口",
          value: TiebaPreferences.bool("useOfficialSign", default: true) ? "1" : "0"
        ),
      ]
    ))

    if !isSigning, let summary, summary.done > 0 {
      sections.append(TiebaFormSection(title: "本次处理", rows: [progressSummaryRow(summary)]))
    } else if isSigning, !service.progressItems.isEmpty {
      sections.append(TiebaFormSection(
        title: "进度列表",
        rows: service.progressItems.map { item in
          var row = TiebaFormRow(id: "progress:\(item.forumId)", kind: .status, title: item.forumName)
          switch item.status {
          case "success":
            row.statusItems = [TiebaFormStatusItem(
              icon: "checkmark.circle.fill",
              text: item.exp > 0 ? "+\(item.exp)" : "",
              color: TiebaFormColor.resolve("systemGreen")
            )]
          case "alreadySigned":
            row.trailingText = "今日已签"
          case "failed":
            row.statusItems = [TiebaFormStatusItem(icon: "xmark.circle", text: "", color: TiebaFormColor.resolve("systemRed"))]
          case "signing":
            row.showsSpinner = true
          default:
            row.trailingText = "等待中"
          }
          return row
        }
      ))
    }

    form.sections = sections
  }

  private func progressSummaryRow(_ summary: TiebaSignSummary) -> TiebaFormRow {
    var items = [
      TiebaFormStatusItem(
        icon: "checkmark.circle.fill",
        text: "\(summary.signedIDs.count)",
        color: TiebaFormColor.resolve("systemGreen")
      )
    ]
    if summary.failed > 0 {
      items.append(TiebaFormStatusItem(
        icon: "xmark.circle",
        text: "\(summary.failed)",
        color: TiebaFormColor.resolve("systemRed")
      ))
    }
    var row = TiebaFormRow(id: "progressSummary", kind: .status, title: "", statusItems: items)
    if summary.exp > 0 {
      row.trailingText = "+\(summary.exp) 经验"
    }
    return row
  }

  // MARK: - 动作

  private func handleRowPress(_ id: String) {
    switch id {
    case "manualSign":
      startSign()
    case "cancelSign":
      service.cancel()
    case "dismissResult":
      resultDismissed = true
      reload()
    default:
      break
    }
  }

  private func startSign() {
    guard TiebaUserAPI.isLoggedIn else {
      let alert = UIAlertController(title: "提示", message: "请先登录后再使用一键签到", preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
      present(alert, animated: true)
      return
    }
    guard !service.isSigning else { return }
    TiebaSceneHaptics.fire("press")
    resultDismissed = false
    service.start(presenter: self)
    reload()
  }

  private func handleToggle(_ id: String, _ value: Bool) {
    switch id {
    case "autoSign":
      TiebaSceneHaptics.fire("toggle")
      setAutoSign(value)
    case "slowSignMode", "failAutoStop", "useOfficialSign", "signSilent":
      TiebaSceneHaptics.fire("toggle")
      TiebaPreferences.set(id, bool: value)
    case "liveActivitySignEnabled":
      TiebaSceneHaptics.fire("toggle")
      TiebaPreferences.set(id, bool: value)
      if !value { recoverStaleSignActivities() }
    default:
      break
    }
  }

  private func handlePick(_ id: String, _ value: String) {
    switch id {
    case "autoSignTime":
      let previous = TiebaPreferences.string("autoSignTime", default: "08:00")
      TiebaPreferences.set("autoSignTime", string: value)
      if TiebaPreferences.bool("autoSign", default: false) {
        if !registerAutoSign(value) {
          // 原生登记失败回滚为旧值，避免 UI 与定时任务不一致。
          TiebaPreferences.set("autoSignTime", string: previous)
          isScheduled = TiebaBackgroundSync.shared.isAutoSignRegistered()
          showError("更新签到时间失败")
        } else {
          isScheduled = true
        }
      }
      reload()
    default:
      break
    }
  }

  /// 开/关自动签到：失败回滚偏好，避免 UI 与定时任务不一致。
  private func setAutoSign(_ enabled: Bool) {
    if enabled {
      let time = TiebaPreferences.string("autoSignTime", default: "08:00")
      guard registerAutoSign(time) else {
        TiebaPreferences.set("autoSign", bool: false)
        isScheduled = false
        showError("设置自动签到失败")
        reload()
        return
      }
      TiebaPreferences.set("autoSign", bool: true)
      isScheduled = true
    } else {
      TiebaPreferences.set("autoSign", bool: false)
      TiebaBackgroundSync.shared.cancelAutoSign()
      TiebaBackgroundSync.shared.cancelSignReminder()
      isScheduled = false
    }
    reload()
  }

  private func registerAutoSign(_ time: String) -> Bool {
    let parts = time.split(separator: ":").compactMap { Int($0) }
    guard parts.count == 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) else {
      return false
    }
    do {
      try TiebaBackgroundSync.shared.registerAutoSign(hour: parts[0], minute: parts[1])
      TiebaBackgroundSync.shared.scheduleSignReminder(hour: parts[0], minute: parts[1])
      return true
    } catch {
      return false
    }
  }

  private func showError(_ message: String) {
    let alert = UIAlertController(title: "错误", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
    present(alert, animated: true)
  }

  // MARK: - 引导气泡与成功动效

  /// 导航栏右侧「?」。用 customView 而不是 UIBarButtonItem(image:)：气泡要锚到
  /// 这颗按钮上，必须自己拿得住这个视图。
  private func installHelpButton() {
    let button = UIButton(type: .system)
    button.setImage(
      UIImage(systemName: "questionmark.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)),
      for: .normal
    )
    // 30×30 = 气泡锚点用的测量矩形（bar button 的常规尺寸）。
    button.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
    button.accessibilityLabel = "一键签到说明"
    button.addAction(UIAction { [weak self] _ in
      TiebaSceneHaptics.fire("press")
      self?.presentAboutSheet()
    }, for: .touchUpInside)
    navigationItem.rightBarButtonItem = UIBarButtonItem(customView: button)
    helpButton = button
  }

  /// 右上角「?」：原生说明 Sheet（承载原先表尾的长免责文案）。
  private func presentAboutSheet() {
    guard presentedViewController == nil else { return }
    let alert = UIAlertController(
      title: "关于一键签到",
      message: "一键签到会依次为您关注的每一个贴吧签到。开启「每日自动签到」后，应用会在每天指定时间通过后台任务自动完成，无需手动操作。频繁签到可能被贴吧系统临时限制，建议开启「慢速模式」降低风险；遇到失败可选择「失败自动停止」。",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
    present(alert, animated: true)
  }

  /// 签到成功：一次成功触觉（D2-6：不再放 3 秒全屏彩带/对勾浮层；本轮 reload 由
  /// 进度观察者驱动，这里不再重入 reload）。
  private func playSignSuccess() {
    guard view.window != nil else { return }
    TiebaSceneHaptics.fire("action-success")
  }

  /// 切「通知栏」/关灵动岛时结束在场的签到 Live Activity（与旧实现同款清理）。
  private func recoverStaleSignActivities() {
    Task { @MainActor in
      await TiebaLiveActivityManager.shared.endAllInterrupted()
    }
  }
}
