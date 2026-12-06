# 篇章动画（Mac）

<!-- approved: macos/Sources/Moments/Film/*.swift -->

maple 2026-12-06 01:29 在项目聊天说「没有意见，就是这样」，定的是 `/mnt/project-files/design/chapter-film-2026-12-06/` 六张（01:28 改过的版本）。第四张播放页上的「改一改」「换画风」按钮，和「改一改」面板（2026-12-05 的 `/mnt/project-files/design/chapter-film-2026-12-05/v4-ui/07-改一改.png`，交接单写明他看过）在最后两行。

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| chapter-film.progress-writing | 篇章页 · 写剧本中 | 顶上一条「Claude 在写「篇章名」的剧本」，下面画风和「写好会通知你们，窗口可以关掉」；右边五步「准备中—写剧本—看剧本—画镜头—合成」，写剧本点亮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/01-进度多了看剧本.png | 09c-05 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.progress-review | 篇章页 · 剧本写好了 | 「「篇章名」的剧本写好了」，下面秒数、镜头数和「先看一眼，改好再画」；看剧本点亮；右边「看剧本」按钮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/01-进度多了看剧本.png | 09c-06 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.progress-drawing | 篇章页 · 画镜头中 | 「正在把「篇章名」做成动画」，下面是中转站报回来的那一步（如在画第几个镜头）和「做好会通知你们」；画镜头点亮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/01-进度多了看剧本.png | — 巡检的假中转站一下就画完，截不到这一步 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.progress-failed | 篇章页 · 没做成 | 「这次没做成」，下面「剧本还在，再点一次就从「画镜头」接着做」；「不做了」「再试」两个按钮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/01-进度多了看剧本.png | — 巡检不放失败的假中转站 | `MomentsUITests/MomentsFilmUITests/testAFailedRunOffersToTryAgain` |
| chapter-film.script | 看剧本面板 | 标题「篇章名 · 剧本」，下面画风、秒数、镜头数；按开场、每一天、结尾分组，组头写镜头数和秒数；每个镜头：拖动的点、编号、用到的照片小图、画什么、字幕（点一下就改，标「改过」或「原话」）、几秒、×；底下一句话输入框和「重写剧本」；最底「画镜头和合成大约 20 到 40 分钟，做好会通知你们两个」、「关掉，等会儿再看」「就这样画」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/02-看剧本.png | 09c-07 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.ask-notification | 对方发起 · 你 Mac 上的系统通知 | 「对方名字想把「篇章名」做成动画」，下面画风；按钮「确认」「取消」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/03-对象发起时你Mac上的确认.png | — 系统通知截不到 | — 测试里不发系统通知 |
| chapter-film.ask-banner | 对方发起 · 你的篇章页顶上 | 同一句话，下面「画风：… · 用你的 Claude 额度」；「取消」「确认」两个按钮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/03-对象发起时你Mac上的确认.png | 09d-01 | `MomentsUITests/MomentsFilmUITests/testTheOwnerConfirmsThePartnersFilmOnItsChapter` |
| chapter-film.save-video | 播放页 · 存成视频… | 只出横屏 16:9；点「存成视频…」弹系统分享（隔空投送、信息等），最后一项「存到文件夹…」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/04-存成视频只出横屏.png | 09c-09 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.settings-owner | 设置 · 做动画（你的 Mac，连上了） | 和「整理回忆」分开一节；中转站地址；状态只写「已连上」，没有次数；对方的 Mac 和「移除…」；「邀请对方…」；这台 Mac 和「断开…」；底下一段说明发什么、不发什么 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/05-做动画设置.png | 09b-01 | `MomentsUITests/MomentsFilmUITests/testTheOwnerInvitesRemovesAndDisconnectsInSettings` |
| chapter-film.settings-not-connected | 设置 · 做动画（还没连上） | 只有「还没连上」和「导入邀请…」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/05-做动画设置.png | — 巡检的 Mac 都是连上的 | `MomentsUITests/MomentsFilmUITests/testTheOwnerInvitesRemovesAndDisconnectsInSettings` |
| chapter-film.settings-paused | 设置 · 中转站停住了（只有你的 Mac） | 状态写停住的原因（如「已暂停：短时间里被叫醒太多次」）和「继续」按钮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/05-做动画设置.png | 09d-02 | `MomentsUITests/MomentsFilmUITests/testThePausedRelayIsResumedFromTheOwnersSettings` |
| chapter-film.settings-partner | 设置 · 做动画（对方的 Mac） | 状态只写「已连上」；没有「邀请对方…」和「移除…」；有「断开…」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/05-做动画设置.png | — 巡检只开你的 Mac | `MomentsUITests/MomentsFilmUITests/testThePartnersMacHasNoInvite` |
| chapter-film.invite-auto | 设置 · 邀请对方（弹出的选项） | 「邀请对方」、一句说明（隔空投送、24 小时内有效、只能用一次）；勾选「…发起的直接开始，不用我点「确认」」和「以后可以在设置里关掉」；「取消」「发送邀请…」 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/06-自动同意.png | 09b-02 | `MomentsUITests/MomentsFilmUITests/testTheOwnerInvitesRemovesAndDisconnectsInSettings` |
| chapter-film.auto-switch | 设置 · 对方的 Mac 下的自动同意开关 | 「…发起的直接开始」，下面「不用你点「确认」，开始时通知你。」；右边开关；没有每天次数 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/06-自动同意.png | 09b-01 | `MomentsUITests/MomentsFilmUITests/testTheOwnerInvitesRemovesAndDisconnectsInSettings` |
| chapter-film.player-buttons | 播放页 · 改一改、换画风 | 「改一改」「换画风」「存成视频…」三个按钮 | 2026-12-06 | /mnt/project-files/design/chapter-film-2026-12-06/04-存成视频只出横屏.png | 09c-09 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
| chapter-film.revise | 改一改面板 | 标题「改一改」，下面「篇章名 · 第几版」；「想改哪里」一个输入框；「哪几个镜头」，右边「可不选，Claude 自己找」，一排镜头小图可多选；底下「只重画选中的几个镜头，大约 5 到 15 分钟」「旧版本留着，能换回来」；「取消」「开始改」 | 2026-12-05 | /mnt/project-files/design/chapter-film-2026-12-05/v4-ui/07-改一改.png | 09c-11 | `MomentsUITests/MomentsFilmUITests/testTheOwnerMakesAChapterIntoAFilm` |
