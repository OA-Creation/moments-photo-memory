# App 图标和第一次打开时的纸飞机

maple 2026-12-03 在线程「设计 App 图标」里定：浅色 A 象牙白、深色 C，开玻璃和一点阴影（23:32），欢迎页只要约 1 秒的安静出场（20:14）。做进 #279。

<!-- approved: macos/Sources/Moments/AppIcon.icon/* macos/Sources/Moments/Design/PaperPlaneMark.swift macos/Sources/Moments/Design/PaperPlaneArtwork.swift macos/Sources/Moments/Assets.xcassets/PaperPlane.imageset/* macos/Sources/Moments/Assets.xcassets/PaperPlaneNight.imageset/* macos/MomentsCore/Sources/MomentsCore/Media/PaperPlaneIntro.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| app-icon.light | App 图标 · 浅色（默认） | 象牙白底（#F2ECE3），一只纸飞机拖着一条打了一个圈的虚线轨迹；纸飞机有玻璃质感和一点阴影 | 2026-12-03 | /mnt/project-files/deliver/icon-2026-12-04/Moments图标-浅色.png | — 巡检拍的是窗口，拍不到程序坞里的图标 | `MomentsTests/AppIconTests/testTheSystemDrawsThePaperPlane` |
| app-icon.dark | App 图标 · 深色 | 深色底（#272220），同一只纸飞机和虚线轨迹 | 2026-12-03 | /mnt/project-files/deliver/icon-2026-12-04/Moments图标-深色.png | — 巡检拍不到程序坞里的图标 | — 系统只在「图标样式：深色」时画深色图标，测试画不出来；发版前人看 |
| app-icon.welcome | 第一次打开 · 纸飞机出场 | 约 1 秒：虚线轨迹朝纸飞机写出来，纸飞机滑行一小段到位停住，不弹跳、不绕圈；之后就是静止的图标；打开「减弱动态」时直接是静止的 | 2026-12-03 | /mnt/project-files/deliver/icon-2026-12-04/Moments欢迎页动画.gif | — 巡检不走第一次打开 | — 动画只能人看；时间写在 MomentsCore 的 PaperPlaneIntro，单元测试钉住 |
