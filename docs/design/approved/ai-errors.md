# AI 报错按「要你做什么」说

maple 2026-12-05 对整体审查第 6 条选「按推荐」，做进 #345。样稿是审查报告的改后图 /mnt/project-files/review-2026-12-05/images/06-ai-errors.png 右边一列「建议改成」：设置 → AI 的「状态」一行，三角 = 要你动手，钟 = 软件自己会再试。假服务按 OpenAI、DeepSeek 文档里的状态码和原话回答。

<!-- approved: macos/Sources/Moments/Notes/AISettingsView.swift macos/Sources/Moments/Notes/AIFailureWords.swift -->

| 编号 | 页面 · 状态 | 样稿上有的 | 定稿 | 样稿 | 巡检站 | 测试 |
|---|---|---|---|---|---|---|
| ai-errors.bad-key | 设置 · AI · 状态：服务回 401（密钥不对） | 三角，「密钥不对或已失效，到服务商网站重新复制一份。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错（09-01 到 09-03 只拍到没出错的设置） | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.no-balance | 设置 · AI · 状态：服务回 402（余额不足） | 三角，「这个账号余额不足，充值后会自动继续。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.quota | 设置 · AI · 状态：服务回 429 额度用完 | 三角，「这个账号的额度用完了，充值或换个密钥后会自动继续。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.region | 设置 · AI · 状态：服务回 403（所在地区不支持） | 三角，「服务商不接受这个网络来的请求（地区限制），可以开代理或换一家。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.no-model | 设置 · AI · 状态：服务回 404（模型名不对，模型名 e404） | 三角，「这个服务上没有叫「e404」的模型，检查模型名。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.too-fast | 设置 · AI · 状态：服务回 429 请求太快（Retry-After 20） | 钟，「请求太快被限流，20 秒后自动再试。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.server-error | 设置 · AI · 状态：服务回 500 | 钟，「服务商那边出错了，稍后自动重试。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.gateway-page | 设置 · AI · 状态：网关回 502 网页 | 钟，「服务商那边出错了，稍后自动重试。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.busy | 设置 · AI · 状态：服务回 503 过载 | 钟，「服务商现在太忙，稍后自动重试。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.bad-answer | 设置 · AI · 状态：回了 200，但回答不是要的格式 | 三角，「模型回了话，但不是要的格式，换一个模型试试。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.stuck | 设置 · AI · 状态：服务收下问题一直不回话 | 钟，「等了 30 秒服务还没回话，可能卡住了，稍后再试。」（30 秒就说，不再转 120 秒的圈） | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.no-service | 设置 · AI · 状态：地址上没有服务（http://127.0.0.1:1/v1） | 三角，「连不上这个地址，检查地址和网络。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.http | 设置 · AI · 状态：http:// 加域名的地址（macOS 不让连） | 三角，「要用 https:// 开头的地址（macOS 只允许本机用 http://）。」 | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
| ai-errors.details | 设置 · AI · 状态：出错时 | 服务的原话不在状态那一行，放进「详情」，发诊断时带上（图下方的说明） | 2026-12-05 | /mnt/project-files/review-2026-12-05/images/06-ai-errors.png | — 巡检没有假服务，造不出出错 | `MomentsUITests/MomentsAIStatusUITests/testStatusSaysWhatToDoForEachFailure` |
