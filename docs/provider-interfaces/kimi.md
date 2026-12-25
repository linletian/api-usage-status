# Kimi 会员套餐用量接口说明

> **2026-12-25 重要状态提示**：Kimi 官方已取消周限额（保留滚动 5h 窗口，另受月度共享额度池限制）。§10 记录了 2026-12-25 的实机复测结果：服务端已新增 `usages`（`limit_5h` / `limit_month_total` / `limit_month_code`）且不再返回 `limit_7d`，旧顶层 `usage` 为不再反映真实消耗的遗留块。**§§1–9 目前仍描述代码库未改动前的现行实现（5h + weekly 双窗口）；适配方案与实施步骤见 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`，代码落地时需同步改写 §§1–9。**

> 文档目的：说明 Kimi `Supplier` 的数据源选择、API 接口、响应解析、双窗口维度模型，以及与项目其它模块的耦合点。
> 编写日期：2026-07-19
> 实现源码：
> - `APIUsageStatus/Suppliers/KimiSupplier.swift`
> - `APIUsageStatus/Suppliers/KimiResponseParser.swift`

---

## 1. 结论先行

| 维度 | 说明 |
|------|------|
| 数据源 | 远端 HTTPS API（`api.kimi.com/coding/v1/usages`，即 Kimi Code CLI `/usage` 面板的后端端点） |
| 认证方式 | Bearer Token（Kimi Code Console 创建的 API Key，存 Keychain） |
| 监控粒度 | **单实例双窗口**（固定 group `kimi`：5h 滚动窗口 + weekly 周配额） |
| 配额类型 | 周期配额型（百分比 + `end_time` 倒计时，与 MiniMax 契约一致） |
| 无限套餐 | 周配额 limit ≤ 0 或 `usage` 块缺失时按无限处理（flowing glow bar） |
| 模块独立性 | 通过 `Supplier` 协议接入；`RefreshService` 零改动 |

**数据源选型（2026-07-19 调研）**：
- 官方帮助文档《如何查看 Kimi API 余额和用量》指向的是 `api.moonshot.cn/v1/users/me/balance` —— 那是**开放平台按量付费账户**的余额（available/voucher/cash 三个金额），与会员套餐用量是两个产品，数据粒度也粗得多，未采用。
- `kimi` CLI **没有** `usage` 子命令；`/usage` 是 TUI 内斜杠命令面板，`kimi -p "/usage"` 不会执行（实测被当成普通消息发给 Agent）。但其面板数据来自真实 HTTP 端点 `GET https://api.kimi.com/coding/v1/usages`，可直接调用——本实现即采用该端点。

---

## 2. 模块组成

```
Suppliers/
├── Supplier.swift               # Supplier 协议 + Provider 枚举（.kimi）
├── KimiSupplier.swift           # HTTP 请求 + 委托给 Parser
├── KimiResponseParser.swift     # 响应解析 + 双窗口 rawData 构造
└── SupplierRegistry.swift       # Provider → Supplier 的工厂映射
```

**职责分层**：与 MiniMax / DeepSeek 完全一致 —— Supplier 只拼装 `Endpoint`、调 `NetworkClient.request`（自动注入 `Authorization: Bearer <apiKey>`），Parser 只做 JSON → `SupplierResponse`。

---

## 3. HTTP 接口

### 3.1 端点

```
GET https://api.kimi.com/coding/v1/usages
Authorization: Bearer <kimiCodeConsoleApiKey>
```

没有 query 参数、没有 body。该端点同时接受两种凭证：
1. **Kimi Code Console 创建的 API Key**（本实现使用；Console 地址 https://www.kimi.com/code/console，与第三方工具接入 `api.kimi.com/coding/v1` 使用的是同一类 Key）
2. `kimi login` 的 OAuth access_token（存于 `~/.kimi-code/credentials/kimi-code.json`，约 1 小时过期，需 refresh 流程）——未采用，避免与 CLI 内部存储格式耦合

### 3.2 响应结构（2026-07-19 实测捕获）

```json
{
  "user": { "userId": "...", "region": "REGION_CN", "membership": { "level": "LEVEL_INTERMEDIATE" } },
  "usage": { "limit": "100", "used": "1", "remaining": "99", "resetTime": "2026-07-26T05:20:54.627714Z" },
  "limits": [
    { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "100", "used": "6", "remaining": "94", "resetTime": "2026-07-19T10:20:54.627714Z" } }
  ],
  "parallel": { "limit": "20" },
  "totalQuota": { "limit": "100", "remaining": "99" },
  "authentication": { "method": "METHOD_ACCESS_TOKEN", "scope": "FEATURE_CODING" },
  "subType": "TYPE_PURCHASE"
}
```

### 3.3 字段含义

| 字段 | 说明 |
|------|------|
| `usage` | **周配额窗口**（订阅日起每 7 天刷新）。`limit` / `used` / `remaining` 为 **JSON string** 数字；`resetTime` 为带小数秒（实测 6 位）的 ISO 8601 |
| `limits[]` | **滚动限流窗口**数组。每个元素的 `window` 描述窗口（实测为 300 分钟 = 5h），`detail` 同 `usage` 结构 |
| `user.membership.level` | 会员等级（如 `LEVEL_INTERMEDIATE`），仅作展示/调试 |
| `parallel.limit` | 并发上限，仅作展示/调试 |
| `totalQuota` | 与 `usage` 重复的汇总视图，未使用 |

**关键设计点**：
- **用量百分比 = `used / limit * 100`**（API 不直接给百分比）。limit ≤ 0 视为窗口不生效：周报无限、5h 报 0%
- **`limits[]` 按 `window.duration == 300 && timeUnit == "TIME_UNIT_MINUTE"` 定位 5h 窗口**，找不到时兜底取第一个元素（窗口形态未来可能演进），数组为空则 5h 报 0%
- **`resetTime` 解析失败不抛错**，写 `end_time = 0`，并在 `metricCycleEndPolicies["kimi"]` 声明 `.retainPreviousIfResponseMissing`。通用 mapper 在 cycle-start previous slot 仍有未过期 end time 时仅继承时间字段；这是 Kimi 与其他供应商、weekly 窗口、首次无缓存等场景的边界。详细 contract 见 `docs/ARCHITECTURE.md` §2.8。

---

## 4. 解析后的 `rawData` 契约

固定 group = `kimi`，完全对齐 MiniMax 的 rawData 键约定，因此 `RefreshService` / `SlotViewData` / 菜单栏渲染全部零改动复用：

| 键 | 值 | 消费方 |
|----|----|--------|
| `kimi` | 5h 已用百分比（`"%.1f"`） | `MetricConfig(key: "kimi", group: "kimi", window: "5h")` 的主值 |
| `kimi:status` | `"1"` = 5h 窗口存在，`"0"` = 无 | 调试 |
| `kimi:remaining` | 5h 剩余百分比 | 调试/详情 |
| `kimi:end_time` | 5h `resetTime` 的 epoch 毫秒（无则 `"0"`） | `RefreshService` → `cycleEndTime` 倒计时 |
| `kimi:weekly_percent` | 周已用百分比 | `MetricConfig(key: "kimi:weekly_percent", group: "kimi", window: "weekly")` 的主值 |
| `kimi:weekly_status` | `"1"` = 有限额，`"0"` = 无限（limit ≤ 0 或 `usage` 缺失） | `RefreshService` 无限判定（≠ 1 → flowing glow bar，百分比记 0） |
| `kimi:weekly_remaining` | 周剩余百分比 | 卡片 `slot.weekly` |
| `kimi:weekly_percent:end_time` | 周 `resetTime` 的 epoch 毫秒 | 周窗口倒计时（键名是 `RefreshService` 对 weekly metric 的标准查询格式） |
| `kimi:membership` | 会员等级字符串（可选） | 调试/未来详情面板 |
| `kimi:parallel_limit` | 并发上限（可选） | 调试/未来详情面板 |

**严格性（对齐 Copilot parser）**：窗口块存在但 `limit` 缺失或非数值时**抛 `RefreshError.parsingError`** —— 不静默默认 0，避免 API 变更时触发假告警。**`used` 是唯一例外**：服务端按 proto3 JSON 语义序列化，零值标量字段直接省略（2026-08-08/09 生产日志实证：所有 `used` 省略都伴随 `remaining == limit`，消耗发生后 `used: "1"` 立即出现），所以 `used` 缺失按 0 处理；但 `used` 存在且非数值仍抛错。整块缺失才走 0% / 无限语义（对齐 MiniMax parser 的 "no quota tracked"）。

---

## 5. 与 `Supplier` 协议的对应

```swift
struct KimiSupplier: Supplier {
    let provider: Provider = .kimi
    func fetchUsage(apiKey: String) async throws -> SupplierResponse {
        let endpoint = Endpoint.get(url: URL(string: "https://api.kimi.com/coding/v1/usages")!)
        let response = try await networkClient.request(endpoint, apiKey: apiKey)
        return try parser.parse(response)
    }
}
```

实例 metrics 由 `InstanceEditorView` 固定生成（无自动发现，与 MiniMax 的 `_model_names` 机制不同——Kimi 只有一个固定 group）：

```swift
MetricConfig(key: "kimi", group: "kimi", window: "5h")
MetricConfig(key: "kimi:weekly_percent", group: "kimi", window: "weekly")
```

编辑器里两个窗口各自可勾选/取消，可分别配 2-3 位菜单栏短名（复用 MiniMax 的 `metricShortNameField`）。

---

## 6. 上层消费路径

```
RefreshService
   ↓ SupplierRegistry.getSupplier(for: .kimi) → KimiSupplier
   ↓ supplier.fetchUsage(apiKey:)  → SupplierResponse
   ↓ mapInstanceToSlotData 按 metrics 遍历（通用 quota 路径，无 provider 分支）
        - 对每个 metric：解析响应里的 <key>:end_time
        - 若 <key>:end_time 缺失/非法 且 SupplierResponse.metricCycleEndPolicies[<key>] == .retainPreviousIfResponseMissing
          在 previousSlotByUUID[uuid].metricSnapshots 中按 key/group/window 三元组匹配
          若旧 cycleEndTime > now 则继承
        - 仅 cycleEndTime/cycleRemainingSeconds 来自旧值，percent/color/weekly 继续来自响应
   ↓ MetricSnapshot(5h, weekly) → SlotViewData
   ↓ UsageCardView.multiMetricContent → flatMetricContent（非 MiniMax 不走分组）
   ↓ MenuBarIconRenderer（每个 displayInMenuBar 的 metric 一个槽位）
```

**关键耦合点**：
- `Views/UsageCardView.swift` 的 `providerURL`：`.kimi` → `https://www.kimi.com/membership/subscription?tab=quota`
- `Views/InstanceEditorView.swift`：`kimiMetricsList`（OpenCode 风格的双窗口开关列表）、`apiKeyPlaceholder`、`resetMetricsForProvider` 三处分支
- `Extensions/Provider+Icon.swift`：`moon.stars`
- 凭据存储：复用 `KeychainService`（service = "APIUsageStatus"，apiKeyRef = UUID），与其它供应商一致
- `mapInstanceToSlotData` 的 previous slot / now 注入：`performRefresh` 在循环开始时调用 `appState.getSlotViewDataList()` 一次，构建 `[UUID: SlotViewData]` 索引并通过 `previousSlot: previousSlotByUUID[uuid]` 传入 mapper；`now: Date()` 在每组循环体内重新读取，避免被慢 supplier 拉长过期判定窗口。详细 contract 见 `docs/ARCHITECTURE.md` §2.8。

---

## 7. 错误处理

| 错误来源 | 抛出 | 映射 |
|---------|------|------|
| JSON 解析失败 | `RefreshError.parsingError("Invalid JSON from Kimi API")` | UI 显示"解析失败" |
| 窗口块存在但 `limit` 缺失或非数值 | `RefreshError.parsingError(...)` | 同上（故意严格，防止假数据触发误报） |
| `used` 缺失（proto3 JSON 零值省略） | **不抛错**，按 0 处理（2026-08-08/09 生产日志实证：省略 ⟺ 计数器为 0） | 正常展示 0% / 100% 剩余 |
| `used` 存在但非数值 | `RefreshError.parsingError(...)` | 同 `limit`，故意严格 |
| `limits` 空 / `usage` 缺失 | **不抛错**，5h 报 0%、周报无限 | 正常展示 |
| `resetTime` 缺失/不可解析（5h 窗口） | **不抛错**，`kimi:end_time = "0"`，并声明 `metricCycleEndPolicies["kimi"] = .retainPreviousIfResponseMissing` | 通用 mapper 仅继承 cycle-start previous slot 中未过期的旧 `cycleEndTime`；新百分比、颜色、weekly 照常使用本次响应；旧缓存过期或不存在的行为与初次失败相同 |
| HTTP 401（Key 无效/过期） | `NetworkClient` 抛 `httpError(statusCode: 401)` | UI 显示"鉴权失败" |

---

## 8. 测试覆盖

`APIUsageStatusTests/KimiResponseParserTests.swift` — 覆盖：

- 实测响应正常解析（string 数字、6 位小数秒 resetTime、双窗口、membership/parallel）
- JSON number 容错（非 string 数字）
- `limits`/`usage` 整块缺失 → 0% + 无限语义，并声明 5h 继承策略
- 周 limit = 0 → 无限
- 300 分钟窗口定位（乱序数组）与未知窗口兜底取首条
- resetTime 无小数秒解析、不可解析写 0 并声明 5h 策略；有效 5h 不声明
- weekly 不可解析不会误声明 5h 策略
- `limit` 非数值 / `used` 非数值 / 非法 JSON → 抛 parsingError
- `used` 缺失（proto3 零值省略，含生产实测响应形态）→ 按 0 解析，不抛错

`APIUsageStatusTests/RefreshServiceMappingTests.swift` 中额外的 provider-neutral 覆盖：

- 5h 继承未过期旧时间，新 percent/color 来自响应
- 有效新时间覆盖旧时间
- 旧时间过期或无 previous slot 时不继承
- 没有策略的 provider 即使有旧时间也不继承
- 只匹配相同 metric identity（不会跨 weekly 等窗口借值）
- `kimi:end_time` 翻译契约：`"0"`、负数、空串、非数字都映射为 `cycleEndTime == nil` / `cycleRemainingSeconds == nil`；有效 ms 字符串解码为对应 `Date`；与 Kimi parser 串起来的端到端用例验证继承路径

---

## 9. 风险点

| 风险 | 影响 | 缓解 |
|------|------|------|
| `/usages` 端点未出现在公开 API 文档（CLI 面板后端） | 端点可能改版 | 解析只依赖核心字段（limit/used/resetTime）；块级缺失走 0%/无限而非崩溃；`used` 缺失按 proto3 零值省略处理；`limit` 等关键字段缺失/非数值抛清晰 parsingError |
| Console API Key 对 `/usages` 的兼容性未逐 Key 验证（调研时手头无 Key，OAuth token 实测 200） | 首次接入可能 401 | UI 显示"鉴权失败"，引导用户到 Console 重建 Key；备选方案是读 CLI OAuth 凭证（需实现 refresh，见 §1） |
| limit/used 单位变化（如从配额点数改为 token 数） | 百分比仍正确（used/limit 比值不变），但绝对值不可解读 | 当前 UI 只展示百分比，与 MiniMax 一致 |
| 新会员体系上线（官方已预告套餐权益拆分） | 响应结构可能变化 | 解析容错 + 严格字段校验会在刷新失败时显式报错，不会静默显示错数据 |

---

## 10. 2026-12-25 实机复测与新配额契约证据（适配前记录）

> 本节为 **2026-12-25 实机验证事实**，对应 issue #26 待办第 1 项。截至本节写入时，代码尚未按本节改造；完整修订计划见 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`。

### 10.1 官方规则依据（2026-12-25 抓取）

- [Kimi Code 会员权益](https://www.kimi.com/code/docs/kimi-code/membership.html)（[英文](https://www.kimi.com/code/docs/en/kimi-code/membership.html)）：新老套餐均取消每周额度限制，仅保留每 5 小时滚动频率窗口；所有会员与 Kimi 会员计划共享月总额度，月总额度达到上限则 Kimi Code 额度冻结至月额度重置或升级/加油包。
- [会员额度更新与使用规则](https://www.kimi.com/help/membership/membership-update-rules)：Kimi Code 滚动 5 小时限额「有」、周限额「无」、月度共享额度池「受其限制」。月度额度按**订阅周期**按月刷新（连续包月每周期 30 天），与自然月无关，未用不结转。
- [会员订阅服务权益介绍](https://www.kimi.com/help/membership/membership-overview)：同样明确「有滚动 5 小时用量限额，无周限额。月度共享额度用尽也会影响 Kimi Code」。

### 10.2 实机响应结构（OAuth access_token 与 Console API Key 均 HTTP 200）

两种凭证请求 `GET https://api.kimi.com/coding/v1/usages`（仅 `Authorization: Bearer …`、`Accept: application/json`）均返回 200，顶层键均为 `usage`、`limits`、`booster_wallet`、`usages`（**不再返回** `user` / `parallel` / `totalQuota` / `authentication` / `subType`）。脱敏关键样例（钱包内 UUID 已省略）：

```json
{
  "usage": { "limit": "100", "remaining": "100", "resetTime": "2026-12-27T07:28:22.405539Z" },
  "limits": [
    { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "100", "used": "10", "remaining": "90", "resetTime": "2026-12-25T10:28:22.405539Z" } }
  ],
  "booster_wallet": {
    "status": "STATUS_DISABLED",
    "monthlyChargeLimit": { "currency": "CNY", "priceInCents": "10000" },
    "monthlyUsed": { "currency": "CNY", "priceInCents": "0" }
  },
  "usages": {
    "limit_5h":         { "used_ratio": 0.1033, "reset_time": "2026-12-25T10:28:22Z" },
    "limit_month_total": { "used_ratio": 0.6183, "reset_time": "2027-01-07T00:00:00Z" },
    "limit_month_code": { "used_ratio": 0.5485, "reset_time": "2027-01-07T00:00:00Z" }
  }
}
```

字段结论：

| 字段 | 2026-12-25 实测结论 |
|------|------|
| `usages.limit_5h` | 5h 滚动窗口新契约：`used_ratio`（0–1 JSON number 小数比例，精度高于 `limits[].detail` 的整数刻度）+ `reset_time`（ISO 8601，实测秒级无小数秒） |
| `usages.limit_7d` | **本次响应未出现**（与官方取消周限额一致）；官方 CLI 解析器仍将其定义为可选字段，存在才渲染 `Weekly limit` |
| `usages.limit_month_total` | **月度共享总额度已用比例**（官方 CLI 的 `Monthly limit` 主行），`reset_time` 与订阅周期重置时间一致（实测 `2027-01-07T00:00:00Z`） |
| `usages.limit_month_code` | 月度总额度中由 Kimi Code 消耗的部分（构成明细，不是独立第二道月度上限）。官方 CLI `monthlyBreakdown` 以 `monthTotal - monthCode` 计算非 Code 的 Kimi 功能消耗占比 |
| 顶层 `usage` | **遗留兼容块，非周配额也非月度配额**：实测 `remaining: "100"`（`used` 省略）与真实 5h/月度消耗不符；`resetTime`（`2026-12-27T07:28:22Z`）距抓取约 48.77h，与月重置时间相差约 10.7 天。适配后禁止再消费 |
| `limits[]` | 仍返回 300 分钟窗口，`detail` 结构不变（string 数字、`used` 零值省略、`resetTime` 带小数秒），可作 5h 回退数据源 |
| `booster_wallet` | 加油包（Extra Usage）钱包（注意服务端键名为 snake_case `booster_wallet`）。`monthlyChargeLimit` / `monthlyUsed` 是加油包每月人民币消费上限/已花金额（`priceInCents`），**不是**月度共享配额，本期不接入。**脱敏注意**：该块含真实 `userId`、钱包 `id`、`balance.id` / `balance.walletId` 等标识（见 §10.4） |

### 10.3 官方 CLI `/usage` 交叉印证

本机 Kimi CLI（2026-12-25 版本）内嵌源码（`packages/account/src/managed-usage.ts`、`src/utils/usage/usage-format.ts`）：
- 请求同一端点 `/coding/v1/usages`（另有全球站 baseUrl `https://api.kimi.ai/coding/v1`）与 `Bearer` 认证；解析 `payload["usages"]` 下的 `limit_5h` / `limit_7d` / `limit_month_total` / `limit_month_code`（字段名 `used_ratio`、`reset_time` 与本节实测完全一致）。
- `quotaUsageRows` 只生成三行：`5h limit`（`limit_5h`）、`Weekly limit`（`limit_7d`，缺省不渲染）、`Monthly limit`（`limit_month_total`，附带 `monthCode` / 差值 breakdown）。证明 CLI 已不再展示周配额，主月度口径为 `limit_month_total`。
- CLI 展示百分比为 `ceil(clamp(used_ratio, 0, 1) * 100)`；本 App 适配时沿用自身 `%.1f` 一位小数百分比风格。

### 10.4 失败诊断日志的隐私注意（2026-12-25 脱敏检查发现）

- 新版响应的 `booster_wallet` 块内包含真实 `userId`、钱包 `id`、`balance.id` 等账号/钱包标识（§10 示例为突出结构已省略这些字段，**并非服务端不返回**）。实测原始 body 中 `booster_wallet` 起始于第 250 字符、`userId` 位于第 312 字符，均落在 `Data.utf8Preview()` 的前 512 字符窗口内。
- 因此旧文档「Kimi `/usages` 响应无 PII」的前提已失效：当前 `KimiSupplier` 解析失败时以 `privacy: .public` 记录 `response.utf8Preview()`，会把真实 `userId` 写入系统公开日志；把这段 `body=` 日志原样贴到公开 issue 会造成账号标识泄露。
- 处理要求：
  1. 任何文档、issue 评论、测试 fixture 引用该响应时，一律省略 `user` / `booster_wallet` 内的标识值（或只保留字段名、值写 `"..."`），禁止写入真实 `userId` / `walletId`。
  2. 代码侧修复方案（白名单纯数值摘要 `diagnosticSummary` 或 `body` 降为 `.private`，并收回 Kimi 的 `exposesFailureBodyInLog` 非 2xx `.public` 豁免）见 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md` §5.9；代码落地后同步更新本节为最终实际日志行为。
