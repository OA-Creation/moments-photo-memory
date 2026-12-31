# iPhone · 和朋友的篇章

maple 2026-12-29 收到全部页面的样稿，请看一遍；答了四个选择，没有提别的意见，也没有单独写一句外观可以。
四个选择：照片按拍摄时间排；以前写的字一开始都勾上；退出时「也删掉我写的字」一开始关着；名字用「和朋友的篇章」「用链接加入」「从我的篇章里带」「我写过的字」。
后来改过的页，maple 2026-12-30 看过同意。
样稿图在 `/mnt/project-files/design/approved-mockups/friend-chapters/`，`zh`、`en`、`de` 三种文字各一套；全部文字在同一处的 `texts.json`。
图里的人、照片和字都是编的。
真实 iCloud 实测以后可能要改这几行：`join-link`、`join-link-wrong`、`asked`、`asked-unknown`、`accepted`、`list-request`、`people-request`、`people-request-dark`、`people-approved`、`left-list`。
实测过了、样子没变才做；要变的，改好先给 maple 看。
截图看不出、但一样要做到的：移除别人的字，只有开始篇章的人能做；没加进去的字不会自己重发；照片点了才存；名单里少了人，不自己移除照片。
Mac 的清单在 `docs/design/approved/mac-friend-chapters.md`。
实际改到别的文件时，把文件加进下面这一行。

<!-- approved: macos/Sources/MomentsPhone/FriendChapters/*.swift macos/Sources/Moments/Sharing/FriendChaptersViews.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-friend-chapters.list-empty | 篇章页 · 还没有朋友的篇章 | 自己的篇章下面多一块「和朋友的篇章」，里面一行「用链接加入…」；小字写自己的篇章要在 Mac 上开始共享 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p01.jpg | 13-01 | `MomentsPhoneUITests/FriendChaptersUITests/testAskingWithALink` |
| iphone-friend-chapters.join-link | 用链接加入 | 一格贴链接；小字写明对方会看到名字和 Apple 账户的邮箱或电话，只用信得过的人发来的链接；按钮「申请加入」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p02.jpg | 13-07 | `MomentsPhoneUITests/FriendChaptersUITests/testAskingWithALink` |
| iphone-friend-chapters.join-link-wrong | 用链接加入 · 链接不对 | 格子下写「这不是篇章链接」和「请朋友从 Moments 里再复制一次」；按钮变淡 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p06.jpg | 13-08 | `MomentsPhoneUITests/FriendChaptersUITests/testAskingWithALink` |
| iphone-friend-chapters.asked | 申请之后 | 卡片写哪天申请的，不写「等待同意」；写明看不出有没有拒绝；「看看同意了没有」「再申请一次」「不再显示」三个都看得见 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p03.jpg | 13-04 | `MomentsPhoneUITests/FriendChaptersUITests/testAskingWithALink` |
| iphone-friend-chapters.asked-unknown | 申请 · 不知道发出去没有 | 卡片写「不知道申请发出去没有」，「看一下」和「再申请一次」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p43.jpg | 13-05 | — 只有样子，发版前看截图 |
| iphone-friend-chapters.accepted | 同意以后，再打开链接 | 写谁同意了、能做什么、里面的人看得到什么、照片不会自己进「时刻」；按钮「加入」，下面「以后再说」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p04.jpg | 13-09 | `MomentsPhoneUITests/FriendChaptersUITests/testALinkFromOutsideAsksBeforeGoingIn` |
| iphone-friend-chapters.list | 篇章页 · 有朋友的篇章 | 「和朋友的篇章」下一张卡片：封面、名字、照片数、人数和小脸；下面一行「用链接加入…」 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p05.jpg | 13-10 | `MomentsPhoneUITests/FriendChaptersUITests/testALinkFromOutsideAsksBeforeGoingIn` |
| iphone-friend-chapters.list-request | 篇章页 · 有人想加入 | 同一张卡片上多一个标记「有人想加入」 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p07.jpg | 13-03 | — 只有样子，发版前看截图 |
| iphone-friend-chapters.people-request | 篇章里的人 · 有人想加入 | 想加入的人排最上面，有名字和邮箱或电话，「不同意」「同意」并排；一句提醒先确认认识；下面是已经在里面的人 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p08.jpg | 13-33 | `MomentsPhoneUITests/FriendPeopleUITests/testLettingSomebodyIn` |
| iphone-friend-chapters.people-approved | 篇章里的人 · 同意了还没进来 | 「已经同意的人」单独一块，写还没进来、请对方再打开一次链接 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p42.jpg | 13-36 | `MomentsPhoneUITests/FriendPeopleUITests/testNothingIsSaidThatIsNotKnown` |
| iphone-friend-chapters.read | 打开篇章 | 封面写日期范围、天数、照片数和谁开始的；「写几句…」「加照片…」「从我的篇章里带…」三个按钮都看得见；照片按拍摄的日子排，日期是标题，右边写几张 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p09.jpg | 13-11 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter`、`MomentsPhoneUITests/FriendWritingUITests/testWritingAboutTheChapter` |
| iphone-friend-chapters.talk | 照片和大家写的字 | 照片下一行小字：几点拍的、谁加的；再下面是大家写的字，有小脸和名字，自己的字右边有铅笔；最后「写几句…」。不同人拍的按时间排在一起 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p10.jpg | 13-12 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter`、`MomentsPhoneUITests/FriendWritingUITests/testWritingUnderAPhotoThenChangingAndDeleting` |
| iphone-friend-chapters.no-date | 没有日期的照片 | 篇章最后一块，标题「没有日期」和张数；照片下只写谁加的 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p48.jpg | 13-13 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter` |
| iphone-friend-chapters.not-all | 没读完 | 最上面写「没有读完，这里可能不全」和「再试一次」；读不到的照片写「这张照片现在读不到」，不写成已移除 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p11.jpg | 13-15 | `MomentsPhoneUITests/FriendChaptersUITests/testNotEverythingWasRead` |
| iphone-friend-chapters.offline | 没联网 | 最上面写没联网、这是几点看到的样子、联网后自己再点一下加进去 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p36.jpg | 13-16 | `MomentsPhoneUITests/FriendChaptersUITests/testOffline` |
| iphone-friend-chapters.pick-photos | 选照片 | 苹果的选照片页面，右上角写要加几张 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p12.jpg | — 苹果自己的页面，巡检用假照片代替 | `MomentsPhoneUITests/FriendAddUITests/testTheSystemPickerHandsOverPhotos` |
| iphone-friend-chapters.add-photos | 加照片前 | 选中的照片；写每个人看得到也能存、副本带拍摄日期和时间但不带地点、拍摄于哪几天、几张没有日期会排在最后、多大、占谁的 iCloud 空间；按钮「加进篇章」。加好以后带到新加的第一张 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p13.jpg | 13-28 | `MomentsPhoneUITests/FriendAddUITests/testAddingPhotos` |
| iphone-friend-chapters.add-preparing | 加照片 · 正在准备 | 进度条；写第几张正在下载、还没有加进篇章；「取消」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p14.jpg | 13-29 | `MomentsPhoneUITests/FriendAddUITests/testCancellingWhileGettingReady` |
| iphone-friend-chapters.add-full | 加照片 · iCloud 满了 | 写谁的 iCloud 空间满了、要等对方腾出空间；照片还选着；「再试一次」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p35.jpg | 13-30 | `MomentsPhoneUITests/FriendAddUITests/testAFullICloudKeepsThePhotosSelected` |
| iphone-friend-chapters.bring-choose | 从我的篇章里带 · 选篇章 | 每个自己的篇章一行，最像的写几张看起来一样；小字写比对只在这台设备上做 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p15.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.bring-none | 从我的篇章里带 · 没有可以带的字 | 写没有可以带的字，可以换一个篇章或直接写；按钮「换一个篇章」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p45.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.bring | 从我的篇章里带 · 看一遍 | 分「写在这些照片下面的」和「只有你有的照片」；每段字写全，有勾和「换一张照片…」；只有自己有的照片写哪天几点拍的；写副本带日期和时间、不带地点；按钮写几张照片几段字 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p16.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.bring-photo | 从我的篇章里带 · 换一张照片 | 上面是那段字，下面是篇章里的照片，选一张；也能「不放在照片下面，写在篇章开头」；按钮「就是这张」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p17.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.my-words-question | 这里的字都是你写的吗 | 换过 iCloud 账户时带字之前问一次，写明为什么问；「不全是」「都是我写的」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p37.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.write | 写几句 | 写字的格子；小字写每个人看得到、照片移除后字也留着；按钮「加进篇章」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p18.jpg | 13-19 | `MomentsPhoneUITests/FriendWritingUITests/testWritingAboutTheChapter`、`MomentsPhoneUITests/FriendWritingUITests/testADraftSurvivesClosingAndQuitting`、`MomentsPhoneUITests/FriendWritingUITests/testLargestText` |
| iphone-friend-chapters.edit | 改自己的字 | 同一个格子，下面红字「删除这段字…」；按钮「完成」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p19.jpg | 13-20 | `MomentsPhoneUITests/FriendWritingUITests/testWritingUnderAPhotoThenChangingAndDeleting` |
| iphone-friend-chapters.delete-words | 删自己的字前 | 问一次，写明篇章里的人看不到了、「我写过的字」里留着一份 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p38.jpg | 13-21 | `MomentsPhoneUITests/FriendWritingUITests/testWritingUnderAPhotoThenChangingAndDeleting` |
| iphone-friend-chapters.photo-removed | 照片已移除 | 照片的位置写「照片已移除」，留在那一天原来的地方；下面的字都在 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p20.jpg | 13-14 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter` |
| iphone-friend-chapters.remove-photo | 移除照片前 | 问一次，写明字会留着、别人已经存下的收不回来 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p21.jpg | 13-27 | `MomentsPhoneUITests/FriendWritingUITests/testTakingOutMyPhoto` |
| iphone-friend-chapters.remove-words | 开始的人移除别人的字 | 长按那段字，菜单里红字「把这段字从篇章里移除…」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p22.jpg | 13-41 | `MomentsPhoneUITests/FriendPeopleUITests/testTakingOutSomebodyElsesWords` |
| iphone-friend-chapters.remove-words-ask | 移除别人的字前 | 问一次，写明写的人自己那份还在 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p39.jpg | 13-42 | `MomentsPhoneUITests/FriendPeopleUITests/testTakingOutSomebodyElsesWords` |
| iphone-friend-chapters.two-versions | 同一段字在别处改过 | 篇章里的和自己刚写的上下并排，自己选用哪个 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p23.jpg | 13-24 | `MomentsPhoneUITests/FriendWritingUITests/testWordsChangedElsewhere` |
| iphone-friend-chapters.photo-gone-writing | 写的时候照片被移除 | 写明照片被移除了、自己的字留在这里 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p44.jpg | 13-25 | `MomentsPhoneUITests/FriendWritingUITests/testAPhotoThatGoesMeanwhile` |
| iphone-friend-chapters.words-unknown | 不知道字有没有加进去 | 字下面一行小字「不知道有没有加进去」和「看一下」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p33.jpg | 13-22 | `MomentsPhoneUITests/FriendWritingUITests/testWordsWithoutAnAnswer` |
| iphone-friend-chapters.words-failed | 字没有加进去 | 字下面写没有加进去、字还在这里，和「再试一次」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p34.jpg | 13-23 | `MomentsPhoneUITests/FriendWritingUITests/testWordsThatWereNotAdded` |
| iphone-friend-chapters.my-words | 我写过的字 | 没弄清楚的和没写完的在最上面，下面是加进篇章的；小字写只有自己看得到、只有这台设备上写的、删掉 Moments 就没有了；「存成文字…」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p24.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.photo | 看一张照片 | 照片下「写几句」「存到「照片」App」，再下面是大家的字 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p30.jpg | 13-18 | `MomentsPhoneUITests/FriendChaptersUITests/testOpeningAPhoto`、`MomentsPhoneUITests/FriendWritingUITests/testTakingOutMyPhoto` |
| iphone-friend-chapters.saved | 存好了 | 写已存到「照片」App，这份归自己，篇章里移除它也还在 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p31.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.saved-unknown | 不确定存好了没有 | 写先去「照片」App 里看看，再决定要不要重存 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p32.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-friend-chapters.people-guest | 篇章里的人 · 朋友看 | 每人一行，写加了几张；「我写过的字」；最下面红字「退出这个篇章…」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p25.jpg | 13-43 | `MomentsPhoneUITests/FriendLeaveUITests/testLeaving` |
| iphone-friend-chapters.leave | 退出前 | 问一次，写明自己加的照片会移除、字会留下、以后不能再改；「也删掉我写的字」一开始关着 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p26.jpg | 13-44 | `MomentsPhoneUITests/FriendLeaveUITests/testLeaving` |
| iphone-friend-chapters.leave-unknown | 退出没有完成 | 写照片已移除、还不确定退出了没有，和「看一下」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p41.jpg | 13-45 | `MomentsPhoneUITests/FriendLeaveUITests/testAWayOutWithoutAnAnswer` |
| iphone-friend-chapters.people-owner | 篇章里的人 · 开始的人看 | 每人右边「移出…」；「发链接给别人…」；「停止共享」下面写要在 Mac 上做 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p27.jpg | 13-34 | `MomentsPhoneUITests/FriendPeopleUITests/testPuttingSomebodyOut` |
| iphone-friend-chapters.left-list | 名单里少了一个人 | 最上面写名单里没有谁了，问要不要移除那个人加的照片；「移除照片」「先留着」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p28.jpg | 13-38 | `MomentsPhoneUITests/FriendPeopleUITests/testSomebodyWhoIsNoLongerOnTheList` |
| iphone-friend-chapters.remove-unfinished | 移出后照片没清完 | 写人已经移出、还剩几张，和「接着移除」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p40.jpg | 13-39 | `MomentsPhoneUITests/FriendPeopleUITests/testARemovalThatIsNotFinished` |
| iphone-friend-chapters.still-here | 点了移除，对方还在 | 写那个人还在篇章里、照片没有动 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p47.jpg | 13-40 | `MomentsPhoneUITests/FriendPeopleUITests/testSomebodyWhoIsNoLongerOnTheList` |
| iphone-friend-chapters.came-back | 回来的人 | 问以前加的照片还留不留；「移除」「留着」；字不动 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p46.jpg | 13-46 | `MomentsPhoneUITests/FriendLeaveUITests/testPhotosFromBefore` |
| iphone-friend-chapters.closed | 篇章打不开了 | 写共享可能停止了或自己不在里面了、写过的字还在；「看我写过的字」「好」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/p29.jpg | 13-17 | `MomentsPhoneUITests/FriendChaptersUITests/testAChapterThatClosed` |
| iphone-friend-chapters.read-dark | 打开篇章 · 深色 | 和浅色同样的内容 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/d1.jpg | 13-11 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter` |
| iphone-friend-chapters.photo-removed-dark | 照片已移除 · 深色 | 和浅色同样的内容 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/d2.jpg | 13-14 | `MomentsPhoneUITests/FriendChaptersUITests/testReadingAChapter` |
| iphone-friend-chapters.people-request-dark | 有人想加入 · 深色 | 和浅色同样的内容 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/d3.jpg | 13-33 | `MomentsPhoneUITests/FriendPeopleUITests/testLettingSomebodyIn` |
| iphone-friend-chapters.bring-dark | 从我的篇章里带 · 深色 | 和浅色同样的内容 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/d4.jpg | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
