# iPhone · 看照片和写回忆

maple 2026-12-03 23:14 认可手机样稿 v2，2026-12-04 00:24 全部定稿（含写完回忆那段的新版）。
样稿：`/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html`。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「图库」「评论」「修改历史」「一起记录」已经改名）。
第一部分实现点照片打字、草稿自动保存、完成落底与纸飞机、收藏、深色外观及未同步小云朵；第二部分补齐 AI 整理好（B3）、AI 结果落定动效（E4）及以前的版本面板（C10）。

<!-- approved: macos/Sources/MomentsPhone/Writing/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-writing.typing | 阶段 1 · 点照片直接打字 | 照片铺满整屏；左上返回、右上赤陶色「完成」两个玻璃按钮；写字面板是一块玻璃，跟着键盘浮起来：上面「地点 日期 时间」，下面输入框，右下角小字「✓ 草稿已存」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/B1-write.png | 05-02 | `MomentsPhoneUITests/WritingUITests/testTypingAutosavesDraftSwitchesAwayWithoutLossAndFinishes` |
| iphone-writing.done | 阶段 1 · 点「完成」后 | 键盘收起，面板落到底部、照片露出来；面板里对方的在上、我的在下（名字是彩色小字），开着 AI 时下面一枚小标「AI 整理中…」，最下一条「写留言…」；右上角变成 ♡（收藏） | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/B2-done.png | 05-01 | `MomentsPhoneUITests/WritingUITests/testReadingOrderFavoriteToggleAndOfflineUnsentMark` |
| iphone-writing.ai-done | 阶段 1 · AI 整理好 | 面板第一行地点变成新的，后面一枚小标「AI · 原为某某」+「撤销」；地点介绍是一块引号开头的「关于这个地方」，平时收起、点地名旁的引号展开，里面也有「撤销」；你写的字一个不改 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/B3-ai-done.png | 05-05 | `MomentsPhoneUITests/WritingAIUITests/testAISettledBadgeAboutThisPlaceAndUndoOnSeededPhoto` |
| iphone-writing.motion-open | 阶段 1 · 动效：点开照片 | 按下格子先微缩；松开照片弹簧放大（起步快、落位慢、轻回弹），途中用小图、落定后原图淡入；后面的页面变暗变糊往后退；返回、完成两个按钮从模糊里凝出来，面板跟键盘一起上来，错开零点几秒；往下拖照片跟手缩小，松手弹回格子；「减弱动态效果」时全换淡入淡出。数字以 docs/design/motion.md 为准 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/E1-write-motion.png | — 巡检截不到动画过程 | `MomentsCoreTests/WritingPageStateTests/testDismissDragScaleClampsBetweenOneAndMinimum` |
| iphone-writing.zoom | 阶段 1 · 看大图时放大 | 用系统原生的缩放容器与 UIKit 横向分页器（2026-12-12 拍板系统缩放，2026-12-14 对齐「照片」实测）：键盘未弹起时（含未写回忆照片）双指捏合、双击按手指位置放大到 2 倍并进纯黑底、隐藏状态栏，单击切纯黑底/隐藏界面与状态栏，放大后单指平移带系统惯性和边缘回弹，放过头、缩过头轻弹回适屏不关闭（从黑底往下捏小松手恢复顶底栏）；没放大时下拉照常跟手关闭、左右按入口范围翻页（从「时刻」进按当前网格顺序翻页，页间距 40 pt，拖过 50% 即切底部卡片首行地点与日期）、左边缘右滑照常返回；缩略图换成清晰图时横竖比例不同也不跳 | 2026-12-14 | 项目文件夹 item126/compare/zoom/index.html（及 photos-parity-report.md 第 7、8 条） | — 巡检截不到手势过程 | `MomentsPhoneUITests/WritingUITests/testNativeZoomPinchPansInsteadOfPagingOrClosingAndPullDownClosesWhenFitted`、`MomentsPhoneUITests/WritingUITests/testPhotosParityPagingScopeInterPageGapDoubleTapScaleBlackBackdropAndBelowFitPinch` |
| iphone-writing.motion-done | 阶段 1 · 动效：写完 | 点「完成」按钮鼓一下，面板落底轻弹一下；纸飞机直接画在照片上、不加框，位置屏高约 40–45%，亮照片用 A 色、暗照片用 C 色，就是图标那一秒的动画（见 motion.md 第 6 节）；写完轻震一次 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/E3-done-plane.png | 05-03 | `MomentsPhoneUITests/WritingUITests/testTypingAutosavesDraftSwitchesAwayWithoutLossAndFinishes` |
| iphone-writing.motion-ai | 阶段 1 · 动效：AI 结果出来 | 「整理中」小标变宽成结果，地名旧的淡出、新的淡入 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/E4-ai-settles.png | — 巡检截不到动画过程 | `MomentsCoreTests/WritingAIStateTests/testAIMotionReplacesDisplacementWithCrossfadeUnderReduceMotionAndSkipsUndoAnimation` |
| iphone-writing.earlier-versions | 阶段 1 · 以前的版本 | 名字旁边多一个「以前的版本」，点开一张面板：左上 ×、标题「我的回忆 · 以前的版本」；先是「现在 · 时间」那一版，再是「时间 · 另一台设备上的版本」；底下一句说明（较新的留下、另一版存在这里不会丢、长按复制）；只读 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C10-earlier-versions.png | 05-06 | `MomentsPhoneUITests/WritingAIUITests/testEarlierVersionsSheetOpensReadOnlyAndClosesOnSeededMemory` |
| iphone-writing.dark | 阶段 1 · 深色写回忆 | 写字面板和键盘都是深色玻璃，照片照常 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N4-dark-write.png | 05-02 | — 发版巡检自动拍深色总览图，人看对照 |
| iphone-writing.original-loading | 阶段 2 · 原图还没下来 | 先显示模糊小图，中间玻璃小条「正在从 iCloud 取原图」，取的时候照样能写；没网时改成「没有网络，先看小图」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C8-original-loading.png | — 阶段 2 | — 阶段 2 |
| iphone-writing.original-on-mac | 阶段 2 · 手机上没有这张图 | 照片位置是一块浅色卡：划掉的图标、「原图在 Mac 上」和一句说明；下面回忆照常能看能写 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C9-original-on-mac.png | — 阶段 2 | — 阶段 2 |
| iphone-writing.people-in-photo | 阶段 2 · 照片里有谁 | 面板第一行是照片里的人（头像 + 名字的小标），没认出来的显示「这是谁？」，点名字进这个人的页面 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/P3-who-in-photo.png | — 阶段 2 | — 阶段 2 |
