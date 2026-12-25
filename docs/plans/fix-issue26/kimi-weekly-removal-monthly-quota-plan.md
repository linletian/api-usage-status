# Kimi 取消 weekly 限额与 monthly 限额适配 — 问题分析与项目修订计划

> 编写日期：2026-12-25
> 文档位置：`docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`
> 当前状态：**已实施（代码、测试与主文档已在同一原子实现提交中同步落地）**。前置设计/脱敏计划独立原子提交为 `4ad1431`，实施按方案 A 合并为一个原子 commit。最终采纳默认决策：**D1 = M1**（存量只删 weekly，不自动给老实例加 monthly；非空删空兜底 5h，原空数组保持暂停）、**D2 = `limit_month_total`**、**D3 = 采纳**（5h 优先 `limit_5h`、回退 `limits[]`）、**D4 = L1**（白名单纯数值摘要 `body_summary` + 关闭 Kimi `exposesFailureBodyInLog` + `numericValue` 不回显值）。另落地测试隔离补充（§5.10：`AppDelegate` XCTest 守卫、`SettingsViewModelTrackingToggleTests` 临时目录注入）。
> 验证结果（2026-12-25）：全量无删减 `xcodebuild test`（在 `/tmp` 非 iCloud 路径复制源码全新构建，`CODE_SIGNING_ALLOWED=NO`）**418 tests，0 failures，TEST SUCCEEDED**（首轮实现为 413 tests；PR #27 评审修复新增 5 个回归用例后全量无删减复测为 418 tests，含全部既有 Golden Master 快照原基准匹配）；`Release` 构建 `BUILD SUCCEEDED` 且 ad-hoc 签名验证通过（未部署 `/Applications`）；全量测试前后用户真实 `instances.json` SHA256 完全一致；§7.7 `git grep` 与 §7.8 脱敏脚本均通过（详见 §7.8 D）。本机 iCloud `Documents` 内直接跑快照测试的环境性 `open()` 阻塞说明见 §5.10 与 `AGENTS.md` §5。
> 关联 Issue：仓库 `linletian/api-usage-status` 中 **不存在 #28**（API 返回 404）；与本任务完全对应的现存 issue 为 **[#26 Kimi：官方已取消周限额，weekly 指标需复核](https://github.com/linletian/api-usage-status/issues/26)**。
> 分支信息：本地分支已由 `fix/fix-issue28` 重命名为 **`fix/fix-issue26`**（未推送远端）；当前 worktree 目录路径仍为 `.../api-usage-status-myworktree/fix-fix-issue28`（目录名未改）。
> 相关文档：`docs/provider-interfaces/kimi.md` §10（2026-12-25 实机复测契约记录）、`docs/ARCHITECTURE.md` §2.1 / §2.8 / §2.9 / §3.1 / §3.2、`docs/PRD.md` §3.3 / §3.5 / §3.8 / 附录 E（已新增）。

---

## 1. Issue 核查结论

1. `gh issue view 28` 与 REST `GET /repos/linletian/api-usage-status/issues/28` 均返回 **404 Not Found**。
   - 远端当前 open/closed issue 仅有 #18、#19、#20、#25、#26；PR 最大编号为 #24（issue 与 PR 共用编号，#27、#28 均不存在）。
   - `linletian` 名下其它仓库的 #28 与本项目无关（`linletian/myworktree` 的 #28 是 xterm.js 升级 PR；`linletian/oh-my-opendsh` 的 #28 是 compat-probe issue）。
2. 本任务对应的实际 issue 是 **#26**（2026-12-25 创建，OPEN）：指出官方已取消周限额、仅保留滚动 5h 窗口、另受月度共享额度池限制，并列出了待实机验证事项。本计划完成了 #26 待办第 1 项（实机抓取）和第 2 项的方案制定，且结论已被实机数据证实。
3. 本地分支原名 `fix/fix-issue28`，现已按核对结果重命名为 `fix/fix-issue26`；后续 commit 与 PR 标题关联 `Fixes #26` / `Closes #26` 即可对应真实 issue（推送远端用新分支名 `origin fix/fix-issue26`）。

---

## 2. 问题分析

### 2.1 官方产品规则（2026-12-25 在线抓取确认）

来源：
- [Kimi Code 会员权益（英文）](https://www.kimi.com/code/docs/en/kimi-code/membership.html) / [中文](https://www.kimi.com/code/docs/kimi-code/membership.html)
- [Kimi 会员额度更新与使用规则](https://www.kimi.com/help/membership/membership-update-rules)
- [Kimi 会员订阅服务权益介绍](https://www.kimi.com/help/membership/membership-overview)

规则要点：
1. **新老套餐均取消每周额度限制**，仅保留**每 5 小时滚动频率窗口**。
2. **所有会员与 Kimi 会员计划共享月度总额度池**（Agent、深度研究、Kimi Code、Kimi Work 等共用，按实际 token 消耗扣除）。月总额度达到上限时，Kimi Code 额度冻结，需等月额度重置、升级订阅或开启加油包（Extra Usage）兜底。
3. **月度额度按「订阅周期」按月刷新，与自然月无关**；连续包月每个周期为 30 天，未用完不结转。
4. 加油包是独立的人民币计费钱包（余额不过期、先扣订阅限时额度再扣加油包），**不要与月度订阅共享额度池混淆**。

### 2.2 当前 App 实现与暴露的问题

当前代码仍按「5h + weekly 双窗口」建模：
- `KimiSupplier` 请求 `GET https://api.kimi.com/coding/v1/usages`，`KimiResponseParser` 把**顶层 `usage` 块**映射为 `kimi:weekly_percent` / `kimi:weekly_status` / `kimi:weekly_remaining` / `kimi:weekly_percent:end_time`，把 `limits[]` 中 300 分钟项映射为 `kimi` 等 5h 键。
- `InstanceEditorView.kimiMetricOptions`（`InstanceEditorView.swift:341`）固定提供 `5h` 与 `weekly` 两个选项，新建实例默认全选。
- `instances.json` 中存量 Kimi 实例已持久化 weekly `MetricConfig`。本机实际持久化数据即为：
  `{"key":"kimi:weekly_percent","group":"kimi","window":"weekly","short_name":"KMW","display_in_menu_bar":true}`。

由此产生两个层面的错误：
- **语义错误**：官方已无周限额，App 仍展示「Weekly」窗口。
- **数据错误（实机证实）**：服务端虽然仍返回顶层 `usage` 块，但它**不是月额度，也不再代表真实周消耗**（见 §2.3）。继续展示它会长期显示一条虚假的 `0.0%`（剩余 100%）进度条，并配一个与真实月重置时间不符的倒计时。

### 2.3 实机抓取证据（2026-12-25，已完成 issue #26 待办 1）

用本机两种凭证分别请求 `GET https://api.kimi.com/coding/v1/usages`（请求头仅 `Authorization: Bearer …` 与 `Accept: application/json`）：

| 凭证类型 | HTTP 状态 | 响应顶层键 | 与另一凭证的结构差异 |
|---|---|---|---|
| Kimi CLI OAuth `access_token` | 200 | `usage`、`limits`、`booster_wallet`、`usages` | 仅配额数值微小时间差，结构一致 |
| App 实际使用的 Kimi Code Console API Key（Keychain 读取） | 200 | `usage`、`limits`、`booster_wallet`、`usages` | 同上 |

结论：**App 现有的 Console API Key 无需任何鉴权改动即可拿到月度字段。**

脱敏后的关键响应（省略 `booster_wallet` 内的钱包/用户 UUID，仅保留字段形态）：

```json
{
  "usage": {
    "limit": "100",
    "remaining": "100",
    "resetTime": "2026-12-27T07:28:22.405539Z"
  },
  "limits": [
    {
      "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": {
        "limit": "100",
        "used": "10",
        "remaining": "90",
        "resetTime": "2026-12-25T10:28:22.405539Z"
      }
    }
  ],
  "booster_wallet": {
    "status": "STATUS_DISABLED",
    "monthlyChargeLimit": { "currency": "CNY", "priceInCents": "10000" },
    "monthlyUsed": { "currency": "CNY", "priceInCents": "0" },
    "balance": { "type": "BOOSTER", "unit": "UNIT_CURRENCY" }
  },
  "usages": {
    "limit_5h": {
      "used_ratio": 0.1033,
      "reset_time": "2026-12-25T10:28:22Z"
    },
    "limit_month_total": {
      "used_ratio": 0.6183,
      "reset_time": "2027-01-07T00:00:00Z"
    },
    "limit_month_code": {
      "used_ratio": 0.5485,
      "reset_time": "2027-01-07T00:00:00Z"
    }
  }
}
```

逐项事实（抓取时刻约为 `2026-12-25T06:42:19Z`）：

1. **`usage` 是遗留兼容字段，既不能当周限额，也不是月度额度**：
   - `limit=100, remaining=100` 且 `used` 省略（按 proto3 零值省略规则即 `used=0`），但同一时刻 `limit_5h.used_ratio=0.1033`、月度已用 `0.6183` —— 它并没有记录真实消耗。
   - `usage.resetTime = 2026-12-27T07:28:22Z`，距抓取仅约 **48.77 小时**，而月度 `reset_time = 2027-01-07T00:00:00Z`（距今约 12.72 天）。两者相差约 10.7 天，彻底排除「`usage` 被复用为月度共享额度」的假设（issue #26 中列出的四种假设之一被否定）。
2. **新权威配额对象是顶层 `usages`（复数，snake_case 键）**：
   - 键为 `limit_5h`、`limit_month_total`、`limit_month_code`；**`limit_7d`（周窗口）未出现**。
   - 每个条目含 `used_ratio`（JSON number，0–1 小数比例）与 `reset_time`（ISO 8601 字符串，实测为秒级精度无小数秒）。
   - 对比 5h 精度：旧 `limits[].detail` 的 `used/limit = 10/100 = 10.0%` 是整数刻度，而 `usages.limit_5h.used_ratio = 0.1033`（10.33%）更精确。
   - `reset_time` 精度差异：旧 `limits` 的 `resetTime` 带 6 位小数秒（`…:22.405539Z`），`usages.limit_5h.reset_time` 截断到秒（`…:22Z`），epoch 毫秒分别为 `1798194502405` 与 `1798194502000`（差约 405 ms，对分钟级倒计时不影响）。
3. **响应顶层不再出现 `user` / `parallel` / `totalQuota` / `authentication` / `subType`**：
   - 现有 parser 对这些信息字段使用 `if let` 可选读取，不会抛错，只是不再写入 `kimi:membership` 和 `kimi:parallel_limit`。文档与测试 fixture 需按新顶层结构更新。
4. **`booster_wallet`（注意服务端返回的是 snake_case 键名）属于加油包**：
   - 其中 `monthlyChargeLimit` / `monthlyUsed` 是「加油包每月消费上限 / 本月已消费金额」（人民币分 `priceInCents`），不是会员月度共享额度。本期不把加油包做成配额槽位。

### 2.4 官方 CLI `/usage` 源码交叉验证（确认 `limit_month_total` vs `limit_month_code` 语义）

对本机最新 Kimi CLI（`~/.kimi-code/bin/kimi`，2026-12-25 更新）内嵌的打包源码核查（`packages/account/src/managed-usage.ts` 与 `src/utils/usage/usage-format.ts`）：

- 请求端点同样是 `${baseUrl}/usages`（默认 baseUrl = `https://api.kimi.com/coding/v1`），认证同为 `Authorization: Bearer <token>` + `Accept: application/json`。
- 官方解析函数：
  ```js
  limit5h: parseQuotaEntry(raw["limit_5h"]),
  limit7d: parseQuotaEntry(raw["limit_7d"]),
  monthTotal: parseQuotaEntry(raw["limit_month_total"]),
  monthCode: parseQuotaEntry(raw["limit_month_code"])
  ```
- 官方 `/usage` 行渲染（`quotaUsageRows`）：
  ```js
  push("5h limit", quota.usages.limit5h);
  push("Weekly limit", quota.usages.limit7d);   // entry 为 undefined 时不 push —— 实机已无此键
  push("Monthly limit", quota.usages.monthTotal, monthlyBreakdown(quota));
  ```
- `monthlyBreakdown` 语义：
  ```js
  const codeRatio = safeUsageRatio(quota.usages.monthCode?.usedRatio ?? 0);
  return {
      kimiRatio: safeUsageRatio(Math.round((total.usedRatio - codeRatio) * 1e6) / 1e6),
      codeRatio
  };
  ```

由此确证：
- **`limit_month_total`（CLI 内部名 `monthTotal`）就是月度共享总额度的已用比例**，对应官方文案「月度共享额度池 / 月总额度」和 CLI 的 `Monthly limit` 行，是决定 Kimi Code 是否因月度池耗尽而冻结的总口径。
- **`limit_month_code`（`monthCode`）是总额度中由 Kimi Code 贡献的消耗占比**，不是独立于 `monthTotal` 的第二道月度上限；`monthTotal - monthCode` 是非 Code 的其它 Kimi 会员功能消耗占比。两者 `reset_time` 完全相同（实机均为 `2027-01-07T00:00:00Z`）。本机数值即 `61.83% total ≈ 54.85% Code + 6.98% 其它`（分项存在舍入/统计口径微差）。
- CLI 的百分比文本用 `ceil(ratio * 100)` 取整（`usagePercentFromRatio`）；本 App 统一采用 `String(format: "%.1f", ratio * 100)` 一位小数百分比，与现有 MiniMax / Kimi 展示风格一致。

---

## 3. Monthly 限额查询与展示：可行性结论

**结论：可以实现，且已完成实机与凭证验证。**

- **查询链路零新增**：复用现有 `KimiSupplier` 的同一个 HTTPS 请求（`GET https://api.kimi.com/coding/v1/usages`），一次请求同时返回 5h 与月度字段；无需新端点、无需 OAuth 登录/刷新流程、无子进程调用、不扩大沙箱权限、不引入第三方依赖。Console API Key 实测 HTTP 200 且包含完整月度字段。
- **推荐展示口径**：用 `usages.limit_month_total` 作为 Kimi 的 monthly 指标（标签 `Monthly`），展示已用百分比 + 月度重置倒计时（`reset_time`）。
- **上层 UI / 菜单栏 / 告警 / 翻转检测基本零改动复用**：
  - `MetricConfig.window = "monthly"` 已是既有合法值（OpenCode Go 在用）。
  - `UsageCardView.metricLabel(for:)` 已对 `"monthly"` 返回 `"Monthly"`；`windowSortOrder` 已将 `"monthly"` 排在 `"5h"`（0）之后；非 MiniMax 多指标走 `flatMetricContent`。
  - `LimitRolloverDetector` 只判断 `window != nil` 且比较 `cycleRemainingSeconds` 跳升，月度边界天然支持，无需改代码。
  - `MenuBarIconRenderer.expandToMetricSlots()` 为每个 `MetricSnapshot` 生成只含 `[snapshot]` 的展开槽位，`isUnlimited` 与 `shortName` 均按单指标独立生效（已核实 `MenuBarIconRenderer.swift:299-333` 与 `:342/:621`）。
  - 阈值告警沿用实例 `thresholds`（warning/critical 作用于所有 metric 已用百分比），月度池越接近上限越告警，符合「月度池打满即冻结」的产品语义。
- **两个已识别的 UI / 命名小坑（计划中一并处理或规避）**：
  1. **单指标卡片左标签为空**：当实例只剩 1 个 `metricSnapshot` 时，`UsageCardView` 走 `quotaContent` → `quotaSummaryRow`，`limitValue.isEmpty` 时左标签返回 `quotaWindowLabel`（`UsageCardView.swift:182-194`），而 `quotaWindowLabel` 目前没有 `.kimi` 分支返回 `""`（今天只勾选 5h 的 Kimi 实例左标签就是空白）。本次顺手补上 `.kimi` 分支（按 `slot.metricSnapshots.first?.window` 返回 `"5h"` / `"Monthly"`）。
  2. **同 group 下多个 monthly 指标会在编辑器短名逻辑里撞车**：`InstanceEditorView.metricShortName(for:window:)` 与 `setMetricShortName` 按 `(group, window)` 查找（`InstanceEditorView.swift:723-738`）。若未来同时提供「月度总额度」和「Code 月度明细」两个 `group == "kimi", window == "monthly"` 的指标，短名读写会串到第一个。**本期只暴露一个 monthly 指标（`limit_month_total`）即可完全规避**；如未来要并列展示两个月度指标，需让 `window` 区分（如 `"monthly_total"` / `"monthly_code"`）或把短名匹配改为按 `key`。

### 可选展示口径对比

| 候选口径 | 含义 | 是否推荐本期展示 |
|---|---|---|
| `usages.limit_month_total` | 月度共享总额度已用比例（官方 CLI `Monthly limit` 主行，决定月度冻结的总闸门） | **推荐（唯一默认 monthly 指标）** |
| `usages.limit_month_code` | 月度总额度中由 Kimi Code 消耗的部分（`monthTotal` 的构成明细） | 不作为独立月度上限展示；可仅在卡片说明/文档中解释，或后续按需求作明细字段 |
| `booster_wallet.monthlyUsed / monthlyChargeLimit` | 加油包本月已花金额 / 自设消费上限（人民币分，非百分比配额，且可能未开启） | 本期不做（属于计费钱包而非月度配额池） |

---

## 4. 目标指标与 `rawData` 契约（实现后生效）

> 以下仅针对 `provider == "kimi"`。**MiniMax 的 `<model>:weekly_percent` 与 OpenCode 的 `weekly` 属于各自套餐的活跃窗口，一律保留不动。**

### 4.1 移除的 Kimi weekly 契约

- `MetricConfig(key: "kimi:weekly_percent", group: "kimi", window: "weekly")` 不再由编辑器生成或默认选中，存量实例在加载时自动清理（见 §5.5）。
- `KimiResponseParser` 不再读取顶层 `usage`，也不再发射以下键：
  `kimi:weekly_percent`、`kimi:weekly_status`、`kimi:weekly_remaining`、`kimi:weekly_percent:end_time`。

### 4.2 保留的 5h 契约与可选精度增强

- 基础契约保持不变：`MetricConfig(key: "kimi", group: "kimi", window: "5h")`；rawData 继续写 `kimi`（`"%.1f"` 已用百分比）、`kimi:status`、`kimi:remaining`、`kimi:end_time`；`end_time` 无效或窗口块缺失时继续声明 `metricCycleEndPolicies["kimi"] = .retainPreviousIfResponseMissing`。
- **推荐顺手修正 5h 精度源（D3，默认采纳，可独立回退）**：优先读 `usages.limit_5h`（`used_ratio * 100`），当 `limit_5h` 条目缺失时回退现有 `limits[]` 300 分钟 `detail` 解析（`used / limit * 100`，`used` 缺省为 0）。`end_time` 同样优先 `limit_5h.reset_time`，缺失回退 `detail.resetTime`。这样 5h 与官方 CLI `/usage` 同源，消除整数刻度误差；若希望最小 diff，也可保留纯 `limits[]` 解析不动（不影响 monthly 落地）。

### 4.3 新增 monthly 契约（若采纳新增 monthly 指标展示）

- `MetricConfig`：
  `MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly", displayInMenuBar: true, shortName: nil)`
  - `key` 选 `"kimi:monthly"` 而非旧 weekly 的 `"kimi:monthly_percent"` 形式，使 `end_time` 键保持干净的 `"kimi:monthly:end_time"`（`<key>:end_time` 标准格式），避免 `"…_percent:end_time"` 双层后缀。通用 mapper 只按 `metricConfig.key` 和 `"\(key):end_time"` 查值，无需改动键解析逻辑。
  - `window: "monthly"` 直接复用 `UsageCardView` 的 `"Monthly"` 标签与排序。
  - `shortName` 默认 `nil`（回退到实例短名），用户在编辑器里可用既有 2–3 位短名输入框自定义（如 `KMM`）。
- `rawData`：
  | 键 | 值 | 说明 |
  |---|---|---|
  | `kimi:monthly` | `%.1f` 已用百分比（`used_ratio * 100`，clamp 到 0…100） | mapper 主值（`response.value(forDimension: key)`） |
  | `kimi:monthly:end_time` | `reset_time` 的 epoch 毫秒字符串；不可解析/缺失写 `"0"` | mapper 读 `"\(key):end_time"` |
  | `kimi:monthly:unlimited` | `"true"` / `"false"`（`limit_month_total` 整块缺失时写 `"true"`，存在时写 `"false"`） | 供通用 mapper 设置 `isUnlimited`（见 §5.3） |
  | `kimi:monthly:remaining` | `100 - percent` 的 `%.1f`（可选，调试用） | 与 5h `kimi:remaining` 对齐，mapper 不依赖 |
- `metricCycleEndPolicies`：
  - 当 `kimi:monthly:end_time` 解析结果 `<= 0`（含块缺失）时，声明 **`metricCycleEndPolicies["kimi:monthly"] = .retainPreviousIfResponseMissing`**。
  - **关键陷阱**：policy 字典的键必须等于完整 `MetricConfig.key`（`"kimi:monthly"`），**不能**沿用 5h 写法写成 group `"kimi"`——mapper 在 `RefreshService.swift:768` 用 `response.metricCycleEndPolicies[key]` 查找。
- `used_ratio` 严格性（对齐现有 parser 的 `limit`/`used` 原则）：
  - 条目字典存在但 `used_ratio` 键不存在 → 按 `0` 处理（兼容 proto3 零值省略风险；此时 `reset_time` 通常仍存在以佐证窗口存在）。
  - `used_ratio` 存在但为非数值、`null`（`NSNull`）→ **抛 `RefreshError.parsingError`**，绝不静默默认 0 造成「已用很多却显示 0%」的假安全。接受 `Double`/`Int`/`NSNumber`（以及数值型 `String`，对齐 CLI `ratioValue` 的容错）。
  - `reset_time` 缺失或不可解析 → 不抛错，写 `end_time = "0"` 并声明 retain 策略（沿用 Kimi 5h 的保守倒计时继承语义）。
  - `usages` 或 `limit_month_total` 整块缺失 → **不抛错**（`Supplier.fetchUsage(apiKey:)` 签名只传 key，parser 不知道当前实例有没有勾选 monthly；若为缺失 monthly 抛错，会让只勾选 5h 的用户整次刷新失败）。按「未跟踪/无月度上限」写 `0.0` + `unlimited = "true"` + `end_time = "0"` + retain 策略，对齐现有 parser 的 `"no quota tracked"` 处理哲学。

---

## 5. 代码修订方案（按文件精确到改动点）

> 全部改动复用现有文件，**无需新增 Swift 源文件、无需运行 `xcodegen generate`**（`project.yml` 对 app 和 tests 均按目录收集源码，但 `.xcodeproj` 已生成，新增文件会要求重跑 xcodegen；不新增文件可避免这一步骤与 `project.pbxproj` 变动）。

### 5.1 `APIUsageStatus/Suppliers/KimiResponseParser.swift`
1. 更新文件头 docstring：替换为 2026-12-25 实测响应结构；明确顶层 `usage` 是服务端遗留兼容字段（不再消费，其内容异常也不应影响解析结果）。
2. 删除 `// --- Weekly subscription quota (usage) ---` 整段（第 98–115 行）。
3. 5h 部分（第 57–96 行）：若采纳 D3，增加 `usages.limit_5h` 优先解析并保留 `limits[]` 回退；保留 `kimi` / `kimi:status` / `kimi:remaining` / `kimi:end_time` 键名和 5h retain 策略键 `"kimi"` 不变。若不采纳 D3，5h 代码原样不动。
4. 新增 `usages.limit_month_total` 解析段，按 §4.3 写入 monthly 键和 `metricCycleEndPolicies["kimi:monthly"]`；复用现有 `parseISO8601ToMs`、`formatPercent`，新增一个 `ratioValueOrZeroIfOmitted`（区分「键缺失 → 0」与「`NSNull`/非数值 → throw」）。
5. `kimi:membership` / `kimi:parallel_limit` 可选段保留不动（字段缺席时自然不写）。

### 5.2 `APIUsageStatus/Suppliers/KimiSupplier.swift`
1. 第 38 行日志去掉 weekly，改为类似：
   `logger.info("Kimi usage: 5h=\(result.rawData["kimi"] ?? "unknown")%, monthly=\(result.rawData["kimi:monthly"] ?? "unknown")%")`
   （若阶段 1 先独立落地且尚无 monthly，则先只打 `5h=...%`，阶段 2 再补 monthly）。
2. 在 `KimiSupplier` 中新增**纯静态**存量 metric 清洗函数（供应商规则归属 Supplier 层，避免污染通用 mapper，也无需新建文件）：
   `static func sanitizedMetrics(_ metrics: [MetricConfig]) -> [MetricConfig]`（或带 `replaceWeeklyWithMonthly: Bool` 参数以支持 §5.5 的 M1/M2 策略），供 `PersistenceService` 和编辑器共同调用，保证两处规则一致且可直接单测。
3. 旧废弃键集中在**唯一一处常量**：`static let legacyWeeklyMetricKey = "kimi:weekly_percent"`（放在 `KimiSupplier` 上）。`sanitizedMetrics` 与测试构造存量脏数据时统一引用该常量，不再散落 `"kimi:weekly_percent"` 字面量，以便 §7.7 的 `git grep` 硬检查能精确锁定唯一合法来源。

### 5.3 `APIUsageStatus/Services/RefreshService.swift`（仅一处 provider-neutral 微调）
- 第 858–867 行 `isUnlimited` 目前对非 weekly 仅在 `instance.provider == Provider.githubCopilot.rawValue` 时读取 `<key>:unlimited`。改为：
  - `if metricConfig.window == "weekly", let group = metricConfig.group`：保持原 `<group>:weekly_status ?? "1"` 判断完全不动（MiniMax 等既有行为不变）。
  - `else`：统一改为 `isUnlimited = response.value(forDimension: "\(key):unlimited") == "true"`（缺键时为 `false`）。
- 影响核对：
  - Copilot（含 `group == nil` 的 weekly fallthrough）读取的仍是同一个 `<key>:unlimited` 键，行为不变；同时**删掉了通用 mapper 里的一个 `Provider.githubCopilot` 字面判断**，更符合 AGENTS.md §3 的通用 mapper 约束。
  - OpenCode 的 `weekly`（`group == nil`）和 `monthly` 不写 `:unlimited` 键，`nil == "true"` 为 `false`，行为不变。
  - 其它 `mapInstanceToSlotData` 逻辑、MiniMax 自动发现（第 497–539 行）不改。**不要误动第 806–846 行 Copilot 的 `displayUsage` / `displayLimit` 计数分支**（那处 `Provider.githubCopilot.rawValue` 判断属于绝对数值展示，保留原样）。

### 5.4 `APIUsageStatus/Views/InstanceEditorView.swift`
1. `kimiMetricOptions`（第 341 行）：
   - 去掉 `kimi:weekly_percent` 选项。
   - 若同步落地 monthly：选项为 `5h` 与 `MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly", displayInMenuBar: true)`，新实例 `resetMetricsForProvider` 默认两者皆选中（与官方 CLI 展示 `5h limit` + `Monthly limit` 一致）。若希望新实例默认只开 5h，把 monthly 的默认选中放到 `resetMetricsForProvider` 里过滤即可（二选一，本文默认 `[5h, monthly]`）。
   - 若决定只做「取消 weekly」而 monthly 另起 PR，则 options 暂只含 `5h`（纯函数同一处改动即可后补）。
2. `kimiWindowDisplayName`（第 361 行）：去掉 `case "weekly": return "Weekly Window"`，新增 `case "monthly": return "Monthly Window"`；更新上方注释为 5h / monthly 说明。
3. `loadExistingData()`（第 871 行）与 `makeInstance()`（第 896 行）：对 `provider == .kimi` 调用 `KimiSupplier.sanitizedMetrics` 兜底过滤 weekly，确保即使编辑器直接收到未清洗的旧 `Instance` 也不会把已废弃键写回 `instances.json`。`toggleKimiMetric` / `metricShortNameField(modelName: "kimi", window:)` 按 `(group, window)` 工作，对新 monthly `window: "monthly"` 无需改动即可正常工作（已核对 `metricShortName` 第 723–728 行和 `metricShortNameField` 第 394 行）。

### 5.5 存量实例迁移（必做，否则残留 weekly 会渲染成假 0% 槽位）

**为什么只改 parser 不够**：`RefreshService.mapInstanceToSlotData` 遍历的是 `instance.metrics`（`RefreshService.swift:745`），取不到 `response` 里的 key 时 `?? "0"`（第 749 行）；而 weekly 分支的 `statusString` 缺省为 `"1"`（第 861 行）→ `isUnlimited = false`。因此如果存量 `metrics` 里还留着 `kimi:weekly_percent`，即使 parser 不再发射该键，卡片上仍会永久显示一条 `0.0%` 的 `Weekly` 进度条，菜单栏也会永久多出一个 `KMW 0%` 槽位。

**迁移落点**：`PersistenceService.loadInstances()`（`PersistenceService.swift:43`）。
- 在成功解码 `InstancesContainer` 的分支（含 `container.needsMigration` 分支与当前版本分支）以及 v1 迁移返回前，对 `[Instance]` 统一执行一次幂等映射：凡 `instance.provider == Provider.kimi.rawValue`，调用 `KimiSupplier.sanitizedMetrics(instance.metrics)`；其余 provider 原样返回。
- 若有任一实例的 `metrics` 发生变化：调用现有原子写 `saveInstances(normalizedInstances, settings:)` 立即持久化，并打一条 `logger.info` 记录清理的实例数/指标数（不记录任何 key 内容以外的敏感信息；`MetricConfig` 本身不含密钥）。写盘失败时沿用 `try?` 或记录 error 日志但不阻断本次内存加载（内存中已返回干净列表）。
- **为什么不 bump `schemaVersion`**：JSON 结构（`Instance` / `MetricConfig` 字段）没有变化，只是废弃了一个枚举值级的 metric key；且 `SchemaVersionTests.swift:37,63` 与 `PersistenceServiceTests.testEncodedJSONContainsSchemaVersionTwo` 明确锁定 `schema_version == 2`。版本无关的幂等清洗在 `schema_version: 2` 上即可完成，用户降级/回滚也更安全。
- **覆盖入口核对**：`AppStateProxy.initialize()`（`AppStateProxy.swift:58`）和 `SettingsViewModel.load()`（`SettingsViewModel.swift:66`）都调用 `loadInstances()`，两条启动/设置路径都会拿到清洗后的实例并立即落盘；`SettingsViewModel.originalInstances` 也以清洗结果为基线，后续 `save()` 不会把旧 weekly 写回。
- **历史文件无需清理**：`MetricSnapshot` 不持久化，Kimi 是配额型实例不写 `{uuid}.json` 余额历史。

**存量 weekly 槽位的两种处置策略（D1，需拍板，默认 M1）**：

| 策略 | 行为 | 优点 | 代价 |
|---|---|---|---|
| **M1（推荐默认，最小惊讶）** | 只删除 weekly `MetricConfig`，保留 5h 的 `shortName` / `displayInMenuBar` / 顺序，**不擅自新增 monthly** | 用户菜单栏槽位只少不多，不占用未同意的新菜单栏位置；想看月度的用户在编辑器勾一下 Monthly 即可 | 老用户升级后默认只看到 5h，需手动勾一次 monthly 才出现月度条 |
| **M2（旧默认平滑替换）** | 当实例 metrics 含 weekly 时，把 weekly 替换为 monthly（`displayInMenuBar` 继承旧 weekly 值；`shortName` 重置为 `nil` 或改为新默认，避免旧名 `KMW` 里的 `W` 误导为 Weekly），无 weekly 的实例不动 | 原本开了双窗口的老用户升级后无感从「5h+周」变成「5h+月」，与官方 CLI 默认面板一致 | 改变了老实例的菜单栏内容，若旧 shortName 未清理会误导 |

`KimiSupplier.sanitizedMetrics` 用纯函数实现所选策略（建议参数化或内部清晰常量，配套单测锁定所选分支）。

### 5.6 `APIUsageStatus/Views/UsageCardView.swift`（小幅补全，随 monthly 落地）
- `quotaWindowLabel`（第 182–194 行）增加：
  ```swift
  case Provider.kimi.rawValue:
      switch slot.metricSnapshots.first?.window {
      case "5h": return "5h"
      case "monthly": return "Monthly"
      default: return ""
      }
  ```
  这样单独只勾选 monthly 或只勾选 5h 时，单指标卡片左上角也有正确窗口名。多指标路径 `flatMetricContent` 已经正确显示 `"5h"` 与 `"Monthly"`，无需改动。

### 5.7 不需要改动的部分（明确边界）
- `NetworkClient`、`Endpoint`、`KeychainService`、`Info.plist`、entitlements：端点、Bearer 鉴权、Keychain 引用均不变。
- `MenuBarIconRenderer`、呼吸动画、`LimitRolloverDetector`：通用 `MetricSnapshot` 驱动，天然支持 monthly 与 `isUnlimited`。
- `NotificationManager`（阈值与翻转通知）：已核查 `NotificationManager.swift:311` 的翻转通知文案 label 为 `metric.window ?? metric.metricKey`，对 monthly 会输出 `"monthly: 62% used"`（与现有 OpenCode monthly 翻转通知完全一致，功能正确、能正常发通知），本期不为大小写单独改通用通知代码；若后续想把窗口标签统一美化为 `"5h" / "Weekly" / "Monthly"`，属于跨供应商独立小优化，不与本 issue 耦合。
- `SlotViewData.weekly` / `WeeklyQuota` / mapper 的 `window == "weekly"` 分支：MiniMax 仍在使用（OpenCode 的 weekly 也走 `window`），属于跨供应商共享模型，**保留**，不要因为 Kimi 取消 weekly 而误删 MiniMax 周配额能力。

### 5.8 代码内注释与契约示例同步（避免 `git grep` 硬检查漏网）
- `APIUsageStatus/Models/SupplierResponse.swift:49`：doc comment 里 `metricCycleEndPolicies` 的示例键写着 `(e.g. "kimi", "kimi:weekly_percent")`。Kimi 不再发射该键后，此处示例改为 `(e.g. "kimi", "kimi:monthly")`（否则 §7.4 的 `git grep "kimi:weekly"` 会命中代码注释）。
- `KimiResponseParser.swift:3-42` 头注释、`InstanceEditorView.swift:336-340` Kimi 注释、`InstanceEditorView.swift:179-181` 附近若有窗口说明：随对应代码改动同步改为新窗口契约（已在 §5.1 / §5.4 覆盖，实施时逐处核对）。

### 5.9 失败诊断日志脱敏修复（本次脱敏检查新发现，建议列为必修项）

#### 实证依据（2026-12-25 第二次实机验证，仅用内存测量偏移，未输出任何真实 ID）
- 当日新版 `/usages` 的 2xx 响应里，`booster_wallet` 对象带有 **`userId`（真实用户 ID）**、钱包 `id`、`balance.id`、`balance.walletId`（以及全零占位的 `subscriptionId`）。这与 2026-08 编写旧调查文档时「`/usages` 只有 `limit/used/resetTime` 配额数字、无 PII」的前提已不同。
- 用与 `Data.utf8Preview()`（`Data+Extensions.swift:13-18`：`prefix(4096)` 字节 → UTF-8 解码 → `prefix(512)` 字符）完全一致的截断逻辑实测：
  - 原始响应总长 **1628 字符**；`"booster_wallet"` 首次出现在**第 250 个字符**，`"userId"` 出现在**第 312 个字符**（`"walletId"` 在约第 748 字符，超出 512，但 `balance.id` 等嵌套 UUID 已在其前进入窗口）。
  - 截断后的 512 字符预览**确认包含 `booster_wallet` 与真实 `userId` 字段值**。
- 触发泄漏的代码路径：
  1. `KimiSupplier.swift:33-35`：parser 抛错时执行 `logger.osLogger.error("... body=\(response.utf8Preview(), privacy: .public)")`。这是 **2xx 成功响应体**以 `.public` 写入统一系统日志，任何本地能跑 `log show` 的人/进程或收集 `.logarchive` 的人都能直接看到真实 `userId` 与钱包 `id`。
  2. `KimiSupplier.swift:18` 开启 `exposesFailureBodyInLog: true`：`NetworkClient.swift:50-53` 在**非 2xx** 时也把 body 前 512 字符以 `.public` 记录。非 2xx 多为网关错误（不含 `booster_wallet`），但开豁免的依据注释已过时。
  3. **放大泄露的文档指引**：`docs/kimi-api-failures-investigation.md` §4 第 4 步要求用户「把日志中包含 `body=` 的行贴到…小节」，§8 也写「把日志贴过来」，§9 明确写「`响应体(KimiSupplier)`：**安全**…无 PII」。一旦 Kimi 发生一次解析失败（本次重构改字段解析时尤其容易在灰度期触发），按该文档操作就会把真实 `userId` 贴进公开 GitHub issue。（**该文档本次已先加紧急警告与失效注记，代码修复后还需更新正文方案描述，见 §7.5。**）

#### 修复方案（二选一，默认推荐 L1 + 关闭 Kimi 非 2xx 豁免）

**推荐 L1：白名单纯数值诊断摘要（保留 `.public` 的可诊断性，同时结构上杜绝 PII 外泄）**
1. 在 `KimiResponseParser` 新增纯静态函数 `static func diagnosticSummary(from data: Data) -> String`，**只返回由数字和固定枚举标签拼成的短字符串，绝不回显响应里的任意字符串值**：
   - 先用 `JSONSerialization` 尝试解析为 `[String: Any]`；失败（非 JSON / HTML 错误页 / 截断报文）直接返回 `"<non-json bytes=\(data.count)>"` —— 原始字节一个字符都不输出。
   - 解析成功时只读取以下白名单路径，并全部转成 `Double`/整数格式化或固定状态标签（`missing` / `non_num` / `null`）：
     - 顶层 `top_keys`：只输出排序后的顶层键名集合（键名是服务端 schema 字段名，不含账号值；为防异常键名也可只输出白名单布尔 `has_usages=1,has_limits=1,has_legacy_usage=1,has_booster=1`，**更稳妥，推荐用这组 0/1 布尔位，连任意键名都不回显**）；
     - `usages.limit_5h` / `usages.limit_month_total` / `usages.limit_month_code`：各自的 `used_ratio`（`Double` 则输出 `%.4f`，缺失 `missing`，非数值/`null` 输出 `non_num`）和 `reset_time`（经 `parseISO8601ToMs` 解析成功则输出 epoch ms 整数，否则 `invalid`——**不输出原始 `reset_time` 字符串**）；
     - 5h `limits` 300min 项（或首条）的 `detail.limit` / `detail.used`（数值则输出原数值，缺失 `missing`，非数值 `non_num`）与 `resetTime`（同样只输出解析后的 epoch ms 整数或 `invalid`）；
     - 顶层 `usage` 只记 `present=0/1`（已废弃，不读其字段值）；`booster_wallet` / `user` **完全忽略，不读不写**。
   - 输出形如（纯数字+标签，约 160 字符，天然低于 512 截断）：
     `flags=[usages:1,limits:1,legacy_usage:1,booster:1];5h_ratio=0.1033,5h_end=1798194502000;mt_ratio=0.6183,mt_end=1799280000000;mc_ratio=0.5485;raw_limit=100,raw_used=10`
   - 因为输出里没有任何来自响应的字符串原文（连键名都不回显任意键），即使服务端未来把 `userId` 塞进 `used_ratio` 或新增更多含 PII 字段，摘要也只会输出 `non_num` 或忽略，**从原理上不可泄露 PII**。
2. `KimiSupplier.swift:26-35` catch 块改为输出 `body_summary=\(KimiResponseParser.diagnosticSummary(from: response), privacy: .public)`（日志字段名改为 `body_summary`，不再叫 `body`，同时把 `privacy: .public` 的注释更新为「仅输出纯数值/固定标签白名单摘要」）。
3. `KimiSupplier.swift` 的 endpoint 去掉 `exposesFailureBodyInLog: true`（使用默认 `false`），让非 2xx body 回到 `NetworkClient` 默认的 `.private`。理由：当年开豁免主要是为了验证「Console Key 是否 401」假设，而 2026-08 的 24h 日志已证实 **network category 零条、假设 1（401）被排除**；保留 `.public` 非 2xx body 的收益很低，不如收回豁免与全 App 默认对齐。（OpenCode Go 自己的 `exposesFailureBodyInLog: true` 不动，其错误体 `{type,error}` 契约见 `opencode_go.md`。）
4. 可选顺带加固：`KimiResponseParser.numericValue` 在 `Non-numeric value ...` 抛错文案里拼了原始 `\(value)`，而 `KimiSupplier` 把 `error` 以 `.public` 打印。为彻底防「异常字符串值经 error message 进 `.public` 日志」，建议抛错文案只写 key 名与 `type(of: value)`（必要时附字符串长度），不回显 `value` 原文。改动只有一处字符串插值，单测同步改为断言错误类型与 `key` 名即可。

**备选 L2（最小代码 diff，放弃公开 body 诊断）**
- 若不想新增摘要函数：把 `KimiSupplier.swift:34` 的 `response.utf8Preview()` 改为 `privacy: .private`，并同样去掉 `exposesFailureBodyInLog: true`；排查时用本机授权后的 `log show --private` 查看。安全性和 L1 等价（甚至更强），代价是普通 `log show` 看不到配额结构细节。
- **不可接受的选项**：保留现状直接 `.public` 打印 `response.utf8Preview()`；或用黑名单正则替换 `"userId"` 值后继续 `.public` 输出整段 JSON（黑名单挡不住未来新增字段或嵌套字段顺序变化）。

#### 需同步清理的过时注释（都在 Swift 代码内，随代码同 commit）
- `KimiSupplier.swift:15-17`（`without PII` 理由）与 `:26-32`（`no PII, no token echo ... privacy: .public is safe`）注释：改为说明 `booster_wallet` 含用户/钱包标识，故只打白名单数值摘要（或 L2 的 `.private`）。
- `Endpoint.swift:10-16` doc comment：`currently Kimi ... PII-free` 改为只提 OpenCode Go（若 Kimi 关闭豁免），并强调 opt-in 仅限「已确认结构不含账号标识的固定错误体」。
- `NetworkClient.swift:41-48` 注释：其中 `currently just Kimi` 早已过时（`OpenCodeSupplier.swift:34` 也开了 `true`），趁本次改为不绑定具体供应商的中性描述（`for endpoints that opted in via exposesFailureBodyInLog`）。
- `Utilities/Logger.swift:17-21` doc comment：删掉 `For Kimi the body is quota numbers (no PII), so this is safe` 例子，改为「`.public` 只能用于已验证不含密钥与账号标识的固定字段/白名单数值摘要，原始响应 body 一律视为可能含标识（如 Kimi `booster_wallet`）」。同段 `:30` 的 `Revisit once the Kimi diagnostic logging is retired` 也已过时（`KimiSupplier` 仍在记日志），顺手改成不依赖「Kimi 日志已下线」的准确表述。

### 5.10 测试宿主隔离与本机环境验证补充（实施过程中落地）

实施首轮全量测试时发现两处既有测试隔离问题（与业务逻辑无关，但会阻塞或污染全量测试），已随实现一并修复并写入 `ARCHITECTURE.md` §2.1 / §2.9：

1. **`AppDelegate` 缺 XCTest 宿主守卫**：原 `applicationDidFinishLaunching` 在测试宿主中照常创建菜单栏项、读真实 Keychain（`ensureOpenCodePlaceholder` 在无签名测试包上触发 `SecurityAgent` 系统密码弹窗，后台线程卡 `SecItemCopyMatching`）、请求通知权限、跑 `/usr/bin/grep` 预热并调用 `proxy.initialize()` 读写真实 `instances.json` 和发真实刷新。已新增纯函数 `AppDelegate.shouldSkipRuntimeInitForTests` 并在启动最前面短路（附纯参数单测 `testUnitTestHostSkipsAppRuntimeInitializationUnderXCTest`）。正常用户启动路径不受影响。
2. **`SettingsViewModelTrackingToggleTests.tearDown` 删除真实 `instances.json`**：该文件原用默认 Application Support `PersistenceService` 并在 `tearDown` 直接 `removeItem` 真实 `instances.json`。已改为每次注入独立临时目录（`PersistenceService(keychainService:directory:)` 的可选 `directory` 参数），测试读写与删除完全隔离，`tearDown` 只清理临时目录。

**本机 iCloud `Documents` 环境事实与验证方法**：在完全去掉钥匙串弹窗（已启用上述守卫）后，`FlowingGlowBarTests` 与 `MenuBarIconRendererTests` 仍卡在读取 `~/Documents/.../ReferenceImages/*.png` 的 `Data(contentsOf:)` → 内核 `__open`。用临时刷盘诊断测试证实：同一测试宿主进程内读取 `/tmp` 下同一文件副本瞬间成功（3263 字节），读取 `~/Documents` 原路径立即永久卡在 `open()`；而无 bundle 身份的独立 ObjC 进程读原路径仅 5ms。根因是本机 `~/Documents` 处于 iCloud CloudDocs 管理下（`brctl` 可见同步队列长期异常），拦截无签名测试宿主 bundle 身份的目录文件 `open()`（非代码/快照内容问题）。诊断代码已全部删除；全量无删减测试通过在 `/tmp` 非 iCloud 路径复制源码全新构建执行验证。

---

## 6. 测试修订计划

> 优先在现有测试文件中修改/追加用例，避免新增文件导致 `project.pbxproj` 需重新生成。若确需新建测试文件，必须执行 `xcodegen generate` 并在 commit 中包含更新后的 `APIUsageStatus.xcodeproj/project.pbxproj`。

### 6.1 `APIUsageStatusTests/KimiResponseParserTests.swift`（改动最大）
当前文件中大量测试以顶层 `usage` 为被测对象，删除 weekly 解析后必须同步改写，否则会因 fixture 失去意义而失败：

1. **基准 fixture 更新**：新增 `live20261225ResponseJSON`（使用 §2.3 的 2026-12-25 脱敏实机结构，去掉 `booster_wallet` 内所有 ID 字段或整段简化为 `{ "status": "STATUS_DISABLED" }`，`user` 字段本次实机已不存在，可在旧 `liveResponseJSON` 上另保留 2026-07 历史兼容 fixture 或替换为新基准）。`liveResponseJSON` 若保留旧形态以验证「服务端万一仍带 `usage` 也不读」，断言 `rawData` 中**没有任何包含 `"weekly"` 的键**。
2. **需要删除或改写 fixture 的旧用例**（当前都依赖 `usage` 块）：
   - `testSuccessfulParse`、`testNumericJsonNumbersAreTolerated`、`testMissingQuotaBlocksReportZeroAndUnlimited`：去掉 weekly 断言，改为「不发射 weekly 键」断言 + monthly 断言。
   - `testWeeklyLimitZeroIsTreatedAsUnlimited`、`testMissingUsedInWeeklyUsageTreatedAsZero`：删除（weekly 概念对 Kimi 不再存在）。
   - `testResetTimeWithoutFractionalSecondsParses`、`testUnparseableResetTimeWritesZeroEndTime`：改用 monthly `reset_time`（秒级精度正好覆盖无小数秒路径）断言 `kimi:monthly:end_time`。
   - `testUnparseableWeeklyResetTimeDoesNotDeclareFiveHourPolicy`：改为「`limit_month_total.reset_time` 不可解析时只声明 `kimi:monthly` 的 retain 策略，不污染 `kimi` 5h 的 policy」以及反向「5h `resetTime` 不可解析不污染 `kimi:monthly` 的有效 end_time / 不声明 monthly policy」。
   - `testNonNumericLimitThrows` / `testNonNumericUsedThrows`：旧 fixture 用 `{"usage": {"limit": "abc" ...}}`。**注意：取消读取 `usage` 后，这些 fixture 会变成合法解析（忽略 `usage`），测试反而失败。** 必须改为测 5h `detail.limit` 非数值/缺失、5h `detail.used` 存在但非数值，以及 monthly `used_ratio` 为 `"abc"` / `null` 时抛 `parsingError`；另补一条「遗留 `usage` 块即使 `limit: "abc"` 也被忽略、不影响 5h/monthly 解析」的容错测试。
3. **monthly 新增用例**：
   - `used_ratio: 0.6183` → `"61.8"`；`reset_time: "2027-01-07T00:00:00Z"` → `kimi:monthly:end_time == "1799280000000"`；`kimi:monthly:unlimited == "false"`；有效 end_time 时不声明 monthly policy。
   - `used_ratio` 缺失 → `"0.0"` 不抛错；`used_ratio` 越界（`-0.1` / `1.5`）→ clamp 到 `"0.0"` / `"100.0"`；字符串数字（`"0.5"`）容错（若实现支持）。
   - `limit_month_total` 为 `{}`（`used_ratio` 和 `reset_time` 均缺）→ `0.0` 百分比 + `end_time == "0"` + 声明 `metricCycleEndPolicies["kimi:monthly"]`。
   - `limit_month_total` 整块缺失 / `usages` 缺失 → 不抛错，`kimi:monthly == "0.0"`、`kimi:monthly:unlimited == "true"`、`kimi:monthly:end_time == "0"`、声明 `kimi:monthly` retain 策略；同时确认 5h 数据照常解析。
   - `used_ratio` 为 `NSNull`（JSON `null`）或非数值 → 抛 `parsingError`。
4. 若采纳 D3（5h 优先 `usages.limit_5h`）：补 `limit_5h` 存在时优先于 `limits[].detail`（例如 `limit_5h.used_ratio = 0.1033` 而 `detail.used = "10"` → `"10.3"`），以及 `limit_5h` 缺失时回退 `detail`（含 `used` 省略为 0）的用例。

### 6.2 `APIUsageStatusTests/RefreshServiceMappingTests.swift`
- `testInheritanceOnlyMatchesIdenticalMetricIdentity`（约 983 行）和 `testZeroOrInvalidEndTimeRawDataTranslatesToNilCycleEndTime`（约 1054 行）当前把 `kimi:weekly_percent` 当作「第二个窗口」fixture：将第二指标改为 `MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly")` 并同步改 rawData 键与断言变量名，继续验证「不同 metric identity 不互借 end_time」「5h 坏 end_time 不影响其它窗口」。
- `testCopilotWeeklyWithoutGroupFallsThroughToCopilotBranch`（第 739 行）：在 §5.3 mapper 通用化后仍然通过；建议把断言补强为显式 `XCTAssertTrue(result.metricSnapshots.first?.isUnlimited == true)`，防止未来回归。
- 新增用例：
  - Kimi monthly `window == "monthly"` 且 `<key>:unlimited == "true"` → `isUnlimited == true`；`"false"` 或缺键 → `isUnlimited == false`。
  - monthly `end_time == "0"` + `metricCycleEndPolicies["kimi:monthly"] = .retainPreviousIfResponseMissing` 端到端：previous slot 有同 `(key, group, window)` 未过期 `cycleEndTime` 时继承，有 5h 未过期时间但 monthly 无匹配 snapshot 时**不借 5h 时间**。

### 6.3 `APIUsageStatusTests/PersistenceServiceTests.swift`
新增通过临时文件/测试容器（沿用该文件现有临时目录注入方式）的用例：
- `schema_version: 2` 的 JSON 中放入 Kimi 实例（`metrics` = 5h `KM5` + weekly `KMW`，均 `display_in_menu_bar: true`）与 MiniMax 实例（含 `general:weekly_percent`）及 OpenCode 实例（含 `weekly`）。
- 调用 `loadInstances()`：Kimi 的 `metrics` 不再含 weekly；5h 的 `key/group/window/shortName/displayInMenuBar` 完整保留；MiniMax 和 OpenCode 的 weekly 完全不变。
- 重新读取磁盘 `instances.json`：Kimi weekly 已被原子写盘清掉，`schema_version` 仍为 2，settings 未丢。
- 幂等性：再次 `loadInstances()` 结果一致（若记录文件 mtime，可断言第二次无变化未重写；或直接断言输出与磁盘内容一致）。
- 若选 D1 = M2：补「含 weekly 的默认双窗口被替换为 monthly 且 `shortName` 不残留 `KMW`」与「仅含自定义非默认 metric 时只删 weekly」用例。
- 另对 `KimiSupplier.sanitizedMetrics` 纯函数补空数组、仅 weekly（清洗后为空 metrics，配合既有「空 metrics = 暂停槽位」语义确认不崩——注意：**若某用户只勾选了 weekly 一个指标，M1 清洗后 `metrics` 会变空数组！** 需明确处理此边界，见下方说明）。

**只勾选 weekly 的单指标存量边界（重要）**：
若某存量实例 `metrics` 只有 weekly 一项，M1 删除后 `metrics == []`。检查 `SlotViewData` 与 `UsageCardView`：空 snapshots 时 `slot.colorState == .loading`、`instanceType` 回退 0% quota、`expandToMetricSlots` 对空 snapshots 会保留非 disabled 的原 slot（`MenuBarIconRenderer.swift:309-312`）→ 菜单栏可能显示一个 loading/0% 兜底槽位。**处理建议**：
- 在 M2 策略下，仅 weekly 的实例自然替换为 monthly，无此问题。
- 在 M1 策略下，当清洗导致 Kimi 实例 `metrics` 从非空变为空时，直接补一个默认 5h 指标 `MetricConfig(key: "kimi", group: "kimi", window: "5h", displayInMenuBar: true)`（继承原实例 `shortName` 回退逻辑），保证实例不会变成「看似启用却无指标」的空壳。把这一兜底写进 `KimiSupplier.sanitizedMetrics` 并加单测。

### 6.4 编辑器表单测试（`APIUsageStatusTests/InstanceEditorViewValidationTests.swift`）
- 当前 Kimi 的 `kimiMetricOptions` 是 private 实例属性。建议把「Kimi 可选窗口选项」抽成 `static` 纯属性/函数（或放在 `KimiSupplier` 的 `static let defaultMetricOptions` 供编辑器复用），这样可直接单测：
  - 选项中不含 `window == "weekly"` 或 `kimi:weekly_percent`；
  - 新实例默认选项符合预期（`[5h, monthly]` 或所选默认值）；
  - `InstanceEditorView` 的 `sanitize` 兜底（若在 `makeInstance` 内联不易测，直接测 `KimiSupplier.sanitizedMetrics` 即可覆盖核心清洗规则）。

### 6.5 快照基准图片
已 grep 全量测试目录，`kimi` 仅出现在 `KimiResponseParserTests`、`RefreshServiceMappingTests`、`ProviderIconTests`、`ProviderPickerAndThresholdTests` 四个文件中，**没有针对 Kimi 的菜单栏 Golden Master PNG**。因此本次不需要 `REGENERATE_MENUBAR_REFS`；只需确保既有菜单栏快照测试全部原样通过。

### 6.6 脱敏测试与测试 fixture 脱敏（随 §5.9 落地）
1. **清理既有 fixture 中的真实形态 `userId`**：`KimiResponseParserTests.swift:13` 的 `liveResponseJSON` 在 `user` 块里留有 2026-07-19 抓包带入的一个非占位真实 `userId` 字符串（此处不引用原值，避免二次落盘扩散；可用 `grep -n '"userId"' APIUsageStatusTests/KimiResponseParserTests.swift` 定位该行）。parser 并不读取 `user.userId`，把该值改为 `"..."` / `"<redacted>"` 或直接删掉 `userId` 字段（其它 fixture 若引用同一值一并处理），消除仓库内已提交的真实用户标识残留。
2. **若选 L1（白名单摘要 `diagnosticSummary`）**，在 `KimiResponseParserTests` 追加纯函数单测（无需改 `DataUtf8PreviewTests`）：
   - 构造带合成哨兵标识的响应：`"userId": "SENTINEL_USER_ID_LEAK_CHECK"`、`"businessId": "SENTINEL_BIZ_ID"`、`booster_wallet` 内放 `"id": "SENTINEL_WALLET_ID_LEAK_CHECK"`、`"balance.id": "SENTINEL_BALANCE_ID_LEAK_CHECK"`、`"walletId": "SENTINEL_WALLET_ID_LEAK_CHECK"`，同时 `usages` / `limits` 正常（哨兵统一用 `SENTINEL_` 前缀的非 UUID 字符串，便于扫描脚本 0 复核噪声）。
   - 断言返回字符串**不包含**任一 `SENTINEL_*`、不含 `"booster_wallet"` / `"walletId"` / `"userId"` 字样，但**包含** `monthTotal` / `limit5h` 白名单数值字段；断言 `summary.count <= 512`。
   - **恶意值注入测试**：故意把 `usages.limit_month_total.used_ratio` 设为字符串 `"SENTINEL_USER_ID_LEAK_CHECK"`（非数值）、把 `reset_time` 设为含哨兵的字符串 `"2027-SENTINEL-..."`，断言摘要里这两个位置只出现 `non_num` / `invalid` 固定标签，**哨兵原文零出现**（验证「不回显任意字符串」的防泄露本质）。
   - 非 JSON 输入（如 `"<html>SENTINEL_USER_ID_LEAK_CHECK</html>"`）→ 返回形如 `<non-json bytes=...>`，不含 HTML 或哨兵。
   - 真实 2026-12-25 fixture（已脱敏版）过摘要后各数值与预期一致。
   - 若采纳 §5.9 第 4 点（`numericValue` 错误文案不回显 `value` 原文）：补 `used_ratio = "SENTINEL_USER_ID_LEAK_CHECK"` 时 `error.localizedDescription` / `String(describing:)` 不含 `SENTINEL_` 的断言。
3. **若选 L2（`.private`）**：privacy 注解属编译期 `os.Logger` 参数，单测不易直接读取，需用代码审查确认无 `.public` body，并在本机手动触发一次解析失败后执行 `log show`（不加 `--private`）确认输出 `<private>`（验收步骤见 §8）。

---

## 7. 文档同步清单与主文档覆盖核查（实施 commit 必须逐 commit 同改）

### 7.1 核查结论总览

已按要求逐项核查 **PRD、架构、API 契约** 三类主文档以及 README / AGENTS / 代码注释。结论：

- **三类主文档都必须更新**，原计划已包含其主体条目；本次交叉 grep 后又补出了原计划遗漏的主文档位置：
  1. **PRD 的 API 附录缺口**：`docs/PRD.md` 现有附录 A（DeepSeek）、B（MiniMax）、C（OpenCode Go）、D（Copilot）四个 API 契约附录，**唯独缺 Kimi 附录**。建议本次在文末补 **附录 E（Kimi 用量查询接口）**（见 §7.2），使 PRD 的 API 描述与其它供应商对齐。
  2. **PRD §3.8 持久化与架构 §3.1 启动流程**：除了 §3.3 / §3.5 / §2.8，加载时清洗废弃 weekly metric 还会改变 `loadInstances()` 的可观察行为，需同步到 PRD §3.8、架构 §2.9 与 §3.1 启动流程、以及架构 §3.2 的 end time 说明（见 §7.2 / §7.3）。
  3. **README Quick Start 步骤**：`README.md:118` 与 `README_zh-CN.md:117` 目前写「其他供应商自动配置默认指标」，未体现 OpenCode / Kimi 可勾选窗口，本次随 Kimi 指标调整一并修正（见 §7.5）。
  4. **代码注释里的旧契约示例**：`SupplierResponse.swift:49` 仍以 `"kimi:weekly_percent"` 作示例，若不改会导致 `git grep` 命中残留（见 §5.8 / §7.5）。
  5. **commit 拆分与 AGENTS §7.2 / §7.3 的一致性**：删除 weekly 代码的 commit 必须同时删掉/改写文档中描述现行 weekly 机制的段落，不能把文档清理推迟到后面的 commit（修正后的 commit 安排见 §8）。
  6. **脱敏与日志隐私（§5.9 / §6.6 / §7.8）**：本次脱敏检查实证发现 `booster_wallet` 含真实 `userId`/钱包 ID 且落在 `.public` body 日志前 512 字符内，旧排查文档还指引用户原样贴 `body=`。除已立即在文档加防误贴警告、在 `AGENTS.md` §8 写入长期脱敏规则外，代码落地时必须同步完成 §5.9 日志脱敏修复与测试，并同步更新 `ARCHITECTURE.md` §10 日志说明、`README*.md` 日志脱敏承诺及 `Logger.swift` 等过时注释（见 §7.3 / §7.5）。

### 7.2 主文档一：PRD —— `docs/PRD.md`（必须改）

`docs/PRD.md` 无目录小节，新增附录直接追加到文末（当前最后一个二级标题是第 610 行 `## 附录 D：GitHub Copilot 用量查询接口`）。

| 小节 / 位置 | 当前内容问题 | 实施时需更新为 |
|---|---|---|
| §3.3 支持的供应商与统计维度 —— 第 115 行 Kimi 表格行 | 写「5h 滚动限流窗口 + 每周订阅配额」、周期列写「5 小时滚动窗口 + 订阅周（每 7 天重置）」 | 监控维度改为 `5h 滚动限流窗口 + 月度共享额度已用百分比`（若按 D1=M1 写清编辑器可勾选范围）；窗口周期列改为 `5 小时滚动窗口 + 订阅月（按订阅周期刷新、连续包月每周期 30 天，非自然月）` |
| §3.3 第 119 行 `Kimi 说明` 引用块 | 写「周配额 `limit ≤ 0` 或 `usage` 块缺失时按无限套餐处理（flowing glow bar）」 | 删除周配额无限描述，改为：官方已取消周限额；Kimi Code 受 5h 滚动频率窗口与会员月度共享额度池双重约束，月度池耗尽会冻结 Kimi Code；App 从 `usages.limit_month_total.used_ratio` 与 `reset_time` 读取月度用量与重置时间（忽略遗留顶层 `usage` 块）；补 `limit_month_total` 整块缺失时的 `unlimited` 展示说明。保留该块原有的「未在公开 API 文档列出，存在改版风险」提示（§6 风险与假设章节无需重复加同一句） |
| §3.5 偏好设置 —— 第 163 行「添加实例」条目 | 写「Kimi 实例可勾选固定的双窗口（5h 滚动限流 / weekly 周配额）」 | 改为新可勾选窗口描述（推荐：`Kimi 实例可勾选 5h 滚动限流与月度共享额度窗口（monthly）`，默认勾选策略按 §5.4 最终拍板写） |
| §3.8 配置数据持久化 —— 第 290–359 行 | 未说明供应商废弃 metric 的加载时清理（另注意：本节 JSON 示例仍是早期 v1 的 `dimension` / `enabled` 字段，属既有文档滞后） | 在 `instances.json` 持久化说明（如第 357 行注意事项附近）补一条：读取实例时会幂等清理 Kimi 已废弃的 weekly 指标并原子回写，清理不修改 `schema_version`（保持 2）。新增文字按现行 v2 `metrics` 字段表述，不照抄该节旧的 v1 `dimension` 示例写法 |
| **文末新增 附录 E：Kimi 用量查询接口（推荐，补齐 API 附录缺口）** | 附录 A–D 分别覆盖 DeepSeek / MiniMax / OpenCode Go / Copilot，没有 Kimi API 契约附录 | 参照附录 C 的精简风格新增「附录 E」，包含：① 端点 `GET https://api.kimi.com/coding/v1/usages` 与 Bearer Console API Key（Keychain 存储，不落地明文）；② 2026-12-25 实测脱敏响应骨架（含 `limits` 与 `usages.limit_5h` / `limit_month_total` / `limit_month_code`，`usage` 明确标注「服务端遗留字段，App 已忽略」，`booster_wallet` 说明属加油包不解析）；③ 字段 → 内部 rawData 映射表（`usages.limit_month_total.used_ratio` → `kimi:monthly` 百分比、`reset_time` → `kimi:monthly:end_time`、5h 来源按 D3 结果写明）；④ `used_ratio` 缺失按 0、非数值/`null` 抛 `parsingError` 的严格性约定；⑤ 指向 `docs/provider-interfaces/kimi.md` 作为完整数据契约权威来源与官方会员规则链接。若决定不在 PRD 展开附录，须在 §7.1 核查表和 PR 描述中显式说明「Kimi API 契约仅维护在 `docs/provider-interfaces/kimi.md`」，不能静默遗漏 |

### 7.3 主文档二：架构 —— `docs/ARCHITECTURE.md`（必须改）

`docs/ARCHITECTURE.md` 第 10 行有 `## 目录`：本次修改都在既有小节内部、不改小节标题，因此目录条目无需变动（若实施时改动了任何小节标题则同步更新目录锚点）。

| 小节 / 位置 | 当前内容 | 实施时需更新为 |
|---|---|---|
| §2.8 供应商协议 —— 第 294 行 `KimiSupplier` 段 | 写「双窗口 rawData（5h 滚动限流窗口 + 周订阅配额）」「weekly 失败/异常不会触发该策略」 | 重写为新 rawData 契约（固定 group `kimi`，5h 键 `kimi` + 月度键 `kimi:monthly`，或按阶段说明）；说明 5h 与 monthly 的 `end_time` 回退相互独立，policy 键分别是完整 metric key `"kimi"` 与 `"kimi:monthly"`；补一句「遗留顶层 `usage` 不再消费」 |
| §2.8 供应商协议 —— 第 298–307 行 `mapInstanceToSlotData` 通用契约段 | 列了 `cycleEndTime` 继承规则与字段来源，未写 `isUnlimited` 的通用键规则 | 若采纳 §5.3 的 mapper 微调，在此补充 `isUnlimited` 解析契约：`window == "weekly" && group != nil` 读 `<group>:weekly_status`，其余 metric 读 `<key>:unlimited == "true"`（呼应第 296 行「通用执行路径不出现 `Provider.xxx` 字面判断」原则）。第 806 行 displayUsage 的 Copilot 既有分支保留 |
| §2.9 持久化服务 —— 第 308–317 行 | 只列 `instances.json` / `{uuid}.json` / Keychain 与原子保存，未写 `loadInstances` 清洗行为 | 补一条：`loadInstances()` 在解码后执行供应商废弃 metric 的幂等清洗（当前用于移除 Kimi `weekly` 指标），发现变更时原子写回 `instances.json`；不改变 `schema_version`，不触碰其它 provider 的 `metrics` |
| §3.1 启动流程 —— 第 423 行附近 `PersistenceService.loadInstances()` 流程 | 启动流程图画出 `loadInstances()` 读取 `instances.json` | 在该流程图注或紧邻说明中补一句：加载同时完成 Kimi 废弃 weekly 指标的清理与回写，因此 `AppStateProxy` 初始 `setInstances` 与设置页 `load()` 拿到的都是清洗后基线 |
| §3.2 刷新周期 —— 第 527 行附近 Kimi end time 继承说明 | 写「Kimi 5h 的 end time 在 parser 写出 `"0"` 或 `limits/detail` 缺失时……」 | 保留 5h 继承说明（若 D3 采纳，把 5h `resetTime` 来源表述更新为 `usages.limit_5h.reset_time` 优先、`limits/detail` 回退），并补充 monthly `kimi:monthly:end_time` 在 `"0"` 或 `limit_month_total` 缺失时同样经 `metricCycleEndPolicies["kimi:monthly"]` 走同一通用继承规则 |
| §12 文件与目录结构 —— 第 1644、1647 行目录树注释 | 第 1647 行 `KimiResponseParser.swift # 双窗口（5h 滚动 + 周配额）→ 固定 group kimi rawData` | 第 1647 行改为 `KimiResponseParser.swift # 5h 滚动 + 月度共享额度（usages.limit_month_total）→ 固定 group kimi rawData`（或按最终 key 契约表述）；第 1644 行 `KimiSupplier.swift # Kimi /coding/v1/usages（会员套餐用量）` 核对仍准确 |

已核查 `docs/ARCHITECTURE.md` 中**不需要改**的相关位置：
- 第 163 行（§2.4）：Kimi `See details` URL `https://www.kimi.com/membership/subscription?tab=quota` **保持不变**——该页正是官方说明中查看月度额度用量的订阅页，与新 monthly 口径天然契合。
- 第 527 行以外的 `MetricCycleEndPolicy` / previousSlot / `now` 通用契约：与新方案一致。
- §4 数据模型（第 688–697 行）：`MetricConfig.window` 注释里的 `"5h"、"weekly"、"monthly"` 是跨供应商通用示例（MiniMax/OpenCode 仍用 weekly），保留；`SlotViewData.weekly` 说明属 MiniMax 共享模型，保留。
- 第 991 行 `current_weekly_status` 表：MiniMax API 字段，保留。

### 7.4 主文档三：API 接口契约 —— `docs/provider-interfaces/kimi.md`（必须改）

本次已先在文首加了「代码尚未适配」状态提示并新增 §10（含 2026-12-25 实机响应、官方规则链接与 CLI 交叉印证，计划链接已更新为新路径）。**实施代码的 commit 必须把 §§1–9 从「旧双窗口描述」改写为真实生效的新契约**，不能只留下 §10 而正文照旧：

1. **文首与文档目的（第 3–7 行）**：移除「§§1–9 目前仍描述代码库未改动前的现行实现」提示，改为标注「现行契约更新日期：2026-12-25（无周限额版本）」；第 5 行文档目的的「双窗口维度模型」改为「5h 滚动窗口与月度共享额度窗口模型（可选窗口）」。
2. **§1 结论先行（第 11–24 行）**：
   - 第 17 行 `监控粒度`：由「单实例双窗口（固定 group `kimi`：5h 滚动窗口 + weekly 周配额）」改为「固定 group `kimi` 的可选窗口：5h 滚动限流窗口 + 月度共享额度窗口（无 weekly）」。
   - 第 21 行 `无限套餐`：删除「周配额 limit ≤ 0 …按无限处理」行，改为月度窗口未跟踪/缺失语义（`limit_month_total` 整块缺失 → `isUnlimited` / flowing glow，若该分支存在）。
   - §1 数据源选型补充一句：2026-12-25 起以响应内 `usages` 对象为配额来源（与官方 CLI `/usage` 同源），顶层 `usage` 为服务端遗留兼容块。
3. **§2 模块组成（第 30–36 行）**：第 36 行 `KimiResponseParser.swift # 响应解析 + 双窗口 rawData 构造` 改为新窗口说明。
4. **§3.2 响应结构（第 55–70 行）**：把主示例换成 §10 的 2026-12-25 实测结构（含 `usages` 块与 snake_case `used_ratio` / `reset_time`，标明 `user` / `parallel` / `totalQuota` 实测已不再返回）；2026-07-19 旧响应移到明确标注「历史存档（2026-07-19，适配前）」的子块，不冒充当前响应形态。
5. **§3.3 字段含义与关键设计点（第 72–86 行）**：
   - 字段表新增 `usages.limit_5h`、`usages.limit_month_total`、`usages.limit_month_code`（说明 Code 占比为 `monthTotal` 明细、非独立上限）、`booster_wallet`（加油包钱包，忽略）行；`usage` 行改为「服务端遗留块，本 App 已忽略，不参与解析与报错」；`limits[]` 说明按 D3 写为 5h 主源或回退源。
   - 明确字段类型差异：旧 `detail` 的 `limit/used` 是 string 数字；新 `usages` 的 `used_ratio` 是 **JSON number**（0–1 小数比例，非字符串百分比）；`reset_time` 为 snake_case 且实测秒级精度（`parseISO8601ToMs` 两种格式都兼容）。
   - 第 83 行关键设计点删去「周报无限」与「weekly 窗口」举例；补 `used_ratio`「键缺失按 0（防零值省略）、`null`/非数值抛错」规则与 policy key 必须等于完整 `MetricConfig.key` 的提醒。
6. **§4 解析后的 `rawData` 契约（第 89–107 行）**：
   - 表格删除 `kimi:weekly_percent` / `kimi:weekly_status` / `kimi:weekly_remaining` / `kimi:weekly_percent:end_time` 四行，替换为 `kimi:monthly`、`kimi:monthly:end_time`、`kimi:monthly:unlimited`（以及实际实现的可选调试键）及对应消费方（`RefreshService` 通用 mapper、UI `isUnlimited`）。
   - 第 106 行严格性段落改写为按窗口拆分的精确规则（5h `limit`/`used` 规则 + monthly `used_ratio` 规则 + 忽略 `usage` 的容错规则），并写明 `metricCycleEndPolicies` 的字典键分别是 `"kimi"` 与 `"kimi:monthly"`。
7. **§5 与 `Supplier` 协议对应（第 123–130 行）**：`MetricConfig` 示例改为新两个 key/window；第 130 行编辑器描述更新为 5h 与 `Monthly Window`（`kimiWindowDisplayName` 返回 `Monthly Window`）及默认勾选行为。
8. **§6 上层消费路径（第 134–157 行）**：
   - 第 138–149 行流程说明中 `MetricSnapshot(5h, weekly)`、`新百分比、颜色、weekly 照常使用本次响应`、`weekly 窗口` 等措辞改为新 metric 组合或 provider-neutral 表述（如 `MetricSnapshot` 列表、`其它 metric 的 percent/colorState/end_time 照常来自本次响应`）。
   - 第 153 行 `InstanceEditorView` 耦合点补充 `kimiWindowDisplayName` 与 `KimiSupplier.sanitizedMetrics` 过滤；在 `previousSlot` 说明后补一条持久化前置链路：`PersistenceService.loadInstances()` 在 `AppStateProxy` 与 `SettingsViewModel` 读取前先清洗存量 weekly `MetricConfig`。
9. **§7 错误处理表（第 160–170 行）**：删除「`limits` 空 / `usage` 缺失 → 周报无限」「weekly 不可解析」行；新增/替换为 `limit_month_total` 整块缺失（不抛错，写 `unlimited="true"`、`end_time="0"` 并声明 monthly retain 策略，不影响 5h）、`limit_month_total.used_ratio` 非数值或 `null`（抛 `RefreshError.parsingError`）、`used_ratio` 省略（按 0）、monthly `reset_time` 不可解析（写 `"0"` + retain 策略）；保留 JSON 失败、5h `limit`/`used` 异常与 HTTP 401 行。
10. **§8 测试覆盖（第 174–196 行）**：第 178–186 行 `KimiResponseParserTests` 列表按 §6.1 改写后的用例重写（去掉「周 limit=0 无限」「weekly 不可解析」等旧条目，加入 2026-12-25 fixture、monthly 比例/精度/clamp、缺省 0 与 `null` 抛错、忽略遗留 `usage`、双窗口 policy 互不污染等）；第 194 行「不会跨 weekly 等窗口借值」改为「不会跨不同 metric identity（如 5h 与 monthly）借值」，并补 `PersistenceServiceTests` 的存量 weekly 清洗测试说明。
11. **§9 风险点（第 199–206 行）**：第 206 行「新会员体系上线（官方已预告…）」改为已发生事实及后续风险（周限额已取消并适配；后续风险为 `/usages` 未公开端点再次演进、`limit_month_total` 口径调整或官方移除顶层 `usage` 遗留块——移除 `usage` 对本 App 已无影响）。补一句月度 `used_ratio` 直接给比例、不受 limit/used 绝对计数单位变化影响。
12. **§10 实机复测记录（含本次新增的 §10.4 日志隐私注意）**：§10.1–10.3 保留为证据存档，标题/引言可加「已据此完成适配」状态指针；**§10.4 在代码落地 D4 后更新为最终实际日志行为**（白名单 `body_summary` 或 `.private`，以及是否保留非 2xx 豁免）；内部链接已指向 `docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`。

**`docs/provider-interfaces/` 目录其余文件核查结论（无需改）**：
- 目录包含 `copilot.md`、`deepseek.md`、`kimi.md`、`minimax.md`、`minimax_api_return_ref.txt`、`opencode_go.md`、`opencode_workspace_resolver.md`。
- 全目录 `grep -i kimi` 除 `kimi.md` 外仅命中 `opencode_go.md:81`（说明 OpenCode 显示「并入通用 percent-only 分支（同 MiniMax / Kimi）」，与 Kimi 有哪些窗口无关），故**其它 API 契约文档无需修改**（`opencode_go.md:59,98` 的「无 PII」说的是 OpenCode 自己的错误体，保持不动）。

### 7.5 其它必须同步的文档与代码注释

| 文件 | 必须改的位置与内容 |
|---|---|
| `AGENTS.md` | §1 第 15 行 Kimi 监控维度：`5h 滚动限流窗口 + 周订阅配额百分比` → `5h 滚动限流窗口 + 月度共享额度百分比（无周限额）`（数据源列不变）。已核查：§2 本次已加入 `docs/plans/<issue-slug>/` 说明；§8 本次已加入日志 `.public` 边界与文档/fixture 脱敏规则；§3 目录树与 §5 测试策略只列供应商名，无 weekly 字样，不需改 |
| `README.md` | ① 第 30 行 Kimi 表格行（去掉 `weekly subscription quota`，改为 `5-hour rolling rate window + monthly shared quota usage percentage (Kimi membership)`）。② 第 63 行 Kimi Key 说明补一句「Kimi Code has no weekly cap; usage is subject to the shared monthly membership quota」。③ **第 118 行 Quick Start 第 3 步**：把「for other providers, metrics are pre-configured」改为准确表述（OpenCode 与 Kimi 可选窗口，如 `for OpenCode and Kimi, choose windows (5h / weekly / monthly for OpenCode; 5h / monthly for Kimi); other providers are pre-configured`）。④ **第 190 行 `Logging` 行**（当前写 `os.Logger, sensitive information automatically masked in production`）：表述过满（`.public` 插值不会自动打码），建议改为 `os.Logger with .private default redaction; public failure logs only emit non-sensitive fields or redacted numeric summaries`（在 D4 代码落地使之前提成立的同 commit 更新）。第 12–13 行 weekly 属 MiniMax 专属特性，不动 |
| `README_zh-CN.md` | ① 第 30 行 Kimi 表格行改为 `5 小时滚动限流窗口 + 月度共享额度用量百分比（Kimi 会员）`。② 第 62 行说明同步补「无周限额，受会员月度共享额度限制」。③ **第 117 行选择供应商步骤**：同步改为 OpenCode / Kimi 可勾选窗口（Kimi 为 `5 小时 / 每月共享额度`），其余供应商自动配置。④ **第 188 行 `日志` 行**（当前写「生产环境自动屏蔽敏感信息」）：同步改为准确表述（默认 `.private` 屏蔽，公开日志仅输出已确认无标识的字段或白名单数值摘要）。第 12–13 行 MiniMax weekly 不动 |
| `docs/kimi-api-failures-investigation.md` | **本次已完成**：文首紧急脱敏提示、§4 第 4 步禁止原样贴 `body=` 改写、§8/§9 失效注记与「KimiSupplier 响应无 PII」失效更正（历史原文保留并标注失效）。**代码落地 D4 时还需同 commit 完成**：把文首临时「待修复」提示更新为已修复状态说明，§3 诊断表补上当前实际日志形态（`body_summary` 或 `.private`），§9 Leak 表与正文去掉历史冲突并保留旧版教训；同时按 §7.7 范围外新增一条「取消 Kimi weekly 的历史注记」 |
| `ARCHITECTURE.md` §10 日志段落（第 1437–1454 行） | 当前写「API Key 和敏感值以 `privacy: .private` 记录」但未说明 `.public` 例外：在 D4 同 commit 补一句「`.public` 仅用于确认无凭证与账号标识的字段；Kimi 失败诊断只输出白名单数值摘要（或 `.private`），原始响应 body 不标 `.public`」 |
| `Utilities/Logger.swift`、`Network/Endpoint.swift`、`Network/NetworkClient.swift`（代码注释） | 按 §5.9 末「需同步清理的过时注释」清单逐条更新（去掉 `Kimi body 无 PII`、`currently just Kimi` 等过时表述） |
| `APIUsageStatus/Models/SupplierResponse.swift`（代码注释） | 第 49 行 doc comment 示例 `(e.g. "kimi", "kimi:weekly_percent")` → `(e.g. "kimi", "kimi:monthly")`（详见 §5.8） |
| 本计划文件（`docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan.md`） | 实施完成后仅更新文首状态为「已实施」并回填 D1/D2/D3/D4 最终决策与 PR 链接（保留方案对比与历史分析原文，不重写决策记录） |

### 7.6 已核查无需改动 / 不得误改的项（避免扩大清理范围）
- `docs/DEVELOPMENT_PLAN.md`：全文 grep 无 `Kimi` 匹配；第 292 行「自然天/周配额」是通用早期开发计划表述，不动。
- `docs/archived/`（含 `plans/tasks/TASKS.md`）：归档历史文档，不改。
- `README.md` / `README_zh-CN.md` 第 12–13 行、`docs/PRD.md` 第 101 / 108 / 556 / 667 行、`docs/ARCHITECTURE.md` 第 991 行：全部是 **MiniMax / GitHub Copilot** 的周配额机制描述，与 Kimi 无关，必须保留。
- `docs/provider-interfaces/opencode_go.md` 等其它供应商契约文档（见 §7.4 末核查）。
- 源码中的 `SlotViewData.weekly`、`WeeklyQuota`、MiniMax 自动发现 weekly（`RefreshService.swift:514`）、MiniMax/OpenCode 的 weekly `MetricConfig`（`InstanceEditorView.swift:253,640,654,682`）均保留不动。

### 7.7 提交前 `git grep` / 引用硬检查命令（可直接执行）

说明：迁移清洗代码必须用旧 key 识别存量脏数据，因此 `"kimi:weekly_percent"` 在实施后**不会也不应全仓为 0**；本计划把合法残留收敛到「`KimiSupplier.legacyWeeklyMetricKey` 单点常量定义 + 明确标注历史/迁移的说明段」，其余位置要求零命中（对应 AGENTS.md §7.3 的意图）：

```bash
# 1. 源码中旧 key 字面量：除 KimiSupplier 的 legacyWeeklyMetricKey 常量定义外应为 0 命中
git grep -n "kimi:weekly_percent" -- APIUsageStatus ':!tmp'
# 测试代码同理（测试用例若引用 KimiSupplier.legacyWeeklyMetricKey 常量则不会命中字面量）
git grep -n "kimi:weekly_percent" -- APIUsageStatusTests ':!tmp'

# 2. 现行文档中的 Kimi 周配额表述与旧 key：除明确标注「历史/已废弃/迁移清理」的段落外应为 0 命中
git grep -nE "kimi:weekly|周订阅配额|每周订阅配额|weekly subscription quota" -- docs README.md README_zh-CN.md AGENTS.md ':!docs/archived'
# 人工核对上述输出，只允许出现：
# - 本计划文档（docs/plans/fix-issue26/...）中的问题分析/迁移规则说明
# - docs/provider-interfaces/kimi.md 中明确标注「已废弃/遗留忽略/历史存档」的说明（若有）
# - docs/kimi-api-failures-investigation.md 中的 2026-08 历史记录及状态注记

# 3. 新 monthly 键与代码注释示例已就位
git grep -n "kimi:monthly" -- APIUsageStatus docs/provider-interfaces/kimi.md docs/ARCHITECTURE.md

# 4. 计划文档路径引用一致性：旧根路径引用必须为 0；新路径引用可被找到
grep -rn "docs/kimi-weekly-removal-monthly-quota-plan\.md" docs README*.md AGENTS.md || echo "OK: no stale root plan path"
grep -rn "docs/plans/fix-issue26/kimi-weekly-removal-monthly-quota-plan\.md" docs/provider-interfaces/kimi.md docs/kimi-api-failures-investigation.md
```
> 提示：新增的 `docs/plans/...` 文件在 `git add` 之前是 untracked 状态，`git grep` 搜不到它；未暂存前用 `grep -rn` 复核该文件内部自引用，暂存后 `git grep` 即可覆盖全部受控文件。

### 7.8 文档、计划、fixture 与截图脱敏规范及检查脚本

本节对应的长期项目规则已同步写入 `AGENTS.md` §8（本次一并修正了原文「生产环境敏感信息自动脱敏」的笼统表述——`os.Logger` 只对默认/显式 `.private` 插值打码，标了 `.public` 的内容不会自动脱敏）。

#### A. 分类处置标准

| 类别 | 具体内容 | 在文档 / 计划 / fixture / 日志中的处理规则 |
|---|---|---|
| **凭证与密钥（零容忍）** | API Key（如 `sk-...`）、OAuth `access_token` / `refresh_token`（JWT，`eyJ...`）、Session Cookie、完整 `Authorization: Bearer ...` 头、Keychain 取出的密码原文、PEM 私钥（`-----BEGIN ... PRIVATE KEY-----`） | **绝对禁止出现**。抓包/实机脚本只在内存中把 token 放进请求头，不写入临时文件、不回显终端、不粘贴到 issue/PR/文档。若真实凭证一旦进入 git 历史或公开 issue：**仅删文字不够，必须立即去供应商后台吊销并重建 Key / 撤销 OAuth 授权** |
| **账号与钱包标识（必须脱敏或省略）** | `userId`、`businessId`（企业/团队标识）、`walletId`、`booster_wallet.id`、`balance.id`、非全零真实 `subscriptionId`、邮箱、手机号、`device_id`、真实个人用户名路径 | 优先**整字段省略**（parser 不依赖这些字段）；若为说明 JSON 层级结构必须保留字段名，值统一写 `"..."` 或 `"<redacted>"`；贴日志时删掉整段 `body=` 或只贴白名单摘要 |
| **个人财务数值（示例用占位值）** | 加油包余额 `balance.amount` / `amountLeft` / `combinedMoneyLeft` / `combinedMoneyTotal`、个人自设 `monthlyChargeLimit` | 与解析月度配额无关，文档示例省略或写占位 `"0"`；不在公开文档记录个人真实钱包余额 |
| **可保留的非敏感契约字段** | `limit` / `used` / `remaining` / `used_ratio` / `percent`、`resetTime` / `reset_time`、窗口 `duration` / `timeUnit`、`membership.level`（如 `LEVEL_INTERMEDIATE`）、`region`、`status` 枚举、全零 UUID `00000000-0000-0000-0000-000000000000` | 可直接用于契约说明与测试 fixture，用来验证字段格式、字符串数字、秒级/小数秒时间解析等行为 |

#### B. 截图与文档附件（`docs/README_assets/`）
- 若文档需要附 CLI `/usage` 或控制台截图：截图前确认画面不含用户名/头像/邮箱、`userId`、API Key 明文、钱包余额；裁剪或打码后另存新文件（不要只叠一层半透明框，确保像素已不可逆覆盖）。
- 优先用文字表格和脱敏 JSON 表达契约，能不截图就不截图；新增图片后人工放大检查四角与页脚账号信息。

#### C. 提交前自动脱敏扫描脚本（可直接复制执行）
对本次改动/新增文档与测试文件跑正则扫描；脚本**只打印文件、行号与规则名**，命中值本身只输出长度不回显，避免二次泄露：

```bash
python3 - <<'PY'
import re, subprocess

# Use git ls-files --others so files inside brand-new untracked directories
# (e.g. docs/plans/<issue>/...) are listed individually, not collapsed to "?? dir/".
raw = subprocess.check_output(
    ["git", "ls-files", "-z", "--modified", "--others", "--exclude-standard"]
)
paths = [
    p for p in raw.decode("utf-8").split("\0") if p
    and p.endswith((".md", ".swift", ".json"))
    and not p.startswith(("tmp/", "docs/archived/"))
]

rules = {
    "PRIVATE_KEY": re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    "JWT": re.compile(r"\beyJ[A-Za-z0-9_-]{15,}\.[A-Za-z0-9_-]{5,}"),
    "SK_KEY": re.compile(r"\bsk-[A-Za-z0-9_-]{16,}\b"),
    "BEARER_INLINE": re.compile(r"Bearer\s+[A-Za-z0-9._-]{20,}"),
    "NON_PLACEHOLDER_USER_OR_WALLET_ID": re.compile(
        r'"(?:userId|walletId|businessId)"\s*:\s*"(?!\.\.\."|<redacted>|SENTINEL_|\$\{)[A-Za-z0-9_-]{6,}"'
    ),
    "EMAIL": re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"),
    "UUID_REVIEW": re.compile(r"\b(?!00000000-0000-0000-0000-000000000000\b)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"),
}

hits = 0
for p in sorted(set(paths)):
    try:
        lines = open(p, encoding="utf-8").read().splitlines()
    except (OSError, UnicodeDecodeError):
        continue
    for i, line in enumerate(lines, 1):
        for name, pat in rules.items():
            for m in pat.finditer(line):
                # Placeholder values like "..." are ignored by the negative lookahead above;
                # UUID_REVIEW / EMAIL are review triggers (some doc example UUIDs/emails may be intentional).
                hits += 1
                val = m.group(0)
                print(f"{p}:{i} [{name}] match_len={len(val)} (value hidden)")

print(f"scan done: {hits} review hit(s). For NON_PLACEHOLDER_* / JWT / SK_KEY any hit must be fixed or justified.")
PY
```
> 注意：① 正则只是兜底，不能替代人工审查（例如编造得像真 UUID 的占位串也会触发 `UUID_REVIEW`，需人工确认是合成示例而非抓包真值；反之非 JWT 格式的 opaque token 只能靠「禁止把 `Authorization` 值写入文件」的流程约束）。② 扫描脚本里包含了示例正则文本自身，若把脚本原样写进 `.md` 文档，`BEARER_INLINE` / `UUID_REVIEW` 可能匹配到文档里的说明文字，核对时排除脚本代码块本身即可。

#### D. 本次脱敏检查的实际执行结果（2026-12-25，脚本原样实测）
- **凭证类规则零命中**：对上述全部已改/新增文件运行 §7.8 C 脚本（已修正为 `git ls-files -z --modified --others --exclude-standard`，确保新目录 `docs/plans/` 内的未跟踪文件不会被折叠漏扫），`PRIVATE_KEY` / `JWT` / `SK_KEY` / `BEARER_INLINE` / `NON_PLACEHOLDER_USER_OR_WALLET_ID` / `EMAIL` 均为 **0 命中**。
- **2 个 review 命中均已人工复核为非真值**：最终实现阶段的完整文件扫描输出为 `scan done: 2 review hit(s)`，两条均为 `UUID_REVIEW`，命中 `docs/PRD.md` §3.8 原有用例 JSON 中既有的 RFC 4122 文档通用占位 UUID（`550e8400` 开头的示例串，因本次改了 §3.8 段落导致整个已修改文件被扫描，非本次新增，此处故意不写出完整 UUID 以免自引用再触发一次）。本次新增的 `.swift` 代码与测试哨兵字符串 **0 命中**。
- **迭代过程中被脚本实际抓到并清除的问题**（如实记录，验证脚本有效性）：① 首版脚本用 `git status --porcelain` 把未跟踪新目录折叠成 `?? docs/plans/`，漏扫了目录内新文件；改用 `git ls-files` 后立即在 §6.6 初稿抓到作者引用「旧测试 fixture 里的历史 `userId`」时把原值抄进了计划文档——已删除原值改为行号定位（印证了**写脱敏说明时引用原敏感值本身就是泄露**）。② 测试夹具里曾用一个 `@example.invalid` 形式的示例邮箱触发 1 次 `EMAIL` review，已将测试值改为无 `@` 的 `SENTINEL_EMAIL_LEAK_CHECK` 哨兵；后来在 §7.8 D 写这段复盘时又因为原样写出该示例邮箱触发 1 次自引用 `EMAIL` review，也已改为不含 `@` 的文字描述。脚本保持严格规则不放松。
- 其他收尾确认：① 计划里的 `cd` 命令已去掉硬编码本机绝对路径 `/Users/linletian/...`，改用 `cd "$(git rev-parse --show-toplevel)"`（`AGENTS.md` 第 72、112 行原有的绝对路径 `cd` 属仓库既有内容，未改动）。② 已修复**代码日志 + 文档指引共同导致的泄露面**（旧版 `KimiSupplier` `.public` 打印含 `booster_wallet.userId` 的前 512 字符 + 旧调查文档 §4 指引原样贴 `body=`）：本次实现已落地 D4 白名单摘要日志并收回 Kimi 非 2xx `.public` 豁免，文档已同步说明。③ `KimiResponseParserTests.swift` 初稿中既有的历史真实 `userId` 已在本次实现中删除（测试不再包含非占位 `userId`）。

---

## 8. 分阶段执行步骤与验收

### 执行拆分建议（严格服从 AGENTS.md §7.2 与 §7.3）
AGENTS.md 有两条硬约束：
- §7.2「改代码的同时改文档」：源码与文档必须**同 commit** 提交，不能代码先合、文档后补。
- §7.3「删代码先删文档」：被删除的机制在删除 commit 之前（或同一 commit 内）就必须清掉所有把它描述为现行实现的文档段落。

**推荐方案 A（首选）：一个原子 PR / 一个 commit 完成全部适配**
- 原因：weekly 移除与 monthly 新增改的是**同一组** parser `rawData` 键、`InstanceEditorView.kimiMetricOptions` 同一数组、`KimiResponseParserTests` 同一批 fixture 和 `kimi.md` §§1–9 同几张契约表。
- 内容：一次完成「Kimi 配额从 5h+weekly 切换为 5h+monthly（或所选默认）、存量实例幂等清理 weekly、**§5.9 日志脱敏修复（D4）与 §6.6 测试**、测试改写、PRD（含附录 E）/ 架构（含 §10 日志段）/ `kimi.md`（含 §10.4）/ `kimi-api-failures-investigation.md` 收尾 / README 双语（含日志行）/ AGENTS.md 同步」。只改一遍文档、一次跑全测试，不存在中间态文档失真。

**方案 B（如需拆小评审粒度，拆两个 commit）**：每个 commit 内部都必须源码+文档自洽，禁止把文档全部放到 Commit 2：
1. **Commit 1 — 取消 Kimi weekly、日志脱敏安全修复与存量迁移（文档同步收敛到「仅 5h 现行契约」）**
   - 代码：`KimiResponseParser` 删除 `usage` → weekly 解析与 `kimi:weekly_*` 发射；**同步落地 §5.9 日志脱敏（D4）与过时日志注释清理（安全修复越早合入越好，且本 commit 本来就在改 `KimiSupplier` 与 `KimiResponseParser`）**；`KimiSupplier.legacyWeeklyMetricKey` + `sanitizedMetrics` 纯函数；`PersistenceService.loadInstances` 幂等清洗并原子落盘；`InstanceEditorView` 移除 weekly 选项与兜底过滤（此时 `kimiMetricOptions` 暂只含 5h，monthly 选项在 Commit 2 加）。
   - 测试：同步改造 §6 中 weekly 相关用例 + **§6.6 脱敏测试**（monthly 断言若 Commit 2 才加，Commit 1 先断言「不发射任何 weekly 键」+ 5h 契约；若不想改两次 parser 测试，直接采用方案 A）。
   - **同 commit 文档（不可省略）**：`kimi.md` §§1–9 先改写为「仅 5h 现行契约、无 weekly、`usage` 已忽略」并删除全部现行 weekly 描述（满足 §7.3），`kimi.md` §10.4 同步改为实际日志行为；`PRD.md` §3.3/§3.5/§3.8（附录 E 可先写 5h 部分，monthly 段放 Commit 2 同 commit 写入）、`ARCHITECTURE.md` §2.8/§2.9/§3.1/§3.2/§12 **及 §10 日志段**、`AGENTS.md` §1、README 双语（含各自**日志说明行**）、`SupplierResponse.swift` 与 `Logger.swift`/`Endpoint.swift`/`NetworkClient.swift` 注释、`kimi-api-failures-investigation.md` §3/§4/§9 日志描述全部同步（去掉 weekly 现行表述并记录已落地的日志脱敏行为）。Commit 1 后跑全量测试确保绿。
2. **Commit 2 — 新增 monthly 查询与展示（文档同步加入 monthly 契约）**
   - 代码：parser 增加 `usages.limit_month_total` 解析、`:unlimited` 与 `kimi:monthly` retain policy；`RefreshService` 通用 `<key>:unlimited` 读取微调；`KimiSupplier` 日志补 monthly；`InstanceEditorView` 加 `Monthly Window` 选项；`UsageCardView.quotaWindowLabel` 补 `.kimi`；`SupplierResponse.swift` 示例更新（若 Commit 1 未改）；若采纳 D3，5h 优先 `limit_5h` 也在此 commit。
   - **同 commit 文档**：在 `kimi.md`、`PRD.md`（含附录 E 的 monthly 字段映射）、`ARCHITECTURE.md`、`AGENTS.md` §1、README 双语中加入 monthly 行与说明；本计划文首状态更新为「已实施」。
   - Commit 2 跑全量测试并执行 §7.7 全部 `git grep` 检查。

> 对比：方案 A 无中间态、少改一遍 fixture 与文档，最省事也最符合 §7 的字面要求；只有明确需要分批 review 时才用方案 B。

### 本地构建与测试命令（遵循 AGENTS.md §4/§5）
必须设置 `DEVELOPER_DIR`，derivedData 放 `./tmp/DerivedData`，测试必须带 `CODE_SIGNING_ALLOWED=NO`；禁止直接读取 xcodebuild 全量日志，输出重定向到文件后仅用 `grep` 过滤关键行：

```bash
# 在仓库 worktree 根目录执行（当前分支 fix/fix-issue26；worktree 目录名仍为 fix-fix-issue28，本次未改目录名）
cd "$(git rev-parse --show-toplevel)"
mkdir -p ./tmp

# 单元测试（完整）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project APIUsageStatus.xcodeproj \
  -scheme APIUsageStatus \
  -configuration Debug \
  -derivedDataPath ./tmp/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  test > ./tmp/kimi_test.log 2>&1; echo "exit=$?"

grep -E "error:|warning:|Test Suite|failed|passed|Executed .* tests" ./tmp/kimi_test.log | tail -60

# Release 构建 + ad-hoc 签名（部署前）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project APIUsageStatus.xcodeproj \
  -scheme APIUsageStatus \
  -configuration Release \
  -derivedDataPath ./tmp/DerivedData \
  build > ./tmp/kimi_release_build.log 2>&1; echo "exit=$?"

ditto tmp/DerivedData/Build/Products/Release/APIUsageStatus.app APIUsageStatus.app
codesign --force --sign - APIUsageStatus.app
```
（`./tmp/` 已在本项目 gitignore 范围内；部署到 `/Applications` 按 AGENTS.md 由用户手动执行。）

### 端到端验收清单
1. 全部单元测试通过（重点：`KimiResponseParserTests`、`RefreshServiceMappingTests`、`PersistenceServiceTests`、`SchemaVersionTests`、现有菜单栏快照测试）。
2. 本机现有 Kimi Allegro 实例（当前 `instances.json` 含 `KM5` + `KMW`）升级后：
   - 首次启动/打开设置后，`instances.json` 中该实例不再含 `kimi:weekly_percent`，`schema_version` 仍为 2，5h 的 `KM5` 保留，其余实例与 Keychain 不受影响；
   - 菜单栏不再出现 `KMW` weekly 槽位，也没有残留的永久 `0%` Weekly 行；
   - 卡片与菜单栏的 5h 百分比、倒计时与官方 CLI `/usage` 的 `5h limit` 处于同一量级（若采纳 D3，百分比数值直接吻合到小数位）。
3. 若落地 monthly：
   - 编辑器 Kimi 指标列表只出现 `5-Hour Window` 和 `Monthly Window`（无 `Weekly Window`），可分别勾选和设置短名；
   - 勾选 monthly 后，卡片显示 `Monthly` 行、已用百分比（实机当前约 `61.8%` 量级，随使用变动）与月度重置倒计时（对齐 `limit_month_total.reset_time`），菜单栏对应槽位显示月已用百分比；
   - 模拟 `limit_month_total` 缺失响应时显示无限样式且不导致 5h 刷新失败；模拟 `used_ratio` 非数值时本次刷新报错并保留旧缓存（走既有失败缓存机制），不显示假 0%。
4. **日志与文档脱敏验收（§5.9 / §6.6 / §7.8）**：
   - `KimiResponseParserTests` 的脱敏用例（哨兵 `userId` / `walletId` / `businessId` 零泄露、非 JSON 不回显原文、旧 fixture 已无真实 `userId`）全部通过。
   - 本机用 `log show --predicate 'subsystem == "com.example.APIUsageStatus" AND category == "supplier"' --last 10m`（**不加 `--private`**）检查：
     - 若 L1：日志只含 `body_summary=` 纯数值/固定标签摘要，不含 `booster_wallet` 原文或任何真实 `userId`；非 2xx 路径日志的 `body=` 显示 `<private>`（因为 Kimi 已关闭 `exposesFailureBodyInLog`）。验证非 2xx 时用代码/单测传入**虚构测试 Key 字符串**触发 401，不要改动 Keychain 里正在使用的真实 API Key。
     - 若 L2：解析失败日志里的 `body=` 显示 `<private>`，非 2xx `body=` 同样为 `<private>`。
   - 提交前运行 §7.8 脱敏扫描脚本：凭证类规则零命中；UUID / 哨兵等 review 命中逐条确认均为合成占位或测试哨兵。
   - 确认 `docs/kimi-api-failures-investigation.md` 正文 §3/§4/§9 已更新为实施后的真实日志形态，移除或改写「代码尚未修复」的临时紧急提示（保留「旧版 `.public` body 含 userId，历史日志/旧 issue 不得直接复制」的历史提醒）。

---

## 9. 待确认决策点（均已给出推荐默认值，可直接按默认值开工）

| 编号 | 问题 | 推荐默认 | 备选 |
|---|---|---|---|
| D1 | 存量含 weekly 的实例如何处理槽位？ | **M1**：只删 weekly，不自动给老实例塞 monthly；新实例默认 `5h + monthly`（若清洗后 weekly 是唯一 metric，则兜底保留默认 5h） | **M2**：把含 weekly 的实例的 weekly 槽位替换为 monthly（继承 `displayInMenuBar`，`shortName` 重置为 `nil`），老用户无感从周切到月 |
| D2 | monthly 展示哪个字段？ | **只展示 `limit_month_total`**（月度共享总额度，与官方 CLI `Monthly limit` 一致，`window: "monthly"`，卡片标签 `Monthly`） | 额外再展示 `limit_month_code` 明细（需解决同 group 同 window 短名冲突，不推荐本期做） |
| D3 | 5h 是否顺带改用 `usages.limit_5h.used_ratio` 优先？ | **采纳**：优先 `limit_5h`（精度更高、与 CLI 同源），`limits[]` 300min 作回退 | 保留纯 `limits[]` 解析不动，最小化 5h 行为变化 |
| D4 | 失败诊断日志脱敏方式（§5.9，脱敏检查新增必修项） | **L1 白名单纯数值/固定标签摘要**（`body_summary=`，不回显任何响应字符串值）+ 关闭 Kimi `exposesFailureBodyInLog` 非 2xx `.public` 豁免；`numericValue` 抛错文案不回显 `value` 原文 | **L2**：解析失败 `body` 改为 `.private` + 关闭 `exposesFailureBodyInLog`（代码改动更少，普通 `log show` 看不到配额结构细节） |

---

## 10. 风险与缓解

| 风险 | 影响 | 缓解措施 |
|---|---|---|
| **（已证实）`KimiSupplier` `.public` 失败日志含 `booster_wallet.userId` / 钱包 ID，旧文档又指引用户原样贴 `body=`** | 本机公开系统日志持久留存 `userId`；按文档操作会把真实 `userId` 泄露到公开 GitHub issue | 已在旧调查文档和 `kimi.md` §10.4 加即时防误贴警告；随代码落地 D4（推荐 L1 白名单纯数值摘要 + 收回非 2xx `.public` 豁免），并补哨兵零泄露单测与 `log show` 验收（§5.9 / §6.6 / §8） |
| `/coding/v1/usages` 未在公开 API 文档列出，未来可能再次改结构 | 月度字段缺失或改名 | `limit_month_total` 整块缺失走 `unlimited` + retain 倒计时，不让 5h 陪葬；`used_ratio` 存在但非数值严格抛 `parsingError` 并按 D4 的安全摘要/`.private` 路径打日志，避免假 0% 误报安全 |
| `used_ratio` 在月初零消耗时被服务端省略（proto3 零值省略） | 月初显示解析失败或丢月度行 | parser 对「键缺失」按 0 处理、仅对「`null`/非数值」抛错，已提前覆盖此边界（CLI 的 `parseQuotaEntry` 对缺 `used_ratio` 会返回 undefined 隐藏整行，本 App 处理比 CLI 更稳） |
| `used_ratio` 精度高于整数百分比导致与旧 5h 数值跳变（如 10.0% → 10.3%） | 用户看到小幅数值变化 | 属更真实的数据（与官方 CLI 一致），在文档中说明来源切换；阈值告警按连续百分比计算不受影响 |
| 清洗存量 `metrics` 时覆盖用户刚在设置页的未保存修改 | 设置页草稿被覆盖 | 清洗只发生在 `loadInstances()`（App 启动初始化与设置页 `load()` 读取时，均在用户编辑前完成），`saveInstances` 只在发现脏数据时执行一次；运行中的 `SettingsViewModel` 不会在后台被异步重载覆盖草稿 |
| 降级到旧版本 App | 旧版本重新解析 `usage` 并重新展示 weekly（若用户手动在旧版加了 weekly），且旧版仍带 `.public` body 日志 | 预期内的旧版行为；新版本 `instances.json` 格式未变，不损坏文件，Keychain 不动；若降级期间发生解析失败，同样注意不要外贴旧版 `body=` 日志 |
