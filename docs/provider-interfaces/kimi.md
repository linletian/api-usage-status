# Kimi 会员套餐用量接口说明

> **现行契约状态（2026-12-25 已生效）**：Kimi 官方已取消周限额，App 已不再解析或发射任何 `kimi:weekly_*` 指标，Kimi 窗口模型为 **5h 滚动限流 + 月度共享额度（`usages.limit_month_total`）**。配额数据以响应中的 `usages` 对象为权威来源（与官方 CLI `/usage` 同源）；顶层遗留 `usage` 块被忽略。修订方案与迁移决策记录见 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`，2026-12-25 实机复测原始证据见 §10。

> 文档目的：说明 Kimi `Supplier` 的数据源选择、API 接口、响应解析、5h 与月度共享额度窗口模型，以及与项目其它模块的耦合点。
> 编写日期：2026-07-19；最近更新：2026-12-25（取消 weekly、接入 monthly）
> 实现源码：
> - `APIUsageStatus/Suppliers/KimiSupplier.swift`
> - `APIUsageStatus/Suppliers/KimiResponseParser.swift`

---

## 1. 结论先行

| 维度 | 说明 |
|------|------|
| 数据源 | 远端 HTTPS API（`api.kimi.com/coding/v1/usages`，即 Kimi Code CLI `/usage` 面板的后端端点） |
| 认证方式 | Bearer Token（Kimi Code Console 创建的 API Key，存 Keychain） |
| 监控粒度 | 固定 group `kimi` 下的**可选窗口**：5h 滚动限流（`key = "kimi"`）+ 月度共享额度（`key = "kimi:monthly"`）；**不提供 weekly 指标** |
| 配额类型 | 周期配额型（已用百分比 `%.1f` + `<key>:end_time` 倒计时） |
| 未跟踪/缺失语义 | `limit_month_total` 整块缺失 → `kimi:monthly:unlimited = "true"`（卡片 `∞ unlimited` + flowing glow、菜单栏 `∞`），不阻断 5h；5h 数据源全缺 → `kimi = "0.0"`、`kimi:status = "0"` 并保留上次未过期倒计时 |
| 存量迁移 | `PersistenceService.loadInstances()` 调用 `KimiSupplier.sanitizedMetrics` 幂等移除存量 `kimi:weekly_percent` 并原子回写，不改变 `schema_version`（仍为 2） |

**数据源选型与演进**：
- 官方帮助文档《如何查看 Kimi API 余额和用量》指向的是 `api.moonshot.cn/v1/users/me/balance` —— 那是**开放平台按量付费账户**的余额（available/voucher/cash 三个金额），与会员套餐用量是两个产品，未采用。
- `kimi` CLI **没有** `usage` 子命令；`/usage` 是 TUI 内斜杠命令面板，数据来自真实 HTTP 端点 `GET https://api.kimi.com/coding/v1/usages`。
- **2026-12-25 起**：官方取消周限额（见官方文档链接 §10.1），CLI `/usage` 改为展示 `5h limit`（`usages.limit_5h`）与 `Monthly limit`（`usages.limit_month_total`），周行数据源 `limit_7d` 在实测响应中不再返回。因此本 App 同样以 `usages` 为主数据源，不再读取遗留顶层 `usage`。

---

## 2. 模块组成

```
Suppliers/
├── Supplier.swift               # Supplier 协议 + Provider 枚举（.kimi）
├── KimiSupplier.swift           # HTTP 请求、metric 选项与存量清洗纯函数、失败白名单摘要日志
├── KimiResponseParser.swift     # 5h / monthly rawData 解析 + diagnosticSummary 脱敏摘要
└── SupplierRegistry.swift       # Provider → Supplier 的工厂映射
```

**职责分层**：Supplier 只拼装 `Endpoint`、调 `NetworkClient.request`（自动注入 `Authorization: Bearer <apiKey>`）并负责失败脱敏日志与 Kimi 指标规则；Parser 只做 JSON → `SupplierResponse` 与纯函数诊断摘要。存量持久化 metric 的清理规则放在 `KimiSupplier.sanitizedMetrics`，由 `PersistenceService.loadInstances()` 调用，不散落在 UI 或通用 mapper。

---

## 3. HTTP 接口

### 3.1 端点

```
GET https://api.kimi.com/coding/v1/usages
Authorization: Bearer <kimiCodeConsoleApiKey>
```

没有 query 参数、没有 body。App 固定请求 `api.kimi.com`（CLI 另有全球站 baseUrl `https://api.kimi.ai/coding/v1`，App 未切换）。该端点同时接受两种凭证（均于 2026-12-25 实测 HTTP 200 且返回完整 `usages`）：
1. **Kimi Code Console 创建的 API Key**（本实现使用；Console 地址 https://www.kimi.com/code/console）
2. `kimi login` 的 OAuth access_token（存于 `~/.kimi-code/credentials/kimi-code.json`）——App 未采用，避免与 CLI 内部存储和 refresh 流程耦合

### 3.2 响应结构（2026-12-25 现行实测）

脱敏骨架（`booster_wallet` 内真实字段更多且含 `id`/`userId`/`walletId` 等标识，此处为脱敏省略，详见 §10.2 与 §10.4）：

```json
{
  "usage": { "limit": "100", "remaining": "100", "resetTime": "2026-12-27T07:28:22.405539Z" },
  "limits": [
    { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "100", "used": "10", "remaining": "90", "resetTime": "2026-12-25T10:28:22.405539Z" } }
  ],
  "booster_wallet": { "status": "STATUS_DISABLED" },
  "usages": {
    "limit_5h": { "used_ratio": 0.1033, "reset_time": "2026-12-25T10:28:22Z" },
    "limit_month_total": { "used_ratio": 0.6183, "reset_time": "2027-01-07T00:00:00Z" },
    "limit_month_code": { "used_ratio": 0.5485, "reset_time": "2027-01-07T00:00:00Z" }
  }
}
```

实测顶层不再返回 `user` / `parallel` / `totalQuota` / `authentication` / `subType`（2026-07-19 旧响应含这些字段，存档见 §10；解析器仍对 `user.membership.level` 与 `parallel.limit` 做可选兼容）。

### 3.3 字段含义

| 字段 | 说明 |
|------|------|
| `usages.limit_5h` | **5h 滚动窗口首选数据源**：`used_ratio` 为 0–1 比例的 JSON number（小数精度高于 `limits[].detail` 整数刻度）；`reset_time` 为 ISO 8601（实测秒级无小数秒）。对应官方 CLI `5h limit` |
| `limits[]` | **5h 回退数据源**：当 `usages.limit_5h` 条目块缺失时，取 `window.duration == 300 && timeUnit == "TIME_UNIT_MINUTE"` 项（找不到时兜底首条）。`detail.limit` / `detail.used` 为 **JSON string** 数字，`detail.used` 零值时按 proto3 省略，`detail.resetTime` 为 camelCase 且实测带 6 位小数秒 |
| `usages.limit_month_total` | **月度共享总额度已用比例**（官方 CLI `Monthly limit` 主行）：`used_ratio`（0–1 JSON number）× 100 为已用百分比；`reset_time` 为按订阅周期刷新的重置时刻（连续包月每周期 30 天，非自然月） |
| `usages.limit_month_code` | 月度总额度中由 Kimi Code 贡献的消耗占比（`monthTotal` 的构成明细，`monthTotal - monthCode` 为其它 Kimi 功能消耗占比）；**不是独立月度上限，本 App 不作为独立指标展示** |
| `usage`（顶层单数） | **服务端遗留兼容块，本 App 完全忽略**：实测 `remaining` 恒 100 且 `resetTime` 与真实月重置时间不符；即使 `limit` 非数值也不读取、不报错、不发射 weekly 键 |
| `booster_wallet` | **加油包（Extra Usage）钱包**：`monthlyChargeLimit`/`monthlyUsed` 是加油包人民币消费上限/已花金额，不是月度共享配额；含用户与钱包标识，本 App 配额解析完全忽略 |
| `user.membership.level` / `parallel.limit` | 可选调试信息字段（若响应仍返回则写入 `kimi:membership` / `kimi:parallel_limit`，缺失不报错） |

**关键设计点**：
- **5h 百分比**：有 `limit_5h` 块时用 `used_ratio * 100`；回退 `detail` 时用 `used / limit * 100`（`limit ≤ 0` 时记 0%）。统一格式化为 `"%.1f"`，剩余百分比为 `100 - percent` 格式化。
- **月度百分比**：`used_ratio * 100`，clamp 到 `0...100` 后 `"%.1f"` 格式化（与 App 既有风格一致，不采用 CLI 的 `ceil` 取整）。
- **end_time 解析**：统一走 `parseISO8601ToMs`（同时支持带小数秒与无小数秒 ISO 8601）。5h 优先 `limit_5h.reset_time`，无效/缺失时回退 `detail.resetTime`；月度用 `limit_month_total.reset_time`。
- **独立继承策略**：5h 最终仍拿不到正 epoch ms（或 5h 数据源全缺）时写 `kimi:end_time = "0"` 并声明 `metricCycleEndPolicies["kimi"] = .retainPreviousIfResponseMissing`；月度 `reset_time` 无效或 `limit_month_total` 整块缺失时写 `kimi:monthly:end_time = "0"` 并声明 `metricCycleEndPolicies["kimi:monthly"] = .retainPreviousIfResponseMissing`。**policy 字典键是完整 `MetricConfig.key`（`"kimi"` / `"kimi:monthly"`），两个窗口的 policy 互不污染。** 详细 mapper contract 见 `docs/ARCHITECTURE.md` §2.8。

---

## 4. 解析后的 `rawData` 契约

固定 group = `kimi`，继续使用通用 quota 键约定，因此 `RefreshService` / `SlotViewData` / 菜单栏渲染复用通用路径：

| 键 | 值 | 消费方 |
|----|----|--------|
| `kimi` | 5h 已用百分比（`"%.1f"`） | `MetricConfig(key: "kimi", group: "kimi", window: "5h")` 的主值 |
| `kimi:status` | `"1"` = 5h 块存在（`limit_5h` 或回退 `detail`），`"0"` = 无 | 调试 |
| `kimi:remaining` | 5h 剩余百分比（`"%.1f"`） | 调试/详情 |
| `kimi:end_time` | 5h 生效重置时间的 epoch 毫秒（无则 `"0"`） | `RefreshService` 按 `<key>:end_time` → `cycleEndTime` |
| `kimi:monthly` | 月度共享额度已用百分比（`"%.1f"`） | `MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly")` 的主值 |
| `kimi:monthly:end_time` | 月度 `reset_time` 的 epoch 毫秒（无则 `"0"`） | `RefreshService` 按 `<key>:end_time` → `cycleEndTime` |
| `kimi:monthly:unlimited` | `"true"` / `"false"`：`limit_month_total` 整块缺失时 `"true"`，块存在时 `"false"` | `RefreshService` 通用 `<key>:unlimited` 读取 → `isUnlimited` |
| `kimi:monthly:remaining` | 月度剩余百分比（`"%.1f"`） | 调试（mapper 不依赖） |
| `kimi:membership` | 会员等级字符串（可选，响应含 `user.membership.level` 时写入） | 调试 |
| `kimi:parallel_limit` | 并发上限（可选，响应含 `parallel.limit` 时写入） | 调试 |

**不再发射的键**：`kimi:weekly_percent`、`kimi:weekly_status`、`kimi:weekly_remaining`、`kimi:weekly_percent:end_time` 已彻底移除。

**严格性与容错规则**：
- `used_ratio`（用于 `limit_5h` 与 `limit_month_total`）：**键缺失按 0**（兼容 proto3 零值省略；数值类型接受 JSON number，并容错数值字符串但拒绝 NaN/Infinity 非有限数）；**存在但为 `null`（`NSNull`）、JSON 布尔值（`true`/`false`，反序列化为 `CFBoolean`）或其它非数值 → 抛 `RefreshError.parsingError`**。注意：`numericDouble` 在数值转换前先通过 `CFGetTypeID == CFBooleanGetTypeID()` 拒绝布尔桥接（否则 `true as? Double` 会得 `1.0`），同样作用于诊断摘要（布尔在摘要里显示 `non_num`）。`limit_5h` 块存在但 `used_ratio` 非法时直接抛错，**不静默回退 `limits` 掩盖字段损坏**（只有 `limit_5h` 块整体缺失才回退 `limits[]`）。
- `limit` / `used`（仅在回退 `limits[].detail` 时读取）：`limit` 缺失、布尔或非数值抛 `parsingError`；`used` 键缺失按 0（proto3 省略语义，2026-08 生产实证），存在但布尔、非数值或 `null` 抛 `parsingError`。
- **错误文案脱敏**：`numericValue` 抛出的 `parsingError` 只包含字段名与 `type(of:)` 类型名（如 `String` / `NSNull`），**不回显非数值字段的原始字符串值**，防止异常值经 `error` 的 `.public` 插值进入系统日志。
- **块级缺失 vs 字段损坏**：`limit_5h` 与回退 `detail` 同时缺失 → 5h 报 `0.0` / `status="0"` 并声明 retain 策略；`limit_month_total` 整块缺失 → `unlimited="true"` + `0.0` 并声明 retain 策略，均**不抛错**（避免未勾选该窗口的用户整次刷新失败，或把无月度池账号误判为故障）。

---

## 5. 与 `Supplier` 协议的对应

`KimiSupplier.fetchUsage(apiKey:)` 请求固定 `Endpoint.get(url: https://api.kimi.com/coding/v1/usages)`（`exposesFailureBodyInLog` 保持默认 `false`），调用 `KimiResponseParser().parse(response)` 返回 `SupplierResponse`。解析失败时只输出白名单数值摘要 `body_summary`（见 §10.4）。

实例可选窗口由 `KimiSupplier.metricOptions` 唯一定义（编辑器 `InstanceEditorView.kimiMetricOptions` 直接引用）：

```swift
MetricConfig(key: "kimi", group: "kimi", window: "5h", displayInMenuBar: true)
MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly", displayInMenuBar: true)
```

- 新建实例默认两个窗口都选中（与官方 CLI `/usage` 展示 `5h limit` + `Monthly limit` 一致），各自可在编辑器勾选/取消，并分别配置 2–3 位菜单栏短名（`metricShortNameField` 按 `(group, window)` 匹配；因只有一个 monthly 指标，`window = "monthly"` 不会撞车）。Kimi 窗口显示名为 `5-Hour Window` 与 `Monthly Window`。
- **存量迁移（`KimiSupplier.sanitizedMetrics`，M1 策略）**：
  - 只移除 `key == "kimi:weekly_percent"` 或 `window == "weekly"` 的条目，其余 metric 的 `key/group/window/shortName/displayInMenuBar` 和顺序完全保留，**不自动给老实例添加 monthly**（用户可在编辑器手动勾选 Monthly Window）。
  - 若输入非空但移除 weekly 后变空（老实例只勾了 weekly），兜底返回默认 5h 指标，避免渲染空壳槽位。
  - 若输入本身已是空数组 `[]`（用户在编辑器有意取消全部指标以暂停跟踪，issue #20 语义），保持 `[]` 不变。
  - 旧键字面量只在 `KimiSupplier.legacyWeeklyMetricKey` 一处定义，测试引用该常量。

---

## 6. 上层消费路径

```
PersistenceService.loadInstances()
   ↓ 对 provider == "kimi" 的实例调用 KimiSupplier.sanitizedMetrics，移除存量 weekly
     有变更则原子写回 instances.json（schema_version 保持 2），AppStateProxy 与 SettingsViewModel 共用此基线
   ↓
RefreshService
   ↓ SupplierRegistry.getSupplier(for: .kimi) → KimiSupplier
   ↓ supplier.fetchUsage(apiKey:) → SupplierResponse
   ↓ mapInstanceToSlotData 按清洗后的 instance.metrics 遍历（通用 quota 路径）
        - 主值 percent 来自 response.value(forDimension: key)，缺省 "0"
        - end_time 解析 <key>:end_time（正整数 ms）；缺失且 metricCycleEndPolicies[key] == .retainPreviousIfResponseMissing
          时按 key/group/window 匹配 previousSlot 未过期 cycleEndTime 继承
        - isUnlimited：window=="weekly" 且 group!=nil 读 <group>:weekly_status（Kimi 已无此分支 metric）；
          其余 metric 统一读 <key>:unlimited == "true"（Kimi monthly 走这里）
        - displayUsage/displayLimit：Kimi 非 Copilot 分支，displayLimit = ""（只显示百分比）
   ↓ MetricSnapshot 列表（5h 和/或 monthly） → SlotViewData
   ↓ UsageCardView
        - 单指标（metricSnapshots.count <= 1）：quotaContent；showsUnlimitedQuotaBar（非 weekly、slot.weekly==nil 且 isUnlimited==true）时渲染 "∞ unlimited" + FlowingGlowBar（与多指标 metricRow 一致），否则画百分比进度条；标签取 quotaWindowLabel（Kimi 按 window 返回 "5h"/"Monthly"）。weekly 指标不走此分支，统一由下方 weeklySection 渲染，防止双 glow bar
        - 多指标（>1）：flatMetricContent（非 MiniMax 不分组），metricLabel 显示 "5h"/"Monthly"，
          排序按 windowSortOrder（5h 在前，monthly 在后），isUnlimited 行显示 "∞ unlimited" + FlowingGlowBar
   ↓ MenuBarIconRenderer.expandToMetricSlots（每个 displayInMenuBar 的 snapshot 一个独立槽位，isUnlimited 显示 ∞）
```

**关键耦合点**：
- `Views/UsageCardView.swift`：
  - `providerURL`：`.kimi` → `https://www.kimi.com/membership/subscription?tab=quota`（官方订阅配额页，可直接查看月度共享额度用量，URL 不变）
  - `quotaWindowLabel`：新增 `.kimi` 分支（`5h` → `"5h"`，`monthly` → `"Monthly"`），修复单指标卡片左标签空白
  - `metricLabel` / `windowSortOrder`：复用既有 `"monthly"` 分支，零改动
- `Views/InstanceEditorView.swift`：`kimiMetricOptions`（引用 `KimiSupplier.metricOptions`）、`kimiWindowDisplayName`、`loadExistingData()` 与 `makeInstance()` 的 `.kimi` 清洗兜底（防止编辑器直接收到未清洗旧实例时把废弃键写回）
- `Services/RefreshService.swift`：仅 `isUnlimited` 分支通用化为非分组 weekly 统一读 `<key>:unlimited`（Copilot 行为不变，OpenCode 不写该键仍为 `false`）；其它 mapper 逻辑不变
- `Extensions/Provider+Icon.swift`：`moon.stars`（不变）
- 凭据存储：`KeychainService`（`kSecClassInternetPassword`，server = `"APIUsageStatus"`，account = `api_key_ref`），不变
- `LimitRolloverDetector`：只判断 `window != nil` 与 `cycleRemainingSeconds` 跳升，月度重置天然支持；`NotificationManager` 翻转通知 label 用 `window`（monthly 显示 `monthly: xx% used`，与 OpenCode monthly 一致）

---

## 7. 错误处理

| 错误来源 | 抛出 | 映射与日志行为 |
|---------|------|------|
| JSON 解析失败（非 JSON 对象） | `RefreshError.parsingError("Invalid JSON from Kimi API")` | UI 显示解析失败并保留旧缓存；失败日志 `body_summary` 为 `<non-json bytes=N>`，不输出原始报文 |
| 回退 `detail` 的 `limit` 缺失/非数值，或 `detail.used` 非数值/`null` | `RefreshError.parsingError(...)`（含字段名与类型，不含原始值） | UI 显示解析失败；公开日志只打 `body_summary` 纯数值摘要 |
| `limit_5h` 或 `limit_month_total` 块存在但 `used_ratio` 为 `null`/非数值/非有限数 | `RefreshError.parsingError(...)`（不回显值） | 同上；整块缺失不抛错 |
| 回退 `detail.used` 或块内 `used_ratio` **键缺失** | **不抛错**，按 0 处理 | 正常展示 0%（`unlimited` 由块是否存在决定，见 §4） |
| `limit_month_total` 整块缺失（即使 `usages` 其它字段在或 `usages` 整体缺失） | **不抛错** | `kimi:monthly = "0.0"`、`unlimited="true"`（UI 显示无限样式）、`end_time="0"` + 声明 `kimi:monthly` retain 策略；5h 照常刷新 |
| 5h 数据源（`limit_5h` 与 `limits[]`）全缺 | **不抛错** | 5h 报 `0.0`、`status="0"`、`end_time="0"` + 声明 `"kimi"` retain 策略；若 cycle-start previous slot 有未过期 5h end time 则继承倒计时 |
| `reset_time` / `resetTime` 缺失或不可解析 | **不抛错**，对应 metric 写 `end_time = "0"` 并声明各自 retain 策略（5h 先回退 `detail.resetTime`） | 通用 mapper 仅继承**同 key/group/window** 的未过期旧 `cycleEndTime`；新 percent/color/`isUnlimited` 照常来自本次响应；两窗口 policy 互不串扰 |
| 遗留顶层 `usage` 字段畸形或缺失 | **不抛错、完全忽略** | 不发射任何 weekly 键，不影响 5h/monthly |
| HTTP 非 2xx（如 401 Key 无效/过期） | `NetworkClient` 抛 `httpError(statusCode:)` | UI 按既有错误分类显示（401/403 为鉴权失败）；Kimi 未开 `exposesFailureBodyInLog`，`NetworkClient` 非 2xx `body=` 以 `.private` 记录（`log show` 显示 `<private>`） |

---

## 8. 测试覆盖

`APIUsageStatusTests/KimiResponseParserTests.swift` — 覆盖：

- 2026-12-25 实测脱敏响应正常解析：5h 优先 `limit_5h` 小数比例（`0.1033 → "10.3"`）、monthly `limit_month_total`（`0.6183 → "61.8"`）、epoch ms `end_time`、不发射任何 `weekly` 键
- 遗留 `usage` 即使 `limit`/`used`/`resetTime` 畸形也被忽略不抛错
- `limit_5h` 缺失时回退 `limits[]` 300 分钟定位（乱序数组优先 300 分钟、未知窗口兜底首条）、`detail` 中 `used` 省略按 0；`limit_5h.reset_time` 无效时回退 `detail.resetTime`，两者均无效才写 `"0"` 并声明 `"kimi"` policy
- monthly 比例 clamp（负值→0、>1→100）、块内 `used_ratio` 缺失按 0（块存在故 `unlimited="false"`）、空对象 `{}` 写 `end_time="0"` + monthly policy、`limit_month_total` 整块缺失 → `unlimited="true"` 不抛错且不影响 5h
- JSON number 与数值字符串 `used_ratio` 容错；可选 `user.membership.level` / `parallel.limit` 存在时仍写入
- 5h 与 monthly 的不可解析 `reset_time` 只声明各自的 retain policy，互不污染
- 严格性：回退 `detail.limit` 缺失/非数值、`detail.used` 非数值、`used_ratio` 为 `"abc"`/`null`/`"nan"`、非法 JSON 均抛 `parsingError`；非数值 `used_ratio` 错误描述不包含原始哨兵字符串
- `diagnosticSummary` 白名单脱敏：与固定格式完全相等、含 `user`/`booster_wallet` 哨兵标识零泄露、`used_ratio` 为哨兵字符串或 `reset_time` 含哨兵时只输出 `non_num`/`invalid` 标签不回显原文、非 JSON 输入只输出 `<non-json bytes=N>`、输出长度 ≤ 512；旧 fixture 中历史真实 `userId` 已清理

`APIUsageStatusTests/RefreshServiceMappingTests.swift`：
- 通用 `isUnlimited`：Kimi monthly `<key>:unlimited` 为 `"true"`/`"false"`/缺键映射正确；`window=="weekly"` 且 `group==nil` 落到通用 `<key>:unlimited` 分支；MiniMax `<group>:weekly_status` 与 Copilot 既有测试不变
- `kimi:monthly` 与 `kimi`（5h）不同 metric identity 不互借 end time；5h 非法 `end_time` 不影响 monthly；monthly `end_time="0"` + `"kimi:monthly"` retain policy 端到端继承同 metric 旧时间，previous slot 无 monthly 时不借 5h 时间

`APIUsageStatusTests/PersistenceServiceTests.swift`（使用注入的独立临时 `directory`，不触碰真实 Application Support）：
- `loadInstances()` 移除存量 Kimi weekly 并原子写盘，`schema_version` 保持 2，settings 不变，MiniMax / OpenCode weekly 完全保留
- 已干净的 `instances.json` 二次加载结果一致且**不重写文件**（mtime 不变）
- `KimiSupplier.sanitizedMetrics` 纯函数与持久化集成：只勾 weekly 的非空实例清洗后兜底为默认 5h；原本 `metrics == []` 的暂停实例保持空数组
- `schema_version: 1` 的 Kimi legacy weekly `dimension` 经 v1 迁移 + 清洗后落盘为 v2 且只含 5h

`APIUsageStatusTests/InstanceEditorViewValidationTests.swift`：
- `KimiSupplier.metricOptions` 只含 `5h` 与 `monthly`（无 weekly），作为新实例默认选项满足表单可保存校验
- 编辑器加载/保存共用的 `sanitizedMetrics` 移除 weekly 并保留 5h `shortName`

PR #27 评审修复补充覆盖：
- `KimiResponseParserTests`：`used_ratio` / `detail.used` / `detail.limit` 为 JSON `true`/`false` 时均抛 `parsingError`（不会解析成 100%/0%，也不会回退 `limits`）；`diagnosticSummary` 对布尔值输出 `non_num` 而非 `ratio=1`；契约键固定为 `kimi:monthly:remaining`（断言该键存在且旧的下划线误写形式为 nil）
- `UsageCardViewTests`：经真实 parser + `RefreshService.mapInstanceToSlotData` 验证 monthly-only 且 `limit_month_total` 缺失时 `UsageCardView.showsUnlimitedQuotaBar == true`（走 `∞ unlimited` + `FlowingGlowBar` 分支，标签 `"Monthly"`），与菜单栏 `∞` 一致；有限 monthly / 仅 5h / 多指标场景不触发该单指标分支
- 第二轮评审补充：weekly-only 快照（含真实 mapper 映射 MiniMax `weekly_status=3` 无限套餐场景与 `isUnlimited=true/false` 纯分支断言）在 `slot.weekly != nil` 时 `showsUnlimitedQuotaBar == false`，glow bar 只由下方 `weeklySection` 绘制一次（不会出现顶部误标 `5h` 的第二条 glow bar），同时确认非 weekly 的 monthly-only 未跟踪仍为 true

---

## 9. 风险点

| 风险 | 影响 | 缓解 |
|------|------|------|
| `/usages` 端点未出现在公开 API 文档（CLI 面板后端） | 端点或字段再次改版 | 5h 有 `limit_5h` + `limits[]` 双路径回退；`limit_month_total` 整块缺失走 `unlimited` 不连累 5h；字段存在但类型/数值非法严格抛 `parsingError`（错误文案与日志摘要不回显原值），刷新失败走既有缓存保留机制而非显示假数据 |
| Console API Key 鉴权策略变化 | 401/403 鉴权失败 | 2026-12-25 已实测 Console Key 对 `usages` 返回 200；若未来收紧，UI 按既有鉴权失败提示引导到 Console 重建 Key；非 2xx body 以 `.private` 记录防泄露 |
| `booster_wallet` 等含标识字段留在 2xx 响应中 | 原始 body 日志泄露用户/钱包标识 | 已从设计上禁止输出原始 body：解析失败只打 `diagnosticSummary`（白名单数值+固定标签），非 2xx body 走 `.private`；文档与测试 fixture 脱敏规则见 `AGENTS.md` §8 |
| 月初 `used_ratio` 零值被省略（若上游改 proto3 序列化） | 误判无月度上限 | 块存在时 `used_ratio` 键缺失按 0 且 `unlimited="false"`（只有整块 `limit_month_total` 缺失才标 `unlimited="true"`），月初零消耗不会误显示成无限 |
| 用户降级回旧版本 App | 旧版重新读取遗留 `usage` 显示假 weekly 条，且旧版仍有 `.public` body 日志 | 磁盘 schema 未变（仍为 2），配置不损坏；升级说明建议避免在修复前降级或按旧版 `body=` 日志外贴内容 |

---

## 10. 2026-12-25 实机复测与配额契约证据（历史验证存档，已据此完成适配）

> 本节为 **2026-12-25 实机验证事实存档**，对应 issue #26 待办第 1 项。上述 §§1–9 已按此证据完成代码适配；完整修订方案与决策记录见 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`。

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

### 10.4 失败诊断日志的隐私脱敏（2026-12-25 发现并已完成代码修复）

- **历史风险实证**：新版响应的 `booster_wallet` 块内包含真实 `userId`、钱包 `id`、`balance.id` 等账号/钱包标识（§10 示例为突出结构已省略这些字段，**并非服务端不返回**）。实测原始 body 中 `booster_wallet` 起始于第 250 字符、`userId` 位于第 312 字符，均落在 `Data.utf8Preview()` 的前 512 字符窗口内。在修复前，`KimiSupplier` 曾将解析失败的 2xx body 前 512 字符以 `privacy: .public` 写入系统日志，旧调查文档也曾指引用户原样外贴 `body=`。
- **现行实现（已生效）**：
  1. **解析失败日志只打白名单摘要**：`KimiSupplier` catch 块改为输出 `body_summary=\(KimiResponseParser.diagnosticSummary(from: response), privacy: .public)`。摘要仅含固定标签、0/1 布尔位（`flags=[usages:...,limits:...,legacy_usage:...,booster:...]`）、格式化数值（`used_ratio`、`limit`/`used`）与解析后的 epoch ms 整数，以及固定状态标签 `missing` / `non_num` / `invalid`；**不回显任何来自响应的字符串原文或任意键名**（非 JSON 输入只返回 `<non-json bytes=N>`），因此即使新增含标识字段也无法泄漏 PII，且输出远短于 512 字符。
  2. **收回 Kimi 非 2xx `.public` 豁免**：`KimiSupplier` 的 `Endpoint` 不再设置 `exposesFailureBodyInLog: true`（使用默认 `false`）。`NetworkClient` 非 2xx 的 `body=` 以 `.private` 记录（普通 `log show` 显示 `<private>`，需本机授权 `--private` 才能查看）。
  3. **错误文案不回显值**：`KimiResponseParser.numericValue` 的 `Non-numeric value` 错误只带字段名与 `type(of:)`，不拼原始 `value`，避免经 `error` 的 `.public` 插值外泄。
- **文档与引用规则**：任何文档、issue 评论、测试 fixture 引用响应或日志时，一律省略 `user` / `booster_wallet` 内的标识值（或写 `"..."`），禁止把历史版本输出的未脱敏 `body=` 原样贴到公开 issue（长期规范见 `AGENTS.md` §8 与计划 §7.8）。
