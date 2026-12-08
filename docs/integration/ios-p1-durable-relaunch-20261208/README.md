# Durable Run 中断恢复验收（2026-12-08）

## 结果：PASS

iPhone 17 Simulator / CanonicalLiveStream / testLDurableCanonicalLiveStreamAndStructuredHydration

- Xcode UI test：1 passed，0 failed，57.4 秒。
- 通过真实 iOS 产品界面提交一个新的 Durable Ask。
- 在 Domain Commit 显示前主动终止 App，再重新启动。
- Relaunch 后原始 question row 以相同的 Run ID 恢复，没有要求用户重新提交问题。
- 原 Run 最终完成，outcome_code=committed，Domain Commit=confirmed。
- 恢复后展示的是 canonical answer、真实天气和真实衣物卡片，而不是通用“已保存”回执。
- 天气从该 Run 对应的 Ask Session 读取，实测为深圳 12 月 8 日 daily_forecast、中雨、28°C、降雨概率 80%。
- 业务 Ask Session 只有一条，引用一件真实衣物。

## Run 与业务提交核对

- Business Run：3A629B96-FBB4-44B4-8D2A-122887E18860
- Thread：78D01E86-357F-49D9-B921-E63C4C8A3C90
- Ask Conversation：8cf9c78d-1546-499e-9736-0ca5dd7ec896
- Ask Conversation：2 条消息（1 user + 1 assistant），styling_revision=0，未创建 Designer Session。
- Ask Session：d62b2ee3-2145-42eb-a5ab-0c4a60ea6c59，tokens=5,828，只有一个真实 item_ref。

同一 Thread 还出现一条 outcome_code=receipt 的运行记录。它的输入只有 assistant 返回内容和 ui.focus_garment_slot 前端工具调用，作用是确认 UI 工具回执；它没有再次执行 aidrobe.ask，也没有创建第二条 Ask Session 或第二次业务提交。因此这不是重复的业务 Run。

## 截图

![Relaunch 后恢复原始问题](L01R-recovered-original-question.png)

附件清单：manifest.json

## 结果文件

- Xcode Result Bundle：.build/ios-p1-durable-relaunch-acceptance-20261208.xcresult
- UI 测试日志：.build/ios-p1-durable-relaunch-acceptance-20261208.log
