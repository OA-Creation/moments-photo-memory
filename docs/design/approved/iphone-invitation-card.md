# iPhone · 邀请卡片

maple 2026-12-28 看过设计页（<https://claude.ai/artifact/Pirs6HKvBTmXVvxRmPNPAR>），说：「可以，就这么设计吧。让用户分享的时候能自己选一个，默认用第一个。」（cmsg_015tdHUkRYFe7z8So3mFxjbr8w3dPdkCJBQgmssnG4gqXg）
取代 2026-12-25 定的「信纸」。
选卡片的页面和德语文字，他同一天在决定卡上选了「就按图里这样」（cmsg_012rzeJjXKwq9qxU6pf1fJuK9YPzPi7TnFjc8dwCrdiMUq）；德语六张见 /mnt/project-files/design/share-cards/german.png。

给微信用的新文字和带网页的二维码，他 2026-12-28 16:28 看过图说「可以」（cmsg_015tdHUkRYFe7z8So3mFxjbrPEVPyoCyetjpMpBUFiGDUP）；网页的地址他 2026-12-29 定了用免费的（cmsg_015tdHUkRYFe7z8So3mFxjbrGdpiUP6b6XP7k3HxcYNZBT）。打开以后，六张的小字都以 iphone-invitation-card.page 那一行为准。

<!-- approved: macos/Sources/Moments/Sharing/InvitationCard.swift macos/Sources/Moments/Sharing/InvitationCardView.swift macos/Sources/MomentsPhone/Settings/PhoneInvitationCardPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-invitation-card.cat | 发出去的卡片 · 1 纸箱里的猫（默认） | 浅蓝底，橘猫趴在纸箱里，二维码微斜贴在箱子上；「有空来逛逛」「照片都在这儿，看看就好。」；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/01-cat.png | 08-10 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.receipt | 发出去的卡片 · 2 小票 | 深绿底，锯齿边小票；「随便看看」「MOMENTS 照片小卖部」，没对上焦的猫 × 1、同一顿晚饭 × 6、路边的云 × 3，合计 不要钱；二维码在下面；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/02-receipt.png | 08-11 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.photos | 发出去的卡片 · 3 散落的照片 | 粉底，三张画出来的小照片（海边、盆栽、煎蛋）；左下「最近拍的，都在这儿」，右下二维码；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/03-photos.png | — 巡检只截默认的和换过的一张，六张都由单元测试画出来 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.door | 发出去的卡片 · 4 门没锁 | 深紫底，开着的门透出黄光，门口一只猫；「门没锁」「进来看看照片。」，二维码在光里；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/04-door.png | — 巡检只截默认的和换过的一张，六张都由单元测试画出来 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.hey | 发出去的卡片 · 5 只说一声嘿 | 砖红底，占满上半张的「嘿」；「照片放这儿了。」，左下二维码；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/05-hey.png | — 巡检只截默认的和换过的一张，六张都由单元测试画出来 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.fridge | 发出去的卡片 · 6 冰箱门 | 浅绿冰箱门，黄便条上手写「给你贴了几张」「路过的时候看一眼。」，两张画出来的小照片，右边白纸上是二维码；小字「存到「照片」，按住二维码打开。要先装 Moments。」；没有用户的照片、篇章名和名字；深色里也一样 | 2026-12-28 | /mnt/project-files/design/share-cards/cards/06-fridge.png | — 巡检只截默认的和换过的一张，六张都由单元测试画出来 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.send | 设置 › 共享 · 点「邀请对方…」以后 | 「邀请对方」：先看到整张卡片，大卡片下面一排六张小图，左右滑，点一下就换，选中的外面有强调色圈；每次打开都先选好第一张「纸箱里的猫」，换卡片不换链接；两句小字：「卡片上没有你的照片、篇章名和你的名字。只发给对方一个人：第一个打开的人就会加入。」「对方要在 Mac 上打开的话，把链接也发过去。」「发卡片…」，下面「发链接…」；发完还停在这页 | 2026-12-28 | /mnt/project-files/design/share-cards/pick-iphone.png | 08-10 | — 页面的样子靠巡检站 08-10、08-11 的截图人工比对 |
| iphone-invitation-card.send-dark | 同一页 · 深色 | 页面用 iPhone 的深色，卡片不变 | 2026-12-25 | /mnt/project-files/design/invite-card/06-letter-send-dark.png | 08-10 | `MomentsPhoneTests/PhoneSharingManageTests/testInvitationCardIsTheSameInDarkMode` |
| iphone-invitation-card.page | 发出去的卡片 · 六张都一样 · 网页打开以后 | 画和标题不变，小字换成 15 号的「按住二维码，就能看照片。」（散落的照片、门没锁、嘿、冰箱门上分两行）；深棕色二维码里是网页地址和邀请 | 2026-12-28 | /mnt/project-files/design/share-cards/wechat/in-chat.png | 08-10 | `MomentsTests/InvitationCardTests/testTheCodeOfAPageCardSurvivesAChatApp` |
