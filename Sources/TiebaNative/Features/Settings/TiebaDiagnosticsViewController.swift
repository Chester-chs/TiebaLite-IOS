// TiebaDiagnosticsViewController —— 设置 → 更多设置 → 闪退与日志
//
// · 本次运行：「最近操作」全文（页面跳转、底栏切换、请求失败、前后台），可复制/分享给开发者；
// · 闪退记录：TiebaCrashRecorder 落盘的记录（异常 / 信号 / 系统诊断），点开看全文，可复制/分享；
// · 检查：「测试闪退记录」—— 真的让 App 闪退一次，用来确认记录链路是通的（自测流程也用它）。
// 另有 TiebaDiagnosticsPrompt：上次闪退过的话，启动后提示一次去查看。
import UIKit

final class TiebaDiagnosticsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
  private enum Section: Int, CaseIterable {
    case session
    case crashes
    case check
  }

  private let table = UITableView(frame: .zero, style: .insetGrouped)
  private var records: [TiebaCrashRecord] = []
  /// 由启动提示模态弹出时为 true（左上角给一个「关闭」）；从设置里压栈进来时用系统返回。
  var showsCloseButton = false

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "闪退与日志"
    view.backgroundColor = .systemGroupedBackground
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "清空", style: .plain, target: self, action: #selector(confirmClear))
    if showsCloseButton {
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        title: "关闭", style: .plain, target: self, action: #selector(close))
    }
    table.dataSource = self
    table.delegate = self
    table.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    table.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(table)
    NSLayoutConstraint.activate([
      table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      table.topAnchor.constraint(equalTo: view.topAnchor),
      table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    reload()
  }

  private func reload() {
    records = TiebaCrashRecorder.records()
    TiebaCrashRecorder.markAllSeen()
    navigationItem.rightBarButtonItem?.isEnabled = !records.isEmpty
    table.reloadData()
  }

  // MARK: - 表格

  func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    switch Section(rawValue: section) {
    case .session: return 1
    case .crashes: return max(records.count, 1)
    case .check: return 1
    case nil: return 0
    }
  }

  func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    switch Section(rawValue: section) {
    case .session: return "本次运行"
    case .crashes: return "闪退记录"
    case .check: return "检查"
    case nil: return nil
    }
  }

  func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
    switch Section(rawValue: section) {
    case .crashes:
      return "只保存在这台手机上，不会自动上传；最多保留最近 \(TiebaCrashRecorder.maxRecords) 条。分享前请先看一眼内容。"
    case .check:
      return "会让 App 立刻退出。重新打开后，上面应能看到一条「TiebaTestCrash」记录。"
    default:
      return nil
    }
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
    var config = UIListContentConfiguration.subtitleCell()
    cell.accessoryType = .none
    cell.selectionStyle = .default
    switch Section(rawValue: indexPath.section) {
    case .session:
      config.text = "最近操作"
      config.secondaryText = "这次打开 App 以来的页面跳转、请求失败等，可复制给开发者"
      config.image = UIImage(systemName: "list.bullet.rectangle")
      cell.accessoryType = .disclosureIndicator
    case .crashes:
      if records.isEmpty {
        config.text = "还没有闪退记录"
        config.textProperties.color = .secondaryLabel
        cell.selectionStyle = .none
      } else {
        let record = records[indexPath.row]
        config.text = "\(TiebaCrashRecorder.dateString(record.date)) · \(record.kind)"
        config.secondaryText = record.summary.isEmpty ? record.version : record.summary
        config.secondaryTextProperties.numberOfLines = 2
        config.image = UIImage(systemName: "exclamationmark.triangle.fill")
        config.imageProperties.tintColor = .systemOrange
        cell.accessoryType = .disclosureIndicator
      }
    case .check:
      config.text = "测试闪退记录"
      config.textProperties.color = .systemRed
      config.image = UIImage(systemName: "bolt.trianglebadge.exclamationmark")
      config.imageProperties.tintColor = .systemRed
    case nil:
      break
    }
    cell.contentConfiguration = config
    return cell
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    switch Section(rawValue: indexPath.section) {
    case .session:
      showText(title: "最近操作", text: TiebaCrashRecorder.currentSessionLog())
    case .crashes:
      guard records.indices.contains(indexPath.row) else { return }
      showText(title: "闪退记录", text: TiebaCrashRecorder.text(of: records[indexPath.row]))
    case .check:
      confirmTestCrash()
    case nil:
      break
    }
  }

  // MARK: - 动作

  private func showText(title: String, text: String) {
    TiebaSceneHaptics.fire("press")
    navigationController?.pushViewController(
      TiebaDiagnosticTextViewController(title: title, text: text), animated: true)
  }

  @objc private func confirmClear() {
    let alert = UIAlertController(
      title: "清空闪退记录", message: "删除这台手机上的全部闪退记录，不能恢复。", preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(
      UIAlertAction(title: "清空", style: .destructive) { [weak self] _ in
        TiebaCrashRecorder.deleteAll()
        TiebaSceneHaptics.fire("action-success")
        self?.reload()
      })
    present(alert, animated: true)
  }

  private func confirmTestCrash() {
    let alert = UIAlertController(
      title: "测试闪退记录",
      message: "App 会立刻退出。重新打开后，到这里看有没有一条「TiebaTestCrash」记录。",
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(
      UIAlertAction(title: "确定闪退", style: .destructive) { _ in
        TiebaCrashRecorder.triggerTestCrash()
      })
    present(alert, animated: true)
  }

  @objc private func close() {
    dismiss(animated: true)
  }
}

/// 一段日志全文：等宽字体、可选中，右上角复制 / 分享。
final class TiebaDiagnosticTextViewController: UIViewController {
  private let text: String
  private let textView = UITextView()

  init(title: String, text: String) {
    self.text = text
    super.init(nibName: nil, bundle: nil)
    self.title = title
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    textView.isEditable = false
    textView.isSelectable = true
    textView.alwaysBounceVertical = true
    textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    textView.textColor = .label
    textView.backgroundColor = .clear
    textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 32, right: 12)
    textView.text = text
    textView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(textView)
    NSLayoutConstraint.activate([
      textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      textView.topAnchor.constraint(equalTo: view.topAnchor),
      textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    let share = UIBarButtonItem(
      barButtonSystemItem: .action, target: self, action: #selector(shareText(_:)))
    share.accessibilityLabel = "分享"
    let copy = UIBarButtonItem(
      image: UIImage(systemName: "doc.on.doc"), style: .plain, target: self,
      action: #selector(copyText))
    copy.accessibilityLabel = "复制"
    navigationItem.rightBarButtonItems = [share, copy]
  }

  @objc private func copyText() {
    UIPasteboard.general.string = text
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已复制", style: .success)
  }

  @objc private func shareText(_ sender: UIBarButtonItem) {
    let activity = UIActivityViewController(activityItems: [text], applicationActivities: nil)
    activity.popoverPresentationController?.barButtonItem = sender
    present(activity, animated: true)
  }
}

/// 上次闪退过：启动后提示一次（只在有新记录时）。
@MainActor
enum TiebaDiagnosticsPrompt {
  static func presentIfNeeded() {
    // 系统诊断（MetricKit）可能隔天才送达、和同一次闪退自己的记录重复：不为它单独弹窗，
    // 只在列表里出现。
    let unseen = TiebaCrashRecorder.unseenRecords().filter {
      !$0.url.lastPathComponent.hasSuffix("-metrickit.txt")
    }
    // find() 已经走到最上层的 presented；那一层若是别的弹窗（比如发现新版本）或正在进出场，
    // 这次就不叠上去 —— 记录仍是未读，下次启动再提示。
    guard let newest = unseen.first,
      let presenter = TiebaTopViewController.find(),
      !(presenter is UIAlertController),
      !presenter.isBeingPresented,
      !presenter.isBeingDismissed
    else { return }
    let alert = UIAlertController(
      title: "上次 Tieba 意外退出了",
      message: "已经记下了闪退原因（\(newest.kind)）。要现在查看，并复制给开发者吗？",
      preferredStyle: .alert)
    alert.addAction(
      UIAlertAction(title: "以后再说", style: .cancel) { _ in
        TiebaCrashRecorder.markAllSeen()
      })
    alert.addAction(
      UIAlertAction(title: "查看", style: .default) { _ in
        let diagnostics = TiebaDiagnosticsViewController()
        diagnostics.showsCloseButton = true
        presenter.present(UINavigationController(rootViewController: diagnostics), animated: true)
      })
    presenter.present(alert, animated: true)
  }
}
