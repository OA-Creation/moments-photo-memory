# 同步出错时怎么说

maple 2026-12-05 对整体审查第 11 条说「按推荐」，定的是审查报告里的改后图：/mnt/project-files/review-2026-12-05/images/09-sharing-and-open.png 第 11 行右边一格（每个状态另截了一张，在 /mnt/project-files/design/approved-mockups/sync-trouble/）。
外观按 #330：自己会好的错是钟、不给按钮；要人去管的错是强调色三角，旁边「发送诊断…」。

图下那句「下一次自动同步成功就清掉」：成功指 iCloud 真回了话（读到共享区、存下或删掉一条、直接读到底），没有推送时 CKSyncEngine 的「取」不问服务器，不算；iCloud 忙和别的错要同一种（取或发）成功才清。提示挂着时 App 自己隔一阵再同步一次（30 秒起，越隔越久，最多 5 分钟），不用人按；退出了 iCloud 要等人登录，只剩发出时被 iCloud 拒掉的错要等下一次发出，这两种不自己试。
「原话放进诊断」：照做（12-08 问过 maple，他选「原话也放进去」）。同步出错时，诊断的同步一节在错误代码下面多一行 `last sync error message`，是 CloudKit（和联网）报错的原话；文件路径（文件夹名里可能有空格、逗号，所以从路径起一直换到这句末尾）和带斜杠的词、文件名、网址、邮箱、各种写法的电话号码、各国引号里的字（多是文件或回忆的名字）、记录的字段值、记录和区的名字（App 自己的 `moments-shared` 等固定名字留着）、凡是叫「名字」的字段、坐标、各种编号先换成 `<path>`、`<text>`、`<name>`、`<id>` 这类占位，换完再过一遍直到不再变（`DiagnosticSanitizer.errorMessages`），所以仍合发送诊断定稿那句「不含照片、回忆、名字、地点或文件路径」。本机资料库存不进的错只放代码（它的原话可能引用回忆里的字）。原话只进诊断，页面上不出现。

取消共享后一直没联网（maple 2026-12-22 对这句回「按推荐」）：移出的篇章、照片和回忆等了 1 分钟以上还没从共享里删掉，在「没联网」那行下面加一句，删掉后自己消失。
重启前就在等的算等够了。iCloud 忙、只是在排队时不说。这句只在 Mac 上有。

<!-- approved: macos/Sources/Moments/Sharing/SharingSettingsPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| sync-trouble.waiting | 设置 · 共享 · 同步：没联网 | 「同步」一节一行：钟，「没联网。改动先存在这台 Mac 上，联网后自动同步。」，没有按钮 | 2026-12-05 | /mnt/project-files/design/approved-mockups/sync-trouble/01-offline-waiting.png | 11-06 | `MomentsUITests/MomentsSharingUITests/testSyncProblemsSayWhatHappenedAndWhatComesNext` |
| sync-trouble.problem | 设置 · 共享 · 同步：这台 Mac 退出了 iCloud | 强调色三角，「这台 Mac 退出了 iCloud，同步停了。登录后回到这里会自动接上。」，右边只有「发送诊断…」 | 2026-12-05 | /mnt/project-files/design/approved-mockups/sync-trouble/02-signed-out-problem.png | 11-07 | `MomentsUITests/MomentsSharingUITests/testSyncProblemsSayWhatHappenedAndWhatComesNext` |
| sync-trouble.removal-waiting | 设置 · 共享 · 同步：没联网，移出共享的还没删掉 | 「没联网」那行下面同样样式的一行：钟，「还没从对方那边移除，连上网后会自动移除。」 | 2026-12-22 | /mnt/project-files/handoff/late-edit-lost/second/README.md | — 只在「没联网」那行下多一句，由界面测试看着 | `MomentsUITests/MomentsSharingUITests/testARemovalWaitingOfflineSaysTheOtherPersonStillHasIt` |
