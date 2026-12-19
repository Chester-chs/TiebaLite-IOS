import UIKit

/// 编辑时只改变草稿。关闭弹窗之后再更新底栏，允许用户隐藏当前的「我的」。
final class TiebaTabLayoutViewController: UITableViewController {
  private var layout = TiebaTabLayout.saved
  private let preview = UIStackView()
  private let note = UILabel()

  init() {
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "自定义底栏"
    navigationItem.largeTitleDisplayMode = .never
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "取消", style: .plain, target: self, action: #selector(cancel))
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      title: "完成", style: .done, target: self, action: #selector(save))
    view.tintColor = TiebaChromeTheme.current.tint
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 54
    tableView.allowsSelectionDuringEditing = true
    setEditing(true, animated: false)
    prepareHeader()
    updatePreview()
  }

  private func prepareHeader() {
    let header = UIView()
    let glass = TiebaGlassContainerView.makeEffect()
    glass.layer.cornerCurve = .continuous
    glass.layer.cornerRadius = 30
    glass.clipsToBounds = true
    glass.translatesAutoresizingMaskIntoConstraints = false
    preview.distribution = .fillEqually
    preview.alignment = .center
    preview.translatesAutoresizingMaskIntoConstraints = false
    preview.isAccessibilityElement = true
    glass.contentView.addSubview(preview)
    note.numberOfLines = 0
    note.font = .preferredFont(forTextStyle: .footnote)
    note.adjustsFontForContentSizeCategory = true
    note.textColor = .secondaryLabel
    note.textAlignment = .center
    note.translatesAutoresizingMaskIntoConstraints = false
    header.addSubview(glass)
    header.addSubview(note)
    NSLayoutConstraint.activate([
      glass.topAnchor.constraint(equalTo: header.topAnchor, constant: 20),
      glass.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
      glass.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -20),
      preview.topAnchor.constraint(equalTo: glass.topAnchor, constant: 10),
      preview.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -10),
      preview.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 6),
      preview.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -6),
      note.topAnchor.constraint(equalTo: glass.bottomAnchor, constant: 14),
      note.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
      note.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
      note.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -16),
    ])
    tableView.tableHeaderView = header
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    guard let header = tableView.tableHeaderView, tableView.bounds.width > 0 else { return }
    let width = tableView.bounds.width
    let size = header.systemLayoutSizeFitting(
      CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel)
    guard abs(header.frame.height - ceil(size.height)) > 0.5 || header.frame.width != width else { return }
    header.frame.size = CGSize(width: width, height: ceil(size.height))
    tableView.tableHeaderView = header
  }

  private func updatePreview() {
    preview.arrangedSubviews.forEach { $0.removeFromSuperview() }
    let start = layout.startTab
    for tab in layout.visible {
      let color: UIColor = tab == start ? view.tintColor : .label
      let icon = UIImageView(image: UIImage(systemName: tab.symbol + ".fill",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)))
      icon.tintColor = color
      icon.contentMode = .scaleAspectFit
      let label = UILabel()
      label.text = tab.title
      label.font = .preferredFont(forTextStyle: .caption2)
      label.adjustsFontForContentSizeCategory = true
      label.numberOfLines = 0
      label.textAlignment = .center
      label.textColor = color
      let column = UIStackView(arrangedSubviews: [icon, label])
      column.axis = .vertical
      column.spacing = 3
      preview.addArrangedSubview(column)
    }
    preview.accessibilityLabel = "底栏预览，" + layout.visible.map(\.title).joined(separator: "、")
    var message = "启动页为「\(start.title)」"
    if let tab = layout.profileShortcut {
      message += "\n可从「\(tab.title)」右上角的人像进入「我的」"
    }
    note.text = message
    view.setNeedsLayout()
  }

  override func numberOfSections(in tableView: UITableView) -> Int { 2 }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    section == 0 ? layout.order.count : 1
  }

  override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
    guard section == 0 else { return nil }
    return "拖动右侧把手或轻点名称调整顺序。至少保留一项。隐藏启动页后，应用会打开底栏第一项。"
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
    var config = UIListContentConfiguration.cell()
    config.textProperties.font = TiebaSimpleText.uiFont(style: .body)
    config.textProperties.numberOfLines = 0
    if indexPath.section == 0 {
      let tab = layout.order[indexPath.row]
      cell.accessibilityIdentifier = "tabs.row." + tab.rawValue
      config.text = tab.title
      config.image = UIImage(systemName: tab.symbol + ".fill")
      config.imageProperties.tintColor = view.tintColor
      let toggle = UISwitch()
      toggle.isOn = !layout.hidden.contains(tab)
      toggle.accessibilityLabel = "显示" + tab.title
      toggle.accessibilityIdentifier = "tabs.toggle." + tab.rawValue
      toggle.addAction(UIAction { [weak self, weak toggle] _ in
        guard let self, let toggle else { return }
        guard self.layout.setVisible(toggle.isOn, tab: tab) else {
          toggle.setOn(true, animated: true)
          TiebaStatusPill.shared.show(message: "底栏至少保留一项", style: .info, in: self.view)
          return
        }
        TiebaSceneHaptics.fire("toggle")
        self.updatePreview()
      }, for: .valueChanged)
      cell.editingAccessoryView = toggle
      cell.showsReorderControl = true
      cell.accessibilityHint = "轻点调整顺序"
    } else {
      config.text = "恢复默认顺序和显示"
      cell.accessibilityIdentifier = "tabs.reset"
      config.textProperties.alignment = .center
      config.textProperties.color = view.tintColor
      cell.accessibilityTraits = .button
    }
    cell.contentConfiguration = config
    return cell
  }

  override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
    indexPath.section == 0
  }

  override func tableView(
    _ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath
  ) -> UITableViewCell.EditingStyle { .none }

  override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool {
    false
  }

  override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
    indexPath.section == 0
  }

  override func tableView(
    _ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
    toProposedIndexPath proposedDestinationIndexPath: IndexPath
  ) -> IndexPath {
    proposedDestinationIndexPath.section == 0
      ? proposedDestinationIndexPath : IndexPath(row: layout.order.count - 1, section: 0)
  }

  override func tableView(
    _ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath
  ) {
    layout.move(from: sourceIndexPath.row, to: destinationIndexPath.row)
    updatePreview()
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    if indexPath.section == 1 {
      layout = TiebaTabLayout()
      tableView.reloadData()
      updatePreview()
      return
    }
    let row = indexPath.row
    let menu = UIAlertController(title: layout.order[row].title, message: nil, preferredStyle: .actionSheet)
    for (name, target) in [("上移一位", row - 1), ("下移一位", row + 1)] where layout.order.indices.contains(target) {
      menu.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
        guard let self else { return }
        self.layout.move(from: row, to: target)
        self.tableView.moveRow(at: indexPath, to: IndexPath(row: target, section: 0))
        self.updatePreview()
      })
    }
    menu.addAction(UIAlertAction(title: "取消", style: .cancel))
    menu.popoverPresentationController?.sourceView = tableView
    menu.popoverPresentationController?.sourceRect = tableView.rectForRow(at: indexPath)
    present(menu, animated: true)
  }

  @objc private func cancel() { dismiss(animated: true) }

  @objc private func save() {
    let selected = layout
    dismiss(animated: true) {
      guard selected != TiebaTabLayout.saved else { return }
      if !TiebaPreferences.set(TiebaTabLayout.key, string: selected.stored) {
        TiebaStatusPill.shared.show(message: "底栏设置保存失败，请重试", style: .error)
      }
    }
  }
}
