// TiebaBackupSettingsViewController —— 设置 → 设置备份与恢复
//
// 三块：导出（系统分享面板，「存储到文件」）、导入（系统文件选择器 → 确认 → 写回）、
// 登录保护（登录副本开关，见 Core/TiebaCredentialMirror.swift）。
// 文件格式与校验在 Core/TiebaSettingsBackup.swift；页面只管交互。
// 页面形态参考 Rone89/cilicili（GPL-3.0）的「设置备份与恢复」，按本仓表单组件重写。
import UIKit
import UniformTypeIdentifiers

final class TiebaBackupSettingsViewController: TiebaFormPageController, UIDocumentPickerDelegate {
  private static let exportRow = "backup.export"
  private static let importRow = "backup.import"
  /// 不是偏好键：开关存在登录副本旁边的标记文件里（见 TiebaCredentialMirror）。
  private static let mirrorRow = "loginMirror.enabled"

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "设置备份与恢复"
    navigationItem.largeTitleDisplayMode = .never
  }

  /// 首页那一行的副标题也用它。
  static func exportableSummaryText() -> String {
    TiebaSettingsBackup.exportSummary(TiebaSettingsBackup.makeArchive()).text
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    let mirrorOn = TiebaCredentialMirror.isEnabled
    return [
      TiebaFormSection(
        title: "备份",
        footer: "导出一个 JSON 文件，可以存到「文件」或发给自己。包含外观、首页与看帖的各项设置、过滤门槛、"
          + "屏蔽的吧、屏蔽词、屏蔽用户和反感吧；不包含登录信息、浏览记录和缓存。",
        rows: [
          TiebaFormRow(
            id: Self.exportRow,
            kind: .link,
            title: "导出设置",
            subtitle: "现在可导出：\(Self.exportableSummaryText())",
            icon: "square.and.arrow.up"
          )
        ]
      ),
      TiebaFormSection(
        title: "恢复",
        footer: "导入会覆盖同名设置，不会删除现有的屏蔽词和屏蔽用户。主题、字号等少数设置要重新打开 App 才完全生效。",
        rows: [
          TiebaFormRow(
            id: Self.importRow,
            kind: .link,
            title: "从文件导入",
            subtitle: "选择之前导出的 JSON 文件",
            icon: "square.and.arrow.down"
          )
        ]
      ),
      TiebaFormSection(
        title: "登录保护",
        footer: "登录信息原本只存在系统钥匙串里，换签名或换安装方式后可能读不到，表现为更新完要重新登录。"
          + "打开后，App 会在自己的文件夹里再留一份（受系统加密保护，不进 iCloud 和电脑备份），"
          + "钥匙串读不到时自动用它恢复。退出登录时这份副本一并删除；卸载 App 再重装仍需要重新登录。"
          + "关掉会立刻删除副本；这个开关不随「重置所有设置」或导入备份改变。",
        rows: [
          TiebaFormRow(
            id: Self.mirrorRow,
            kind: .toggle,
            title: "更新后保持登录",
            subtitle: Self.mirrorStatusText(enabled: mirrorOn),
            icon: "lock.shield",
            value: mirrorOn ? "1" : "0"
          )
        ]
      ),
    ]
  }

  private static func mirrorStatusText(enabled: Bool) -> String {
    guard enabled else { return "已关闭：登录信息只存在系统钥匙串里" }
    if TiebaCredentialMirror.entryCount > 0 { return "已保存这台手机上的登录状态" }
    return TiebaSession.isLoggedIn ? "重新打开 App 后保存" : "还没有登录"
  }

  // MARK: - 事件

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .press(let id) where id == Self.exportRow:
      exportSettings()
    case .press(let id) where id == Self.importRow:
      pickImportFile()
    case .toggle(let id, let value) where id == Self.mirrorRow:
      setMirror(enabled: value)
    default:
      super.handle(event)
    }
  }

  // MARK: - 导出

  private func exportSettings() {
    TiebaSceneHaptics.fire("press")
    do {
      let exported = try TiebaSettingsBackup.writeExportFile()
      let shown = TiebaShareSheet.present(fileURL: exported.url, dialogTitle: "导出设置", from: self)
      if !shown { fail("现在打不开分享面板，请稍后再试") }
    } catch {
      fail(error.localizedDescription)
    }
  }

  // MARK: - 导入

  private func pickImportFile() {
    TiebaSceneHaptics.fire("press")
    // asCopy：系统把选中的文件拷进 App 的临时目录，不需要再申请文件的访问授权。
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    present(picker, animated: true)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    guard let url = urls.first else { return }
    // asCopy 给的是系统拷进 App 临时目录的副本：读完就删，不留在 tmp 里。
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      let archive = try TiebaSettingsBackup.readArchive(at: url)
      let summary = TiebaSettingsBackup.summarize(archive)
      guard summary.total > 0 else { throw TiebaSettingsBackupError.nothingToImport }
      afterDismissal(of: controller) { [weak self] in
        self?.confirmImport(archive, summary: summary)
      }
    } catch let error as TiebaSettingsBackupError {
      fail(error.localizedDescription)
    } catch {
      fail("读不了这个文件")
    }
  }

  /// 文件选择器选完后是自己收起的：等它收完再弹确认框，
  /// 否则 UIKit 会以"这一页已经在展示别的页面"拒绝，确认框就不出现了。
  private func afterDismissal(
    of picker: UIViewController, _ work: @escaping @MainActor @Sendable () -> Void
  ) {
    if let coordinator = picker.transitionCoordinator {
      // 返回 false = 这次转场不带动画、回调不会排进去：直接做。
      if !coordinator.animate(alongsideTransition: nil, completion: { _ in work() }) { work() }
    } else if presentedViewController === picker {
      picker.dismiss(animated: true) { work() }
    } else {
      work()
    }
  }

  private func confirmImport(
    _ archive: TiebaSettingsBackupArchive, summary: TiebaSettingsBackup.Summary
  ) {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    var lines = [
      "备份时间：\(formatter.string(from: archive.exportedAt))",
      "包含 \(summary.text)。",
      "同名设置会被覆盖，现有的屏蔽词和屏蔽用户不会被删除。",
    ]
    if summary.blockedUsers > 0 {
      lines.append("导入的屏蔽用户，之后手动「同步账号黑名单」时会一并推送到你的百度账号。")
    }
    if summary.skipped > 0 { lines.append("另有 \(summary.skipped) 项重复、不认识或不合格的内容会被跳过。") }
    let alert = UIAlertController(
      title: "导入这份备份？", message: lines.joined(separator: "\n"), preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(
      UIAlertAction(title: "导入", style: .default) { [weak self] _ in
        self?.applyImport(archive)
      })
    present(alert, animated: true)
  }

  private func applyImport(_ archive: TiebaSettingsBackupArchive) {
    do {
      let summary = try TiebaSettingsBackup.apply(archive)
      TiebaSceneHaptics.fire("action-success")
      TiebaStatusPill.shared.show(
        message: "已导入 \(summary.text)，重新打开 App 后完全生效", style: .success)
    } catch let error as TiebaSettingsBackupError {
      fail(error.localizedDescription)
    } catch {
      fail("导入失败，设置没有被改动")
    }
    reload()
  }

  // MARK: - 登录保护

  /// 关：标记 + 立刻删除副本文件（TiebaCredentialMirror.setEnabled 里做）；
  /// 开：把现有登录状态补进副本。
  private func setMirror(enabled: Bool) {
    if TiebaCredentialMirror.setEnabled(enabled) {
      if enabled {
        TiebaKeychain.seedMirror()
        if TiebaSession.isLoggedIn { TiebaBackgroundSnapshot.shared.persist() }
      }
    } else {
      // 没改成，或者关了但副本文件没删干净（下次启动会再删一次）。
      reportWriteFailure()
    }
    // 开关按实际状态重读，不按用户拨的方向猜。
    form.setValue(id: Self.mirrorRow, value: TiebaCredentialMirror.isEnabled ? "1" : "0")
    reload()
  }

  private func fail(_ message: String) {
    TiebaSceneHaptics.fire("action-fail")
    TiebaStatusPill.shared.show(message: message, style: .error)
  }
}
