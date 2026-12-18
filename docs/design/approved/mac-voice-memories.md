# Mac · 语音回忆（V14，产品 #30）

maple 2026-12-18 拍板 V14-voice 样稿与 Q1–Q7 全部按推荐：Mac 锁定浅色暖纸、绝不用系统 `.red` 录音红点，在 `PhotoInfoPanel` 右栏 `MemoryEditor` 右下角放置 `.borderless` 麦克风键（`⇧⌘R`），点击展开 `Paper.well` 行内录音条（赤陶脉冲点、48 柱实时波形、等宽计时、最后 15 秒转赤陶、3 分钟自动封口保存、每张照片每人最多 3 条）；本人已存语音回忆以赤陶波形条展示、转写文字独立位于波形下方且原地可改（绝不覆盖手写回忆），右键/`···` 菜单提供编辑文字、重新转写与 `.confirmationDialog` 删除；对方语音回忆以梅子紫 `Paper.partner` 只读展示并接入 `TranslatedTextBlock` 译文；4:3 网格小卡仅在已有语音时露一枚极小 `waveform` 图标，900×600 小窗零挤版、零横向溢出。全部入口受 `VoiceMemoriesFlag` 默认关闭门禁控制。

<!-- approved: macos/Sources/Moments/Voice/VoiceWaveformView.swift macos/Sources/Moments/Voice/VoiceMemoryStrip.swift macos/Sources/Moments/Voice/MacVoiceRecorderBar.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| mac-voice-memories.recorder | 大图信息栏 · 麦克风入口与行内录音条（M1） | `MemoryEditor` 右下角 `.borderless` 麦克风键（`⇧⌘R`）；点击展开 `Paper.well` 8 pt 圆角行内录音条，含赤陶 `Paper.accent` 脉冲点（减弱动态效果下静止）、48 柱实时波形、等宽计时与「取消」「完成」按钮，最后 15 秒数字转赤陶 | 2026-12-18 | /mnt/project-files/design/1.1.0/V14-voice/02-mac-recorder-saved-delete.png | 17-02 | `MomentsUITests/MomentsVoiceMemoriesUITests/testRecordCancelSavePlayEditAndDeleteFlow` |
| mac-voice-memories.own-strip | 大图信息栏 · 本人赤陶语音条、原地编辑与删除确认（M2） | 赤陶圆播放键 + 48 柱可拖动波形 + 等宽时长 + `1× / 1.5× / 2×` 倍速胶囊 + `···` 菜单（编辑文字 / 重新转写… / 删除语音回忆）与 `.confirmationDialog` 删除确认；转写文字独立在波形下方原地可改，绝不覆盖手写回忆，右上角显示 `N / 3 条` | 2026-12-18 | /mnt/project-files/design/1.1.0/V14-voice/02-mac-recorder-saved-delete.png | 17-01, 17-03 | `MomentsUITests/MomentsVoiceMemoriesUITests/testRecordCancelSavePlayEditAndDeleteFlow` |
| mac-voice-memories.partner-and-states | 大图信息栏 · 对方梅子紫语音条与转写/断网状态（M3 / M4） | 对方语音在上方以 `Paper.partner` 梅子紫只读呈现并接入 `TranslatedTextBlock`；本人转写中用 `WaitingLine`、缺模型用手动下载按钮、失败/macOS 15/离线用 `PaperStatus`、纯环境音安静收尾 | 2026-12-18 | /mnt/project-files/design/1.1.0/V14-voice/03-mac-transcript-states-and-partner.png | 17-01 | `MomentsUITests/MomentsVoiceMemoriesUITests/testRecordCancelSavePlayEditAndDeleteFlow` |
| mac-voice-memories.small-window | 900×600 最小窗口与网格小标（M5） | 4:3 网格小卡仅在已有语音时露一枚极小 `waveform` 图标；900×600 小窗打开大图与右栏信息栏，对方梅子紫条、本人赤陶条与行内录音条均完整落在窗内、零横向溢出，减弱动态效果下无脉冲抖动 | 2026-12-18 | /mnt/project-files/design/1.1.0/V14-voice/04-mac-small-window-900x600.png | 17-04 | `MomentsUITests/MomentsVoiceMemoriesUITests/testSmallWindow900x600AndReduceMotion` |
