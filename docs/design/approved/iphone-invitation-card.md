# iPhone · 邀请卡片

maple 2026-12-25 看过样稿，在决定卡上选了「信纸」：「一、信纸」（https://claude.ai/code/project/chan_012rzeJjXKwq9qxU6pf1fJuK?thread=cmsg_012rzeJjXKwq9qxU6pf1fJuKAX4xNsHxkWjPY6zasBdCjv，决定卡 cmsg_012rzeJjXKwq9qxU6pf1fJuK2DiXFwFhZEFR4FvigNNrRU）。
样稿和三语文字：`/mnt/project-files/design/invite-card/index.html`。

<!-- approved: macos/Sources/Moments/Sharing/InvitationCard.swift macos/Sources/MomentsPhone/Settings/PhoneInvitationCardPage.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-invitation-card.card | 发出去的卡片 | 白色信纸：左上砖红线条纸飞机，右上小字 MOMENTS，中间衬线大字「一起写我们的回忆」；一条细线，下面左边二维码，右边三步「先装好 Moments。」「存下这张图，在「照片」里按住二维码打开。」「第一个打开的人加入，之后别人就不能用了。」；没有照片、篇章名和名字；深色里也一样 | 2026-12-25 | /mnt/project-files/design/invite-card/01-letter.png | 08-10 | `MomentsTests/InvitationCardTests/testTheCodeInTheFinishedPictureIsExactlyTheLink` |
| iphone-invitation-card.send | 设置 › 共享 · 点「邀请对方…」以后 | 「邀请对方」：先看到整张卡片；两句小字：「卡片上没有照片、篇章名和你的名字。只发给对方一个人：第一个打开的人就会加入。」「对方要在 Mac 上打开的话，把链接也发过去。」「发卡片…」，下面「发链接…」；发完还停在这页 | 2026-12-25 | /mnt/project-files/design/invite-card/05-letter-send.png | 08-10 | `MomentsPhoneTests/PhoneSharingManageTests/testInvitationGuardAgainstConcurrentTapsLivesOnStatusAndKeepsThePayload` |
| iphone-invitation-card.send-dark | 同一页 · 深色 | 页面用 iPhone 的深色，卡片不变 | 2026-12-25 | /mnt/project-files/design/invite-card/06-letter-send-dark.png | 08-10 | `MomentsPhoneTests/PhoneSharingManageTests/testInvitationCardIsTheSameInDarkMode` |
