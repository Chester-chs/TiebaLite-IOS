# Fork 改动说明（quality-filter 分支）

这个 fork 基于 [toamdou/TiebaLite-IOS](https://github.com/toamdou/TiebaLite-IOS)（GPL-3.0），
目标是「只看高质量帖子」，界面布局参照 cilicili。所有改动都在 `quality-filter` 分支。

合并上游更新时，重点看下面「改过的上游文件」：新功能尽量放在新文件里，上游文件只加了几行接入代码。

## 新功能

| 功能 | 说明 |
|---|---|
| 质量门槛 | 最低回复数、最低点赞数、最低浏览量、作者最低等级；0 = 不过滤。浏览量和作者等级为 0 时视为接口没给，不参与判断；置顶帖不受门槛影响 |
| 作用范围 | 默认只对首页「推荐」生效；可选「应用到热榜」「应用到吧内列表」。关注动态只按屏蔽的吧过滤 |
| 屏蔽的吧 | 推荐、关注动态、热榜里隐藏；进到吧里照常显示。推荐卡片菜单的「屏蔽吧」会同时写入本机列表（服务端反馈失败也生效） |
| 自动补页 | 推荐流开了任一过滤规则后，一批过滤完少于 6 条就自动多拉，每次最多 3 页；仍然为空时提示「这一批都被过滤掉了」并给刷新按钮 |
| 吧名整理 | 屏蔽的吧读写都过 `cleanedForumNames`：去空、去重（按规范化吧名）、吧名最长 40 字 |
| 进吧默认看精品 | 吧里有精品板块时，进吧直接打开精品 |
| 底栏 | 默认显示首页、关注的吧、消息、我的。可隐藏、恢复和调序，路由索引不变 |
| 首页分段 | 只显示推荐、热榜。长按推荐可切换内容，关注的人、广场可在设置里加入长按菜单 |
| 设置 | 设置首页分组改为 外观与主题 / 内容过滤 / 使用习惯 / 图片与流量 / 账号与安全 / 通用；新增「内容过滤」页 |

## 2.4.2（15）签到、吧页与帖子修复

- 帖子卡片底部从左到右调整为分享、评论、点赞。图标和计数一起移动，读屏顺序同步更新，保留原有三列等距布局和点按范围。
- 桌面图标减少四周留白，放大气泡和「贴」字。浅色、深色、着色图标按同一比例排版，关于页和灵动岛同步。应用名称和标识不变。
- 吧内各板块的普通帖子和首页推荐一样，默认一帖一卡。保留置顶横幅、板块栏、刷新按钮和用户明确选择的扁平外观。
- 批量签到的结果在接口的 `info` 字段，之前读的是 `sign_list`，签上了也显示 0。重复签到码除 1101 外补认 160002。返回矛盾或没有确认的不算签上，改为单吧补签。官方批量接口报错、超时或返回异常内容时转为逐吧签到，由单吧结果确认是否已签，失败会写出原因。中途断网或换号就停下，已经签上的照样保留。个人页、签到页、关注列表、吧页共用一份勾号，在吧页单独签到后重新打开 App 也还在。
- 后台自动签到先更新关注列表，漏掉的吧逐个补签，完成或失败都会通知，点通知打开签到页。签完后重新打开 App，今天的勾号不会被还没更新的服务器数据抹掉。回到前台或跨过零点时重新读取签到数。跨天后取消关注一个吧，不会再把昨天的勾号记成今天的，之后的签到照常提交。未读数量改读正确字段，切换账号时清掉旧角标。
- 吧页点击、点赞、长按菜单按屏幕上的行取帖，屏蔽后返回不会点到相邻的帖子。翻页不再拼进旧缓存，按帖子 id 去重，取消 200 条裁剪。整页被过滤时自动补页，连续最多 3 页，之后可以点「继续加载」。缓存首屏不覆盖吧名片和签到状态。下拉刷新失败会提示。
- 吧页的排序和精品分类放回右上角「更多」菜单，按当前板块显示，选中项打勾。在吧页登录或换号后重新加载，不再留着上一个账号的名片和点赞。刷新途中点的关注和签到，不会被晚到的旧名片盖回去。取消关注后再刷新，不会又变回「已关注」；在吧页关注、取消关注，关注列表马上跟着变，正在刷新的旧名单也盖不回去。
- 列表翻页只更新变化的行，横滑图片不会跳回第一张。行数很多的板块滑回开头不再出现空白卡片。改字号等排版设置后保住正在看的那一条。滑动途中补上的图片不会压住下一条。
- 快速点赞再取消时只按最后的选择提交，迟到的失败或更早的刷新不会改掉红心和计数。换号后旧账号的结果直接丢弃。缺少首楼编号时先查询，不再用帖子编号代替。首页、话题、搜索、用户主页、吧页和帖子页共用一份点赞记录，一处点赞处处同步。搜索和用户主页的接口不给点赞状态，本次运行里赞过的会自动点亮，没赞成功时两处一起退回。搜索里点赞后换排序再换回来，赞数不会少 1。吧页、话题里的转帖卡，点赞点的是这一帖，不是被引用的原帖。超时等结果不明时提示「未确认」，不再说成失败。
- 卡片标题刚好占满一行时，下面不再多出一行空白，「加载更多」也不再误出现。量文字高度时误用了系统默认的左右各 5pt 留白，每段文字都按窄 10pt 计算。
- 话题页的标题最多显示两行，简介显示全文；消息和吧内搜索的正文显示两行。之前量高度时都被当成一行，后面的字看不到。
- 点「不感兴趣」后马上滑走，那一条也会移除，下面的卡片不会错位。收起动画结束时，下方卡片不再弹回再跳上去。
- 帖子页切换只看楼主或排序失败后恢复原来的选项。从消息、收到的赞进帖，直接停在那条回复所在的楼层，楼中楼的回复也一样；这时按正序显示，可以接着往后翻。多页帖子选倒序时从最新一楼开始，往下翻到更早的，之前先出来的是最早那一页。点赞、投票、收藏后旧缓存失效。跳页输入超大数字不再闪退，跳页失败时保留原来的列表。楼中楼首页全被屏蔽时可以继续加载；从中间某页进帖、连续跳页遇到同样情况时，不再一直停在骨架屏。
- 用户主页刷新失败时保留已经加载的帖子，不再清空成「还没有发过贴子」。加载中、加载失败、确实没有内容分开提示，失败可以轻点重试。登录或换号后整页按新账号重新加载，上一个账号才看得到的关注名单不会留在屏上。关注一个人之后重开 App，按钮不会又变回「关注」。
- 首页的关注动态用到旧缓存时，刚点的赞不会又灭掉。
- 切换账号后消息页先清空再加载。登录成功后「我的」和「消息」立即刷新。收藏页取消几条后翻页不漏收藏。消息和浏览记录刷新时不会点到相邻的一条。取消收藏、删除单条浏览记录放在卡片右上角的「更多」里，原来的左滑一直没有接上系统。收藏页刷新时，正开着的「更多」菜单照常可用。
- 搜索切换分段后继续从正确的页码往后加载，结果没回来就切走也不会误报没有结果。结果标题和摘要里的引号、&、单引号不再显示成 `&quot;` 这类代码。签到榜、吧广场快速切换分类时，上一类的内容不会盖住新分类的加载或失败提示。
- 重置设置后屏蔽名单立即失效，确认框写明会清空屏蔽名单。导入备份时跳过重复的屏蔽词。内存告警只清内存，不再清空磁盘图片。
- 设置行、状态提示、滑杆标题在大字号下换行。「我的」四个快捷入口放不下时分成两排。提示会由 VoiceOver 念出。
- 自测增加小屏流程，用 iPhone SE 尺寸分别跑大字号和深色模式，并定时抓取调用栈。单元测试增加批量与单吧签到的解析，默认改用 Intel 机器。

## 2.4.2（14）自定义底栏、签到计数和卡片阅读

- 在「我的 → 首页与导航 → 自定义底栏」开关入口，拖动把手或点名称上下移动。点完成后保存，取消不改原布局。至少保留一项，支持恢复默认。沿用原侧边栏排列和设置备份。
- 选择隐藏「关注的吧」后，仍能从「我的」快捷格打开。隐藏的首页和消息会进入「我的 → 更多页面」。隐藏「我的」后，从第一个可见页面右上角的人像进入。隐藏启动页时从底栏第一项启动。
- 设置选择器为标题、说明和当前值分配空间，长内容换行。消息检查频率的说明集中在组尾。
- 一键签到分开计算今日已签、本次新签、失败和未处理。已签的吧计入今日总数，不重复计经验。签到完成后刷新页面，通知、提示与灵动岛使用相同的统计口径。
- 首页推荐流默认一帖一卡，保留主动选择的扁平风格。共用信息流操作区按评论、点赞、分享三列等距排列，增大数字和图标。
- 主帖与各楼回复独立成卡，楼中楼预览使用内嵌底色。默认帖内标题由 22pt 调至 24pt，保留用户设置的字号，收小头像、昵称、等级和楼主标记，正文大小不变。
- 回归测试增加签到统计、底栏配置与异常导入。模拟器新增看帖与回复、消息通知、三项底栏、重启、移动、隐藏页面与还原操作。

## 2.4.1（13）列表、切换与撤销修复

- 首页仍只有推荐、热榜。首次打开推荐时不再提前请求热榜。游客长按选择关注动态后保留原推荐列表与正确的菜单勾选，保留登录提示。
- 推荐、话题的空白区域可下拉刷新，刷新和重试按钮也能直接点。屏蔽或移除最后一个帖子时清空旧行。列表变短后忽略越界回调，补页遇到失败从缺失页继续。
- 热榜分类为空时保留分类栏，切换失败时显示原来的分类和帖子，页脚可以重试。吧内各板块独立处理首屏和翻页，切回时接上后台返回的内容。
- 第 12 次构建复测时，来回切板块后读屏偶尔还会报「正在加载」。第 13 次构建在移除加载提示前停止转圈并清空文字，读屏只访问当前板块。
- 切换账号后丢弃旧列表请求，个人资料、关注的吧和签到进度按当前账号更新。首页区分混合与只看关注的首屏缓存。
- 点楼中楼时按当前楼层位置处理，移除复用行残留的读屏入口。快速撤销取消收藏时按顺序处理两次操作，失败后恢复正确列表。保存图片和分享同时进行时避免弹窗互相阻挡，并清理分享临时文件。
- 增加列表边界与补页单元测试。04 号流程避开导航栏遮住的楼中楼入口，找到候选后检查弹窗开关。12 号覆盖游客收藏、热榜分类和吧内板块切换。

## 2.4.0（11）悬浮控件与液态玻璃

- 「我的」点头像或昵称进主页，点帖子数看自己的帖子。资料卡下保留签到、收藏和历史等快捷操作，有个人资料时显示编辑和通知入口。右上角可进入完整设置，登录后可管理账号。
- 参考 [cilicili 的个人页](https://github.com/Rone89/cilicili/blob/main/bili/Sources/Features/Mine/MineView.swift)（GPL-3.0）的分组。「我的」直接展示体验与浏览、内容与隐私、存储与高级、关于。可直接打开设置备份与恢复、导出设置、查看版本和检查更新。与齿轮页共用同一份设置和操作，退出登录只放在完整设置页。
- 检查更新时区分本机版本和最新发布版。发布日期、更新说明始终对应 GitHub 已发布的版本，避免把旧版说明标在侧载测试包上。
- 首页只有推荐、热榜两页。长按「推荐」临时切换系统推荐和关注的吧动态，不写入偏好。设置 → 首页与导航 → 首页内容保留已选的来源，没有保存偏好时默认系统推荐。
- 首页分段使用一层系统玻璃，保留点击、拖动、横滑联动和滚动收起。吧页板块栏保留吸顶布局，扩大点按范围，减轻选中阴影。
- 帖子底部操作条改用常规玻璃，减少底下文字干扰。吧页悬浮按钮由系统搭配图标前景与主色背景。
- 吧页加载结束后移除提示层，避免读屏仍停在「正在加载」。主帖的显示状态纳入「只看楼主」和排序选择，翻页仍单独更新页码。
- 看图顶栏取消整片玻璃，保留按钮和页码衬底。照片上的进度提示用深底白字，普通提示和收藏撤销条随明暗主题变化。
- iOS 26 起使用原生玻璃，旧系统用系统模糊材质。自绘浮层跟随降低透明度和增强对比度切到实底，减弱动态效果时减少弹动。保留原有设置、列表位图、导航和底栏。
- 自测补充吧头回拉、图片查看、帖子筛选、外观切换与首页滑动截图。11 号流程从「我的」直达检查更新和导出设置，09 号继续覆盖齿轮入口。依赖在线内容的条件步骤以实际截图为准。

## 2.3.0 界面调整 + 设置重排 + 备份恢复

| 变化 | 说明 |
|---|---|
| 吧头卡片 | `UI/ListKit/TiebaForumHeaderView.swift`：吧信息做成四周留边的圆角悬浮卡（阴影、细描边、顶部渐变光），等级徽标移到吧名同一行 |
| 评论 / 点赞数 | `UI/ListKit/TiebaFeedRowLayout.swift`：帖子卡底部的图标 15 → 18、数字 12.5 → 15 |
| 楼中楼 | 路由 `thread/[id]/subposts` 改为底部弹出表单（顶部小横条、左上关闭、右上刷新、「全部回复 · N」）；`App/TiebaNavigator.swift` 处理「表单上再开页面」 |
| 设置首页 | 参照 cilicili：首页只放入口行（图标 + 标题 + 当前值摘要）。分组 体验与浏览 / 内容与隐私 / 账号与签到 / 存储与高级 / 关于 / 退出登录 |
| 设置子页 | 首页与导航、看帖与回复、隐私设置（`TiebaHabitSettingsViewController.swift` 三个子页）；图片类开关并入「图片与流量」；卡片排版两项并入「外观与显示」；振动总开关并入「振动反馈」；「更多设置」拆成 消息通知 / 缓存与数据。键名和默认值都没变 |
| 设置备份与恢复 | `Core/TiebaSettingsBackup.swift` + `Features/Settings/TiebaBackupSettingsViewController.swift`：导出 / 导入 JSON（偏好、屏蔽词、屏蔽用户、反感吧）；不含登录凭据；导入逐项校验 |
| 更新后保持登录 | `Core/TiebaCredentialMirror.swift`：登录凭据在 App 自己的目录里再存一份（系统文件保护、不进备份），Keychain 读不到时用它恢复；可关闭（开关是副本旁的标记文件，不是偏好，重置设置和导入备份都不改它）。接入点 `Core/TiebaKeychain.swift`、`Core/TiebaBackgroundSnapshot.swift`、`App/TiebaAppBootstrap.swift` |
| 自测 | 04 增加楼中楼表单；05 走新的设置路径；新增 09（导出设置） |
| 设置行说明小字 | `UI/Components/TiebaFormCells.swift`：补回 `config.secondaryText = row.subtitle`。上游 3aea0dc 调副标题字号时把这行赋值一并删了（字体 / 颜色 / 行数都还在），所有设置行的副标题都不显示；设置首页的摘要、备份页的状态都靠它 |
| 备份导入的校验 | 键名前缀白名单 + 偏好键名敏感词黑名单；值必须是合法 JSON 且类型与本机同名键一致；数字有范围（`cacheMaxSizeMb` 等单独登记，其余 ±1e12）；屏蔽词 / 屏蔽用户 / 反感吧要能解成各自结构且 id 与键名逐字节一致；导入的正则屏蔽词要能编译且不是嵌套量词；文件最多读 4 MB |
| CI 装 bazelisk | `selftest.yml`、`build-ipa.yml`：运行机已有 `bazel` 就不再 `brew install bazelisk`。Homebrew 不再给 Intel 机器提供预编译包，无条件安装 = 现场从源码编 go 再联网拉依赖，网络一抖整步失败（2026-12-11 实际发生） |

## 2.2.3 闪退记录 + 自测

| 变化 | 说明 |
|---|---|
| 闪退记录 | `Core/TiebaCrashRecorder.swift`：未捕获 ObjC 异常（同步写全文）+ 信号类闪退（信号处理器只用 open/write/backtrace_symbols_fd 与预分配缓冲区）+ 最近 80 步操作足迹（打开的页面路径、底栏、请求失败的路径与错误码、前后台/内存告警）。存 `Application Support/Diagnostics/crash-*.txt`（排除 iCloud 备份，最多 20 条），记录头含主二进制 UUID 与加载地址 |
| 系统诊断 | `Core/TiebaMetricKitReceiver.swift`：MetricKit 下次启动交付的闪退诊断转存成「系统诊断」记录（侧载能否收到看系统） |
| 闪退与日志页 | 设置 → 更多设置 → 问题反馈 → 闪退与日志：最近操作 / 闪退记录全文（复制、分享）/ 测试闪退记录；上次闪退过则启动 2.5s 后提示一次（`TiebaDiagnosticsPrompt`）|
| 足迹接入点 | `TiebaNavigator.navigate`（路径，去掉参数）、`TiebaMainTabBarController.handleTabSelection`、`TiebaHttpClient.send/sendData` 失败分支（只记路径 + 状态码/错误码，不记参数、请求头、Cookie）|
| dSYM | build-ipa 多传一个 Artifact `dsym`（`dSYM.zip`，保留 90 天）：配合记录头的 UUID/加载地址把地址还原成函数名 |
| 页面提速：按下预载 | 列表行按住约 0.08 秒（没在滑）就开始拉帖子首屏：`TiebaKindListContentView.onRowPressBegan`（只上报不拦截的长按手势 + 允许同时识别的代理）→ 推荐流 / 吧内列表 → `TiebaThreadWarmup.warmNow`；热榜用 `didHighlightItemAt`。松手进帖时内存命中或与在途请求合并（上游 TiebaHttpClient 本来就有在途合并） |
| 页面提速：进吧预热 | 「关注的吧」按下某个吧（`didHighlightItemAt`）→ `Features/Forum/TiebaForumWarmup` 开始拉吧页 bootstrap；吧页 `startBootstrap` 接手（20 秒内有效，在途就等） |
| 页面提速：Wi-Fi 多预热 | 滚动停稳后的帖子预热：Wi-Fi/有线且非低数据模式每轮 4 条、同时 3 个；蜂窝/热点/低数据模式仍 2/2 |
| 页面提速：补页并发 | 推荐流设了门槛时的自动补页：后两页同时拉（一个往返），不够再补第三页；按帖子 id 去重（加载更多也与已展示的去重） |
| 首页「关注」 | 用户反馈推荐里全是陌生帖子（百度全站推荐 + 一刀切门槛滤掉了关注的小吧）。新 `Features/Explore/TiebaFollowedFeed.swift`：关注的吧按我在该吧的等级排，每页轮流取 8 个吧、每吧取一页（`TiebaForumFeedAPI`，按回复时间、带页缓存，并发 4），去置顶、按「回复 + 2×点赞」取吧内前 3 条，各吧穿插；「关注的吧为主」每 3 条夹 1 条系统推荐。首页分段改为「关注 \| 推荐 \| 热榜」（第一个即默认），原「关注」（关注的人）改名「关注的人」。未登录时「关注」退回系统推荐 |
| 首页内容设置 | 设置 → 导航与刷新 → 首页内容：`homeFeedMode` = `mixed`（默认，关注的吧为主）/ `followedOnly` / `recommend`（「推荐」排第一） |
| 自测 | `.github/workflows/selftest.yml` + `.maestro/`：推送到 quality-filter（App 代码或自测脚本有变化）即在模拟器上跑 7 条主流程并逐步截图；之后单独跑 `.maestro/crash/08-crash-recorder.yaml` 故意闪退一次验证记录链路。意外闪退或流程失败 → 判失败，不发版 |
| 自测不再卡死 | Maestro 2.13 每条流程收尾都 `simctl spawn … log show` 扫一遍模拟器日志找闪退，自带的 30 秒超时在 `readText()` 之后才生效（上游 main 仍如此）；CI 上推送服务 apsd 每秒刷上千行日志，扫一次几分钟、越来越久，曾卡满整步超时。工作流里放了一个 `xcrun` 垫片只给这一种调用加 60 秒上限，并尽量停掉模拟器的 apsd。第 4 条流程改为从热榜进帖 |
| 吧页不再一片空白 | 分页就绪后吧页不用全屏状态页，而列表一条没有时页脚（转圈 / 重试）不显示 → 首屏加载中、没帖子、加载失败都是同一片空白。`TiebaForumBoardListView` 加贴顶提示层：首屏加载转圈、「这个板块暂时没有帖子 + 刷新」、「帖子都被过滤掉了」、「加载失败 + 原因 + 重试」；没帖子 / 失败各记一条足迹（板块名 + 条数或错误码，不记吧名与错误文案）。`handleListEvent(_:boardIndex:)` 换板块时补上行缓存作废（上游遗漏：版本串里没有板块下标，事件早于落位回调时会拿到上一个板块的行） |
| 进吧看不到帖子（根因） | 服务端 `nav_tab_info` 给「最新」「热门」「吧主推荐」这些非通用板块（`is_general_tab = 0`）发的 `tab_id` 不是 0，上游 `TiebaForumBoards.makeBoard` 只在 `tab_id == 0` 时走 `frs/page`，其余都走 `generalTabList`；后者对非通用板块恒回 12 字节的空列表，默认板块永远没帖子。现在非通用板块一律走 `frs/page`（标题 / `tab_type` 13 热门、14 最新；「吧主推荐」= 精品区），认不出的（如「话题」）不展示；`TiebaForumBoardAPI.page` 真正带上生效排序与精品分类。用与 App 相同的匿名请求在英国家宽和 GitHub 机房都验证过 |
| 吧内发帖人全是「吧友」 | `frs/page` 每条帖子带一个只有扩展字段的 `author` 壳，真正的昵称 / 头像在 `user_list`（按 `author_id` 对）。`TiebaForumAPI.typedThread` 原先「有 author 就用它」，现在内嵌的没内容时改用 `user_list` |
| 吧头压在状态栏 / 导航栏后面 | 原先把安全区顶写进 `mainTableView.contentInset`，而 JXPagingView 的收拢上限 = 页头高 − 吸顶偏移（110 − 122 = −12，为负），且 JX 自己也改写 contentInset ⇒ 一进吧吧名片就被钉在栏后面。现在安全区那段空白算进页头（`TiebaForumPagingHeaderHost` 的顶部空白），本页不再写 contentInset；分页器换成上游的 `JXPagingListRefreshView`（吧头展开后列表才能下拉刷新）；`[0, 吸顶偏移)` 铺一层页面底色，收拢时吧名片在栏下沿被切掉；完全收拢时对无障碍隐藏 |
| 板块栏按钮贴顶 | `TiebaForumBoardsBarView.layoutButtons` 在内层 scrollView 还没布局（0 高）时算纵向位置，按钮被排到 y = 0；改用 glassContainer 的高 |
| 图标 | 换成贴吧气泡样式（紫色气泡 + 粉 / 青错位描边 + 白色「贴」），浅色 / 深色 / 着色各一张，关于页与灵动岛同步 |
| dSYM 真正产出 | `--apple_generate_dsym` 只是开关，要 `--output_groups=+dsyms` 才生成；必须先建 `//:App` 再建 `//:AppStripped`（`bazel-bin` 跟最后一次顶层目标走）；zip 不能带 `-y`（Bazel 输出里是符号链接） |

## 2.2.2 修复

| 变化 | 说明 |
|---|---|
| 空列表一拖就闪退（上游 bug） | 吧页列表还没加载出来（0 个 section）时拖动，滚动预热 `aheadIndexPaths` 直接问 `numberOfItems(inSection: 0)` → UIKit 断言 `_existingNumberOfItemsInSection:` 闪退（2.2.0 实机三份崩溃日志同一调用链）。两处都改走 `TiebaKindListContentView.currentItemCount`（先判段数，已改为 internal） |

## 2.2.1（q2）新增

| 变化 | 说明 |
|---|---|
| 名字与版本 | 显示名改为 Tieba；版本 2.2.1（build 7），灵动岛扩展的版本号在 `Extensions/TiebaLiveActivity/BUILD.bazel` 同步改 |
| 检查更新 | 改读本 fork 的 Releases（`TiebaUpdateService.latestAPI`）；以后发版要递增版本号，否则检测不到 |
| 滑动时底栏 | 新偏好 `tabBarScrollBehavior`：`fixed` / `minimize`（系统收成小胶囊）/ `hide`（整条隐藏，往回滑 / 回到顶部 / 离底 120pt 内时出现，只作用于手机上的 tab 根屏，`App/TiebaTabBarScrollBehavior.swift`）；未设置时按旧开关 `tabBarMinimizeEnabled` 推断 |
| 设置首页 | 参照 cilicili：外观与主题 / 导航与刷新 / 内容过滤 / 浏览 / 振动与签到 / 账号与安全 / 通用；「浏览」直达三个子页，「阅读与贴子」改名「看帖」；首页分段、启动默认页、双击回顶挪到「导航与刷新」 |
| 只看楼主 | 开启时药丸填满主色，切换时弹提示「只看楼主 / 显示全部回复」 |
| 消息页 | 关掉大标题（会压住首行） |
| 时间显示格式 | 档位名缩短为「相对时间 / 绝对时间」（原来太长，压到标题上） |

## 新增偏好键

| 键 | 类型 | 默认 | 含义 |
|---|---|---|---|
| `qualityMinReplies` | 数字 | 0 | 最低回复数 |
| `qualityMinAgrees` | 数字 | 0 | 最低点赞数 |
| `qualityMinViews` | 数字 | 0 | 最低浏览量 |
| `qualityMinAuthorLevel` | 数字 | 0 | 作者最低等级 |
| `qualityApplyToHotList` | 布尔 | false | 门槛也作用于热榜 |
| `qualityApplyToForum` | 布尔 | false | 门槛也作用于吧内列表 |
| `qualityForumOpensGood` | 布尔 | false | 进吧默认打开精品板块 |
| `qualityBlockedForums` | JSON 字符串数组 | `[]` | 屏蔽的吧（按用户看到的吧名保存） |
| `homeFeedMode` | 字符串 | `recommend` | 「推荐」默认来源。仍支持 `mixed` 和 `followedOnly` |
| `exploreShowConcern` | 布尔 | false | 推荐的长按菜单显示「关注的人」 |
| `exploreShowSquare` | 布尔 | false | 推荐的长按菜单显示「广场」 |

改动了默认值的已有键：`startTab` 默认从 `index` 改为 `explore`；`tabOrder` 为空时按 `explore,index,notifications,profile` 摆放。

## 新文件

- `Sources/TiebaNative/Core/Models/TiebaQualityFilter.swift`：门槛与屏蔽吧的纯逻辑（只依赖 Foundation，单元测试直接编译）
- `Sources/TiebaNative/Core/Models/TiebaQualityFilter+Store.swift`：偏好读写、信息流条目 → 判定指标
- `Sources/TiebaNative/Features/Settings/TiebaContentFilterSettingsViewController.swift`：设置 → 内容过滤
- `Tests/QualityFilterTests.swift`：单元测试
- `.github/workflows/tests.yml`：推送时在云端跑单元测试

## 改过的上游文件

- `Core/Networking/TiebaFeedAPI+Filter.swift`：`visible` / `isVisible` 加质量参数（带默认值）
- `Features/Explore/TiebaExploreFeedViewController+Data.swift`：推荐流套门槛与自动补页，关注动态不套门槛
- `Features/Explore/TiebaExploreFeedViewController+Action.swift`：「屏蔽吧」同时写本机列表
- `Features/Explore/TiebaHotListViewController+Data.swift`：热榜接入
- `Features/Explore/TiebaExploreViewController.swift`：首页分段可配置
- `Features/Forum/TiebaForumViewController+Data.swift`：吧内列表接入、行缓存版本串
- `Features/Forum/TiebaForumViewController+Paging.swift`：进吧默认精品
- `App/TiebaNavigator.swift`、`App/TiebaNavigationRoute.swift`、`App/TiebaAppBootstrap.swift`：底栏顺序、名称、启动页
- `App/TiebaNotFoundViewController.swift`、`Features/Web/TiebaWebViewController.swift`：「返回首页」落到推荐流
- `Features/Home/TiebaHomeViewController.swift`：标题改为「关注的吧」
- `Features/Settings/TiebaSettingsViewController.swift`、`Features/Settings/TiebaHabitSettingsViewController.swift`：设置分组、启动页选项
- `Core/Routing/TiebaRoute.swift`、`App/TiebaNativeRoute.swift`：新路由 `settings/content-filter`
- `Sources/TiebaNative/BUILD.bazel`、`Tests/BUILD.bazel`：导出和测试目标

## 打包

在 GitHub 的 Actions 页面手动运行「Build iOS Unsigned IPA」，或推送 `v*` 标签（会自动发布 Release）。
产物是未签名 IPA，导入 LiveContainer（或 SideStore）即可。iOS 17 的旧底栏路径没有做顺序调整（只影响 iOS 17）。
