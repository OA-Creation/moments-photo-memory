# iPhone · 最近

maple 12-03 23:14 认可手机样稿 v2，12-04 00:24 全部定稿（含写完回忆那段的新版）。
样稿：/mnt/project-files/design/iphone-mock-2026-12-03/v2/iphone-mock-v2.html。
文案以 `docs/design/copy.md` 第 4 节的现行叫法为准（样稿上的「图库」「评论」「修改历史」「一起记录」已经改名）。
本清单覆盖阶段 1（U5）与阶段 2（R1）。

<!-- approved: macos/Sources/MomentsPhone/Recent/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-recent.stage1 | 阶段 1 · 最近 | 大标题「最近」；「新动态」一组卡：每行左边小图、右边「谁 写了一条回忆 / 在你的回忆下留言」、时间（2 小时前）、正文头一行，没读过的前面一个小圆点；「还没写的」一排横滑大图，每张左下角玻璃小标「篇章名 · N 张没写」；点任意一张进写回忆 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A2-recent-stage1.png | 02-01 | `MomentsPhoneUITests/RecentUITests/testRecentShowsWhatsNewAndUnwrittenAndOpensPhoto` |
| iphone-recent.dark | 阶段 1 · 深色 | 底是暖棕黑，卡片亮一级，字是暖白不是纯白 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/N1-dark-recent.png | 02-01 | — 深色外观由发版巡检深色截图与 `MomentsPhoneTests/PaperNightTests` 把关 |
| iphone-recent.new-from-partner | 对方写了新回忆 · 浮动条 | 底栏上方一条玻璃浮动条：对方头像 +「某某新写了 N 条回忆」+ 右箭头，点它跳到那一条（动效见 motion.md 第 7 节：凝出来、4 秒后淡出） | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A1-recent.png | — 合成数据暂无启动后对方新写入场景，待 App 接线补到达事件 | `MomentsCoreTests/RecentFeedTests/testPartnerArrivalDetectsOnlyNewPartnerMemories` |
| iphone-recent.stage2 | 阶段 2 · 最近 | 标题下一排人物头像（和 Mac 同一张头像，人多往右滑，最后是「N 人 / 全部」）；按天分组「今天 12月3日 周四 · 6 张」，一大两小，多出来的显示「+3」；每天下面一条「写下这一天…」；照片角上小圆点表示谁写过（赤陶是我、紫是对方、半半是两人都写了）；当天属于某篇章时左上角玻璃小标「篇章名」，点了进篇章 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/A1-recent.png | 02-03 | `MomentsPhoneUITests/RecentUITests/testRecentStage2ShowsPeopleStripDayCollageOverflowAndOpensChapter` |
| iphone-recent.write-day | 阶段 2 · 写「这一天」 | 点「写下这一天…」：上面留着这天的照片，输入框跟着键盘浮起来，右上角「完成」 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/B4-write-day.png | 02-04 | `MomentsPhoneUITests/RecentUITests/testRecentStage2WriteDaySavesMemory` |
| iphone-recent.photos-limited | 阶段 2 · 照片权限只选了部分 | 顶上一张卡：「只能看到你选的 N 张照片」、一句说明、「允许全部照片」（主按钮）和「再选一些」；全部允许时不出现 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C4-photos-limited.png | 02-05 | `MomentsPhoneUITests/RecentUITests/testRecentStage2PhotosLimitedBannerShowsActionsAndSelectedPhotos` |
| iphone-recent.photos-denied | 阶段 2 · 照片权限被拒 | 「最近」中间：划掉的照片图标、「Moments 看不到你的照片」、两句说明、「去设置里允许」按钮直接跳系统设置 | 2026-12-04 | /mnt/project-files/design/approved-mockups/iphone/screens/C5-photos-denied.png | 02-06 | `MomentsPhoneUITests/RecentUITests/testRecentStage2PhotosDeniedShowsGuidanceWhileKeepingWhatsNew` |
| iphone-recent.photos-soft-prompt | 阶段 2 · 照片权限未询问（软提示） | 启动时不冷弹系统授权框；「最近」里展示温和说明卡：暖色圆角照片图标、「按天看看你近期拍的照片」、一句说明（方便随时写几句回忆、收进相簿，原图留在「照片」App 里）、主按钮「查看我的近期照片」，点击后才弹系统授权框 | 2026-12-15 | /mnt/project-files/design/approved-mockups/iphone/screens/13-photo-permission-soft.png | 02-07 | `MomentsPhoneUITests/RecentUITests/testRecentStage2PhotosSoftPromptAppearsBeforeRequestAndLoadsOnTap` |
| iphone-recent.daily-feed | 日常流 · 预览卡与圈子筛选 | 「最近」顶部「日常分享」预览卡（最新 1–2 条图文 + 未读圆点 + 右上「全部 ›」），推入「日常」页：横向圈子筛选胶囊（「全部 / 我们俩 / 小群」）、暖纸大图卡片、外语正文自动接 `TranslatedTextBlock` 注脚、AI 地点轻标、喜欢心形切换与行内写留言 | 2026-12-15 | /mnt/project-files/design/approved-mockups/iphone/screens/03-daily-feed-translate-promote.png | 02-08 | `MomentsPhoneUITests/RecentUITests/testRecentDailyPreviewOpensFeedFiltersAndInteracts` |
| iphone-recent.daily-promote-sheet | 日常流 · 收进篇章面板 | 本人日常卡片右下角「＋ 收进篇章」胶囊，点按弹出原生底部面板：顶部 48×48 缩略图与日期/摘要、「按日期推荐」与「近期篇章」分组（40×40 封面 + 日期范围 · 结伴的篇章 / 仅自己）、内联展开式「新篇章…」输入框、底部赤陶主钮「收进「%@」」、零警告条；收进后原地变为鼠尾草绿「✓ 已收进「%@」」可直达篇章 | 2026-12-16 | /mnt/project-files/design/approved-mockups/iphone/screens/01-promote-sheet-iphone-mac.png | 02-09 | `MomentsPhoneUITests/RecentUITests/testRecentDailyPromoteOwnMomentIntoChapter` |
| iphone-recent.person-bind-menu | 人物绑定 · 头像长按菜单 | 「最近」顶部人物头像长按弹出绑定菜单（绑定给「我们俩」或小群、恋人开关自动发、解除绑定、管理人物绑定；标为「我」的头像不提供绑定菜单） | 2026-12-15 | /mnt/project-files/design/approved-mockups/iphone/screens/06-person-binding-auto-send.png | 02-10 | `MomentsPhoneUITests/RecentUITests/testRecentPeopleAvatarLongPressBindsAndUnbinds` |
