# Durable Ask 多轮偏好连续性验收（2026-12-08）

## 结果：PASS

iPhone 17 Simulator / CanonicalLiveStream / testMDurableMultiTurnPreferenceMemoryContinuity

- 最终复验 Xcode UI test：1 passed，0 failed，约 41.0 秒。
- 通过真实 Durable Run Transport 提交两轮 Ask，不是直接调用旧版 /v1/ask 来模拟。
- 两轮使用不同的 Run ID，但绑定同一个 Durable Thread 和同一个 Ask Conversation。
- 两轮均完成 Run，outcome_code=committed，Domain Commit 状态为 confirmed。
- 第一轮将用户明确表达的负向颜色偏好写入长期偏好；第二轮明确要求遗忘后，偏好记录变为软删除状态。
- Ask Conversation 最终包含 2 条 user + 2 条 assistant 消息。
- 两条 assistant 消息都引用同一件真实衣物，引用 ID 与测试夹具一致。
- 普通 Durable 多轮 Ask 不创建 Designer Session，Conversation 的 design_brief 保持为空。

## 交互步骤

1. 第一轮：「我不喜欢红色，只推荐一件上衣。」
2. 验证偏好列表出现“红色”负向偏好，且答案展示真实衣物卡片。
3. 第二轮：「请忘记我不喜欢红色，再只推荐一件休闲上衣。」
4. 验证同一会话继续、答案仍引用真实衣物、偏好列表不再显示“红色”。

## 截图

- 第一轮偏好已记住：![M01](M01-preference-remembered-first-turn.png)
- 第二轮偏好已遗忘：![M02](M02-preference-forgotten-second-turn.png)

附件清单：manifest.json

## 关联问题与修复

本次验收发现普通 Durable 多轮 Ask 的 expected_revision 被误当作 Designer Session 启动信号。Durable Thread 每轮都会传递该值作为乐观并发版本，因此第二轮曾意外进入整套搭配验证。

后端现已将两者分离：
- expected_revision 只用于并发版本校验，不单独触发 Designer Session。
- 已有持久化 Design Brief 的会话仍继续按设计会话处理。
- 显式设计请求和设计会话继续受 Designer Sessions 开关保护。
- Designer Sessions 关闭时，普通 Durable Ask 可以携带版本号继续；旧行为中“新建请求降级为普通 Ask、设计会话续接返回 503”仍保留。

## 结果文件

- Xcode Result Bundle：.build/ios-p1-durable-multiturn-post-guard-20261208.xcresult
- UI 测试日志：.build/ios-p1-durable-multiturn-post-guard-20261208.log
