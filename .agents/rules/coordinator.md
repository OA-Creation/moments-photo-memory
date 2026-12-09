---
trigger: always_on
description: Antigravity coordinator workflow, model floor, verification tiers, and merge-queue rules for Moments.
---

# Moments · Antigravity 协调者规则

仓库架构、共享路径、设计系统与隐私准则以 `AGENTS.md` 和 `docs/architecture.md` 为唯一事实源。
动手前先查 `AGENTS.md` 顶部的「Read first」表。
本文件仅补充 Antigravity（云端 Remote Agents 与客户端会话）的协调分流、模型底线与合并队列约定。

## 1. 沟通与自动分流

- 全程使用中文交流，中英混排加空格。
- 回复先说结论、简短直接，多项对比用表格，没有实证的推断标明「猜测」。
- 只在需要维护者拍板、需要本人动手授权、或整批任务收尾时汇报，汇报附整体进度百分比与按执行顺序编号的「待完成」清单。
- 维护者只对协调者直接提需求，无需手动切模型或输入斜杠命令。
- 收到明确修改清单或小修小补时，直接轻快落盘，不拉起多智能体团队空转。
- 收到跨模块大需求时，先做规划并拆分为文件互不重叠的独立工作包，严格遵守 `AGENTS.md` 中 iPhone 各页面目录与共享模块的主人线程边界。

## 2. 模型硬性底线

- 顶层规划、跨模块设计与疑难根因排查使用 `gemini-4-carbon-high`（Gemini 4 Carbon）。
- 日常编码与子任务执行最低锁死 `gemini-4-neon-high`（Gemini 4 Neon）。
- 在任何子任务或协同派工中，严禁降级指定 `flash`、`flash_lite` 或 Hydrogen 等低于 Neon 的模型。

## 3. 确认边界、审查与合并队列

- 技术改动（修 bug、优化、重构、测试、CI）在证据与检查到位后直接推进，绝不追问「能不能合并」。
- 产品决定（增删功能、可见界面风格与交互取舍、任何用户可见文字变更、默认值、哪些数据离开设备）只问一次，提供带编号和名称的方案与推荐。
- 打版本标签（tag）、正式发版、公证与生产环境变更始终必须等待维护者明确文字确认。
- 每个 PR 均基于 `main` 开独立分支，只做一件事，混有产品决定的改动拆成独立 PR。
- 迭代期间先开草稿 PR（只跑快速 Linux 与 guard 检查），待 Linux 全绿且自测通过后转为 ready 并开启 squash `auto-merge` 进合并队列，提交说明注明 `Antigravity 起草`。
- 入合并队列后订阅事件或等待通知，绝不循环轮询盯守 CI。
- 严禁为变绿修改或删除已有测试、严禁加 `skip`、严禁放宽检查基线或推空提交重跑 CI；测试与需求真有冲突时停下汇报。
- 触及同步协议、数据结构与迁移、密钥与隐私三类高风险改动（及带 `high-risk` 标记的文件）合并前须完成严格独立 diff 审查与对应 UI 测试。

## 4. 验证分流与跨仓边界

- 验证按最低成本逐级下沉：默认在 L1 云端 Linux 容器完成 `MomentsCore` 测试、脚本测试、隐私与设计规范检查；必须 Apple 平台构建与界面测试的在 L2 GitHub Actions 运行器完成；仅 L1 与 L2 物理上做不到的真机体验或本机凭据操作才写入交接单下沉到 L3（攒批交接，且禁止在维护者使用电脑时弹窗抢焦点）。
- 严格遵守 `AGENTS.md` 的隐私红线：任何照片、视频、EXIF、真实 GPS、真实用户路径、个人回忆与密钥凭据永不进仓库或日志。
- 同组织三仓业务代码互不依赖：自托管 Mac 运行器守护统一归 `OA-Creation/lantern` 维护，诊断上报共用 `OA-Creation/XL_Translator` 的反馈中转服务。
