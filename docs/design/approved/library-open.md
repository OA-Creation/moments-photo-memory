# 资料库打不开

maple 2026-12-05 在整体审查第 12 条上回「按推荐」：资料库打不开时，分情况说明原因，并给「从备份恢复…」；没有资料库时，设置里也要有「备份」一节；共享一节说「资料库没打开」；升级前备份只在「旧资料 → 新版本」时做。样稿是审查报告第 9–12 条改后图第 12 行的右边一格。另外几样写在那一格下面的那段话里。

<!-- approved: macos/Sources/Moments/Backup/LibraryOpenViews.swift macos/Sources/Moments/Backup/BackupViews.swift macos/Sources/Moments/Settings/SettingsView.swift macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

2026-12-12 maple 拍板：设置窗口顶部的标签条改为系统原生组件（SwiftUI `Settings` + `TabView` 的工具栏标签，图标加文字），不再自绘；四个标签的内容和上表各行不变，只有标签条的样子随系统。

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| library-open.newer | 打开 App · 资料库是新版本的 Moments 建的 | 资料库图标；标题「这份回忆是新版本的 Moments 建的」；下面一句「请装回新版本再打开。你的照片和回忆都在，没有改动。」；两个按钮「从备份恢复…」（强调色）和「在访达中显示」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png | 13-01 | `MomentsUITests/MomentsLibraryUnopenedUITests/testALibraryANewerVersionMadeSaysSoAndOffersABackup` |
| library-open.settings | 设置 · 资料库没打开 | 有「备份」一节，「从备份恢复…」按得了；共享一节写「资料库没打开」，不再说这个副本没有 iCloud 签名 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png | 13-03 | `MomentsUITests/MomentsLibraryUnopenedUITests/testSettingsWithoutALibraryKeepBackupAndSayWhySharingIsOff` |
