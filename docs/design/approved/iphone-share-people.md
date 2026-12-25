# iPhone · 共享时选人，加入的人对上人物

maple 2026-12-25 看过样稿，三处改好后点了「可以，开始做」，又写「好，那就没问题了，可以开始做了」。
样稿和三语文字：`/mnt/project-files/design/share-per-person-2026-12-25/index.html`。
要点：每次共享都自己选人；一个链接只有一个人能用；停止共享只影响选中的那个人；字和朋友圈一样，只看得到和自己共享的人写的；照片位置给准确的。
Mac 上同样的内容从右上角「共享」弹出来（`/mnt/project-files/design/approved-mockups/share-people/16-mac-pick.png`），清单和 Mac 的界面一起加。

做的时候会取代 `iphone-settings.md` 里只有一个「对方」的共享各行，也会碰到 `leave-share.md`；改那些行的 PR 写 `Approved-list-change:`，附 maple 这次的回答。在那之前旧清单照常有效。
实际改到别的文件（设置、读篇章、留言）时，把文件加进下面这一行。

<!-- approved: macos/Sources/MomentsPhone/SharePeople/*.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| iphone-share-people.pick | 共享给谁 · 已有人加入 | 标题下是篇章名和照片数。「已经结伴的人」每人一行：小脸、名字、结伴的篇章几个；每次打开都没有勾，点了才勾上。下面「照片里还有」列出还没加入的人，右边「发链接…」；再下面「发链接给别人…」。小字写一个链接只有一个人能用。按钮写「共享给」加名字 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/01-pick.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.pick-empty | 共享给谁 · 还没有人加入 | 「照片里有」的人排在前面，每人右边「发链接…」；下面「发链接给别人…」和同一句小字；没有共享按钮 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/02-pick-empty.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.pick-dark | 共享给谁 · 深色 | 和浅色同一页、同样的内容，用 iPhone 的深色 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/03-pick-dark.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.join | 对方第一次打开链接 | 「加入某某的共享」；自己的头像和名字已经填好；一句话写明会在字旁边看到、头像只发给那个人；按钮「加入」，下面「不放头像，直接加入」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/04-join.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.matched | 加入后 · 认出来了 | 篇章页上一条提示：小脸、「某某加入了」「对上了你的人物某某」，右边「不对？」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/05-matched.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.unsure | 加入后 · 拿不准 | 「刚加入的是谁？」只问一次，写着对方的名字；最像的三个人排在前面，第一个标「最像」；还有「其他人…」和「都不是，就叫」对方的名字；按钮「就是」加名字 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/06-unsure.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.settings | 设置 › 共享 | 「结伴的人」一人一行，写结伴的篇章几个和同步状态；没用过的链接也占一行，右边「撤回」；还有「我的名字和头像」和「发链接给别人…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/07-settings.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.person | 一个人的一页 | 哪年哪月加入；「对应的人物」右边「更改…」；结伴的篇章逐个列出，每个右边「不再共享…」；「添加篇章…」；最下面红字「停止和某某共享…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/08-person.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.unshare | 对一个人取消一个篇章 | 先问一次：写明是谁、哪个篇章、会从对方的设备上消失、对方写过的字留在这里、还有谁照常看得到 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/09-unshare.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.stop | 停止和一个人共享 | 先问一次：写明几个篇章会从对方的设备上消失、对方写过的字留下、自己的照片和回忆不会删、想再共享要重新发链接 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/10-stop.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.offline | 发链接 · 没联网 | 选的人还在；写「没联网，链接还没做好。联网后再试一次。」；按钮「再试一次」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/11-offline.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.left | 对方自己退出了 | 不弹窗；设置 › 共享里那个人的一行写「已退出共享」，右边「重新发链接…」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/12-left.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.words-owner | 篇章里的字 · 共享的人看 | 看得到和自己共享的每个人写的字；字旁边的小脸是每个人给自己选的那张 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/13-words-owner.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.words-guest | 篇章里的字 · 被共享的人看 | 没有互相共享的人写的字看不到，也看不出还有别人写过 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/14-words-guest.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
| iphone-share-people.my-picture | 我的名字和头像 | 大头像和名字；「换一张…」；一句话写明和自己共享的人会在字旁边看到它；按钮「完成」 | 2026-12-25 | /mnt/project-files/design/approved-mockups/share-people/15-my-picture.png | — 页面还没做，做的 PR 补上 | — 页面还没做，做的 PR 补上 |
