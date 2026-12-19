# Mac · 5 枚心意小印与「写完一起拆」轻遮罩（产品 #20）

maple 2026-12-16 拍板 P-Couple-A 第 1、2 题与第 5 节第 3 条全部按推荐：大图右栏（`PhotoInfoPanel`）在对方回忆下方提供 5 枚统一暖纸细线小印（喜欢 / 笑了 / 抱抱 / 我也记得 / 好想再去），落印后为虚线胶囊、不发推送，本人回忆抬头右侧展示对方落下的暖梅色小印；写回忆时提供默认关闭的「写完一起拆」胶囊开关，开启后在对方未写前或自己未写前以暖纸磨砂轻遮罩隐藏原文（同步覆盖时刻网格 2 行预览），双方都写完保存后温和展开并显示鼠尾草绿「已一起拆开」。全部入口受 `CoupleRitualsFlag` 门禁控制。

<!-- approved: macos/Sources/Moments/Memories/MacMemoryStampsView.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-stamps.stamps | 大图信息栏 · 5 枚心意小印 | 对方回忆下方提供「盖一枚小印 / 小印」胶囊与 5 枚暖纸细线小印托盘（喜欢 / 笑了 / 抱抱 / 我也记得 / 好想再去），落印为赤陶虚线胶囊、再点取消、零推送；本人回忆抬头右侧展示对方暖梅色虚线小印 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Couple-A/02-stamps-before-after.png | — 巡检演示库不含心意小印样本，由界面测试开 `-MomentsUITestCoupleStamps` 截图验证 | `MomentsUITests/MomentsMemoryStampsUITests/testStampsTrayApplySwitchRemoveAndGridBlindBoxPreview` |
| mac-stamps.blind-box | 大图信息栏与网格 · 写完一起拆轻遮罩 | 写回忆时默认关闭的「写完一起拆」胶囊开关（开启后显示柔和提示）；对方封存而自己未写时，大图右栏显示暖纸磨砂遮罩卡、时刻网格显示防剧透轻提示卡且打字停顿不提前拆开；写完保存后双方原文展开并显示鼠尾草绿「已一起拆开」 | 2026-12-16 | /mnt/project-files/design/1.1.0/P-Couple-A/03-sealed-both-write.png | — 巡检演示库不含封存回忆样本，由界面测试开 `-MomentsUITestCoupleStamps` 截图验证 | `MomentsUITests/MomentsMemoryStampsUITests/testBlindBoxVeilStaysSealedWhileTypingAndOpensTogetherOnSave` |
