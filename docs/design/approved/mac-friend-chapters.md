# Mac · 和朋友的篇章

maple 2026-12-29 收到全部页面的样稿，请看一遍；答了四个选择，没有提别的意见，也没有单独写一句外观可以。
四个选择：照片按拍摄时间排；以前写的字一开始都勾上；退出时「也删掉我写的字」一开始关着；名字用「和朋友的篇章」「用链接加入」「从我的篇章里带」「我写过的字」。
后来改过的页，maple 2026-12-30 看过同意。
样稿图名字以 28、29、33 开头的，是 maple 2026-12-31 对后来补画的 20 处一起答的「都按推荐」（总协调的聊天，cmsg_015tdHUkRYFe7z8So3mFxjbr7p27PArjWtamkKdVPQTSbq）。
样稿图在 `/mnt/project-files/design/approved-mockups/friend-chapters/`，`zh`、`en`、`de` 三种文字各一套；全部文字在同一处的 `texts.json`。
图里的人、照片和字都是编的。
真实 iCloud 实测以后可能要改这几行：`join-link`、`join-link-wrong`、`asked`、`asked-unknown`、`accepted`、`list-request`、`people-request`、`people-request-dark`、`left-list`。
实测过了、样子没变才做；要变的，改好先给 maple 看。
截图看不出、但一样要做到的：移除别人的字，只有开始篇章的人能做；没加进去的字不会自己重发；照片点了才存；名单里少了人，不自己移除照片。
实际改到别的文件时，把文件加进下面这一行。

<!-- approved: macos/Sources/Moments/FriendChapters/*.swift macos/Sources/Moments/Sharing/FriendChaptersViews.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-friend-chapters.entry | 自己的篇章 · 入口 | 右上角「共享」旁边多一个「和朋友共享…」，不藏进菜单 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m01.jpg | 21-07 | `MomentsUITests/MomentsFriendChaptersUITests/testWithoutTheSwitchAChapterHasNoFriendsButton`、`MomentsUITests/MomentsFriendChaptersUITests/testStartingAChapter` |
| mac-friend-chapters.pick | 和朋友共享 · 挑照片和字 | 每张照片和每段字都有勾，字写全；一开始都勾上；「看看哪些没带进来…」；写几张照片几段字 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m02.jpg | 21-08 | `MomentsUITests/MomentsFriendChaptersUITests/testStartingAChapter` |
| mac-friend-chapters.not-included | 没带进来的 | 逐条写没带进来的东西和原因：对方的、封起来的字、视频 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m03.jpg | 21-09 | `MomentsUITests/MomentsFriendChaptersUITests/testWhatStaysOutIsNamed` |
| mac-friend-chapters.name | 朋友会看到什么 | 给朋友看的名字；几张照片几段字、副本带拍摄日期和时间但不带地点；占多少 iCloud 空间；谁看得到；自己的篇章不变；按钮「做成共享的篇章」 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m04.jpg | 21-10 | `MomentsUITests/MomentsFriendChaptersUITests/testStartingAChapter` |
| mac-friend-chapters.my-words-question | 这里的字都是你写的吗 | 和 iPhone 同一个问题 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m16.jpg | 21-12 | `MomentsUITests/MomentsFriendChaptersUITests/testWhoseWordsIsAskedFirst` |
| mac-friend-chapters.preparing | 正在准备照片 | 进度条，写第几张、还没有加进篇章；「取消」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m05.jpg | 21-13 | `MomentsUITests/MomentsFriendChaptersUITests/testCancellingWhilePreparingGoesBack` |
| mac-friend-chapters.ready | 篇章做好了 | 写要先申请、同意了才进来；链接；「以后再发」「复制链接」「发送…」；后面的篇章按日子排 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m06.jpg | 21-11 | `MomentsUITests/MomentsFriendChaptersUITests/testStartingAChapter` |
| mac-friend-chapters.join | 用链接加入 | 贴链接的格子和同一段小字；「取消」「申请加入」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m07.jpg | 21-02 | `MomentsUITests/MomentsFriendChaptersUITests/testAskingWithALink` |
| mac-friend-chapters.people-request | 有人想加入 | 从右上角弹出，内容和 iPhone 一样，最下面「停止共享…」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m08.jpg | 21-29 | `MomentsUITests/MomentsFriendPeopleUITests/testLettingSomebodyIn` |
| mac-friend-chapters.read | 打开篇章 | 日期是标题，照片排成格子，每张下写几点拍的、谁加的，再下面是字 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m09.jpg | 21-15 | `MomentsUITests/MomentsFriendChaptersUITests/testReadingAChapter`、`MomentsUITests/MomentsFriendWritingUITests/testWritingAboutTheChapter`、`MomentsUITests/MomentsFriendWritingUITests/testChangingAndDeletingMyWords` |
| mac-friend-chapters.add-photos | 加照片前 | 和 iPhone 同样的说明，多大写在左下角；「取消」「加进篇章」 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m10.jpg | 21-25 | `MomentsUITests/MomentsFriendAddUITests/testAddingPhotos` |
| mac-friend-chapters.bring | 从我的篇章里带 | 和 iPhone 同样的两块，一页看完 | 2026-12-30 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m11.jpg | 21-37 | `MomentsUITests/MomentsFriendBringUITests/testBringingWordsAndPhotos` |
| mac-friend-chapters.photo | 看一张照片 | 照片在左，字、写字的格子、「存到「照片」App」「移除…」都在右边 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m12.jpg | 21-23 | `MomentsUITests/MomentsFriendChaptersUITests/testOpeningAPhoto`、`MomentsUITests/MomentsFriendWritingUITests/testWritingBesideAPhoto`、`MomentsUITests/MomentsFriendWritingUITests/testTakingOutMyPhoto` |
| mac-friend-chapters.my-words | 我写过的字 | 和 iPhone 同样的内容；「存成文字…」「完成」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m13.jpg | 21-35 | `MomentsUITests/MomentsFriendMyWordsUITests/testCheckingAndGoingOn`、`MomentsUITests/MomentsFriendMyWordsUITests/testLettingGo`、`MomentsUITests/MomentsFriendMyWordsUITests/testSavingAsText` |
| mac-friend-chapters.remove-person | 移出一个人前 | 问一次，写明那个人加的照片会移除、字会留下、已经存下的收不回来 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m14.jpg | 21-30 | `MomentsUITests/MomentsFriendPeopleUITests/testPuttingSomebodyOut` |
| mac-friend-chapters.stop | 停止共享前 | 问一次，写明共享的篇章永久删掉、几张照片和所有人的字都没有、先存想留的、自己的篇章不变 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m15.jpg | 21-32 | `MomentsUITests/MomentsFriendEndUITests/testStopping` |
| mac-friend-chapters.stop-unknown | 停止没有完成 | 写不确定停了没有、朋友可能还看得到，和「看一下」 | 2026-12-29 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/m17.jpg | 21-33 | `MomentsUITests/MomentsFriendEndUITests/testAStopWithoutAnAnswer` |
| mac-friend-chapters.join-older | macOS 15 | 「和朋友的篇章」里写用链接加入要 macOS 26，也可以在 iPhone 上加入 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/28-m4.jpg | 21-39 | `MomentsUITests/MomentsFriendChaptersUITests/testAnOlderMacSaysWhereToJoin` |
| mac-friend-chapters.accepted | 同意以后，再打开链接 | 标题「加入这个篇章？」，内容和 iPhone 一样 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/28-m10.jpg | 21-06 | `MomentsUITests/MomentsFriendChaptersUITests/testALinkFromOutsideAsksBeforeGoingIn` |
| mac-friend-chapters.my-words-restored | 这些字都是你写的吗 · 从备份恢复以后 | 问一次，写明备份看不出每段字是谁写的；两个按钮不变 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m1.jpg | 21-40 | `MomentsUITests/MomentsFriendChaptersUITests/testWhoseWordsIsAskedAfterARestoreToo` |
| mac-friend-chapters.rounds | 朋友会看到什么 · 一次加不完 | 写先加几张照片几段字；写一次最多 60 张、剩下几张以后再点一下 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m2.jpg | 21-41 | `MomentsUITests/MomentsFriendChaptersUITests/testMorePhotosWaitForAnotherClick` |
| mac-friend-chapters.rounds-ready | 篇章做好了 · 还有照片没加 | 一张卡片写还有几张没加，可以现在加也可以先发链接；「接着加…」 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m2b.jpg | 21-42 | `MomentsUITests/MomentsFriendChaptersUITests/testMorePhotosWaitForAnotherClick` |
| mac-friend-chapters.interrupted | 没做完的新篇章 | 两张卡片：里面还是空的写移除它不影响自己的篇章；不知道加进去没有的写看一下就知道、不会重新加一遍 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m3.jpg | 21-45 | `MomentsUITests/MomentsFriendChaptersUITests/testStartsThatWereCutOffSayWhatIsThere` |
| mac-friend-chapters.own-full | 没有做成 · 自己的 iCloud 满了 | 写大约要多少空间、在系统设置里腾出来、选的都还在；左下角写还没有加进篇章 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m4.jpg | 21-43 | `MomentsUITests/MomentsFriendChaptersUITests/testAFullICloudSaysWhatToDo` |
| mac-friend-chapters.not-loaded | 有照片加载不了 | 写几张现在加载不了，这次先不加，下面的字一起等 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m5.jpg | 21-44 | `MomentsUITests/MomentsFriendChaptersUITests/testAPhotoThatCannotBeLoadedIsCounted` |
| mac-friend-chapters.not-included-kinds | 没带进来的 · 分开写 | 对方的照片、只给自己看的字、还没同步好的字各一行，各有原因 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/29-m6.jpg | 21-09 | `MomentsUITests/MomentsFriendChaptersUITests/testWhatStaysOutIsNamed` |
| mac-friend-chapters.write | 写几句 | 一个弹出的框：格子、谁看得到的小字、「关闭」「加进篇章」；⌘↩ 也能加 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/33-m5.jpg | 21-19 | `MomentsUITests/MomentsFriendWritingUITests/testWritingAboutTheChapter` |
| mac-friend-chapters.edit | 改自己的字 | 同一个框，下面一行红字「删除这段字…」；「关闭」「完成」 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/33-m6.jpg | 21-20 | `MomentsUITests/MomentsFriendWritingUITests/testWordsChangedElsewhere` |
| mac-friend-chapters.write-full | 写几句 · 开始的人 iCloud 满了 | 和 iPhone 同一块带感叹号的说明 | 2026-12-31 | /mnt/project-files/design/approved-mockups/friend-chapters/zh/33-p2.jpg | 21-46 | `MomentsUITests/MomentsFriendWritingUITests/testWordsThatNeedAnotherPlaceOrMoreRoom` |
