// TiebaThreadViewController 的外观/滚动片（由 TiebaThreadViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
// 主题刷新、首屏入场动画与列表滚动回调。注意：applyPalette/applyInsets/
// applyChromeVisibility 等覆写方法**不能**搬进 extension——它们覆写的基类方法不是
// @objc，Swift 不允许在 extension 里覆写这类方法，因此留在主文件类体里。

import UIKit

extension TiebaThreadViewController {

  /// M-B ④：帖子页首屏入场（仅首次 viewDidAppear）。
  ///
  /// 为什么只动 list/skeleton：系统导航栏是 push 转场在管，这里再位移会与转场打架；
  /// 列表与骨架才是这个页面"自己"的首屏内容。12pt 上移 + 淡入走 `.fluid`
  /// （iOS 26 系统弹簧，ζ=1 临界，收尾干净），用精确版 `animate(motion:fade:)`：
  /// Reduce Motion 下位移立即落定、只剩 0.15s 淡入，绝不会出现"整屏上下滑"。
  /// 不进滚动回调，不做布局/约束动画（只动合成层 transform/opacity）。
  func playFirstScreenEntrance() {
    guard TiebaMotionWiring.allowsDecorativeMotion else { return }
    let targets: [UIView] = [list, skeletonView].filter { $0.isHidden == false && $0.window != nil }
    guard targets.isEmpty == false else { return }
    for target in targets {
      target.layer.removeAnimation(forKey: "tieba.motion.firstScreen")
      target.transform = CGAffineTransform(translationX: 0, y: 12)
      target.alpha = 0
    }
    TiebaMotionSpec.animate(
      .fluid,
      motion: {
        for target in targets { target.transform = .identity }
      },
      fade: {
        for target in targets { target.alpha = 1 }
      },
      completion: { _ in
        // 动画被页面消失/回收打断时兜底落终态，避免下次露出是半透明/偏移的。
        for target in targets {
          target.transform = .identity
          target.alpha = 1
        }
      }
    )
  }

  /// 主题色板（基类实现）+ 已知主贴占位同色（骨架期可见，必须一起换色）。
  /// 主题变化（含跟随系统时的实时切换）→ 重取主题重刷自绘色（页面底色/列表色板/页头）。
  func screenThemeDidChange() {
    applyPalette()
    floatingBar.configure(
      hasAgree: thread?.hasAgree ?? false,
      zanNum: thread?.zanNum ?? 0,
      isCollected: isCollected,
      palette: list.palette.base
    )
  }

  func handleScroll(_ scrollView: UIScrollView) {
    floatingBar.handleScroll(scrollView)
  }

  // MARK: - 阅读位置

  /// 屏幕上最靠上、换页后还在列表里的那一行，和它相对滚动位置的偏移。
  func readingAnchor(within ids: Set<String>) -> (postId: String, offset: CGFloat)? {
    let collectionView = list.collectionView
    let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
      guard rowPosts.indices.contains(indexPath.item),
            ids.contains(rowPosts[indexPath.item].id),
            let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
            frame.maxY > top
      else { continue }
      return (rowPosts[indexPath.item].id, frame.minY - collectionView.contentOffset.y)
    }
    return nil
  }

  /// 裁掉开头的楼层、或换了只看楼主 / 排序之后，把滚动位置摆对。
  /// 摆好之前 loadMore 不理会触底：旧的滚动量压在新列表末尾，会连着翻好几页。
  func settleScrollPosition(readingAnchor anchor: (postId: String, offset: CGFloat)?) {
    if let anchor {
      restoreReading(at: anchor)
    } else {
      // 换档；或者正在读的楼层也被裁掉了，离它最近的就是剩下的第一条回复。
      scrollToRepliesIfPassed()
    }
    restoresReadingPosition = false
    scrollsToReplies = false
    // 按摆好的位置重新判断一次触底：短列表填不满一屏，要接着翻页。
    list.reachEndArmed = true
    list.reachEndGateDirty = true
    list.setNeedsLayout()
  }

  /// 把刚才读的那一行放回屏幕上原来的位置。
  private func restoreReading(at anchor: (postId: String, offset: CGFloat)) {
    guard let index = rowPosts.firstIndex(where: { $0.id == anchor.postId }) else { return }
    let collectionView = list.collectionView
    collectionView.layoutIfNeeded()
    guard let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame
    else { return }
    setScrollOffset(frame.minY - anchor.offset)
  }

  /// 从回复开头看起：工具栏已经滚出屏幕顶部才动，停在工具栏上。
  /// 不动的话，长列表换成短列表会直接停在末尾。
  private func scrollToRepliesIfPassed() {
    let collectionView = list.collectionView
    collectionView.layoutIfNeeded()
    guard let main = lastPublishedModels.first, main.isMain,
          let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame
    else {
      list.scrollToTop(animated: false)
      return
    }
    let repliesY = frame.minY + (main.plan.toolbarFrame?.minY ?? frame.height)
      - collectionView.adjustedContentInset.top
    guard collectionView.contentOffset.y > repliesY else { return }
    setScrollOffset(repliesY)
  }

  /// 从消息、收到的赞进帖：滚到那条回复。行还没落地、或页面还没进窗口（安全区没定，
  /// 滚过去会被导航栏盖住）就先留着，落地和 viewDidAppear 各试一次。
  func scrollToLandingPostIfNeeded() {
    guard let target = landingPostId, hasLandedFirstPage, view.window != nil else { return }
    landingPostId = nil
    guard let index = rowPosts.firstIndex(where: { $0.id == target }), index > 0 else { return }
    view.layoutIfNeeded()
    list.scrollToRow(index: index, animated: false)
  }

  private func setScrollOffset(_ y: CGFloat) {
    let collectionView = list.collectionView
    let inset = collectionView.adjustedContentInset
    let minY = -inset.top
    let maxY = max(minY, collectionView.contentSize.height + inset.bottom - collectionView.bounds.height)
    list.withoutScrollCallbacks {
      collectionView.contentOffset.y = min(max(y, minY), maxY)
    }
  }
}
