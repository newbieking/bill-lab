# 账单 / 结算体系 修订版设计说明（终版）

> 基线：第一轮评审的 P0 / P1 结论 + 用户确认「采用主流系统处理方式，项目目的为学习主流账单设计」。
> 本文是**终版**：第 8 节 Q1–Q8 已全部按主流做法敲定，不再有待拍板项。
> 全部 SQL 在 PostgreSQL 16 实跑通过（`01 → 02 → 03 → 04 → 05`），实测数据见第 9 节。
> 主流系统的分层、术语对照与厂商出处见 `LEARNING.md`。

## 1. 交付物与加载顺序

| 文件 | 内容 |
|---|---|
| `LEARNING.md` | 主流账单系统学习导览：五层结构、术语真名、分录示例、厂商做法与出处 |
| `sql/01_schema.sql` | 域类型、币种主数据、规则配置、业务表、状态流转种子、价外税三字段 |
| `sql/02_guards.sql` | 业务层守卫、幂等封装、最小货币单位换算、行级舍入、币种精度校验 |
| `sql/03_acceptance.sql` | 业务层可执行断言（T1–T22 主路径 + 撤销流程） |
| `sql/04_ledger.sql` | **会计凭证层**：科目表、科目确定规则、凭证头/分录、借贷平衡、过账 API、权限、总账视图 |
| `sql/05_ledger_acceptance.sql` | 凭证层断言：借贷平衡、冲销、期间、权限、子总账对账、Q2 三步流程 |
| `REVIEW.md` | 本文：决策、不变式、状态机、事务逻辑、边界、实测结果 |

加载顺序固定 `01 → 02 → 03 → 04 → 05`。目标 PostgreSQL 14+（用到 `GENERATED ... STORED`、约束触发器、`INCLUDE` 索引）。

## 2. 关键决策

| 编号 | 决策 | 理由 | 与原稿的差异 / 代价 |
|---|---|---|---|
| D1 | 单一余额不变式统一红冲与核销：`open = amount − red_reserved − settled ≥ 0`，落为 `ck_bill_open` | 修 P0-1；`settle_status` 按 `net = amount − red_reserved` 重算 | 新增 3 个投影列 |
| D2 | 红字在 **DRAFT 即占用额度**，过期/取消释放预留 | 修 P0-4；并发两笔待确认红冲不会双双通过 | `red_posted` 只统计 POSTED，用于账务净额 |
| D3 | `signed_amount` 只由 `direction` 定符号；RED.direction 由触发器强制反转 | 修 P0-2 双重取反 | 红字的 direction/currency/bill_type/root 全部继承蓝字 |
| D4 | `writeoff_record + writeoff_allocation` 作为**通用核销事实**，充抵只是 `source_type='OFFSET'` | 修 P0-3；对齐主流 AR 的单一「收款应用 / 清账」事实表 | 删独立 `offset_allocation` 表，保留同名兼容视图，读路径不变 |
| D5 | 充抵来源统一为 `source_account`（真实 FK） | 消除多态关联与双路径 | 删 `offset_request.target_id`，多目标一律走分配行 |
| D6 | 事实行只追加，撤销写 `direction='REVERSAL'` 的新行 | 落实「账史不可改」 | 不再把 POSTED 单据直接置 CANCELLED |
| D7 | 单据头可变但每次状态流转写 `audit_event`；枚举用 DOMAIN 落 DDL | 修 P1-2 / P1-3 | 初始状态必须 DRAFT，流转必须命中 `state_transition` |
| D8 | `biz_date` + `period_close`；过账校验期间未封账 | 修 P1-8 跨期红冲 | 写入接口必须传业务日期 |
| **D9** | **补会计凭证/总账层**：`gl_account / posting_rule / gl_voucher / gl_entry`，业务过账自动生成凭证，`Σ借 = Σ贷` 由延迟约束兜底；红字是借贷反向的独立凭证 | 主流财务系统骨架，也是本项目的学习目的；上一版只做了业务层与子账层 | 新增 4 表 + 科目确定规则 + 3 个总账视图 |
| **D10** | **规则配置化**：`currency_def`（ISO minor units）+ `biz_rule`（确认期、舍入、尾差、税口径、清账策略） | 主流 ERP 用配置而非硬编码；72h 来自数电票规则而非拍脑袋 | 72h 改为可覆盖；新增 2 张主数据表 |
| **D11** | **价外税三字段**：`amount = gross`、`tax_amount`、`net_amount = gross − tax`（生成列） | 对齐中国增值税发票「金额 / 税额 / 价税合计」 | 税额不再隐含在金额里；税率按 net 计算 |
| **D12** | **服务端过账 API + 权限隔离**：7 个 `SECURITY DEFINER` PL/pgSQL 函数 + `bill_app` 只读角色 | 对齐 SAP BAPI / Oracle `AR_RECEIPT_API_PUB`；应用层不得直接写账务表 | 应用代码只能调用函数，直接 INSERT 凭证会被拒绝 |

## 3. 评审问题 → 落地方式

| 编号 | 原问题 | 落地位置 | 验证 |
|---|---|---|---|
| P0-1 | 可核销额未扣红字 | `ck_bill_open` + `fn_wa_after` + `fn_calc_settle_status` | T14 / T15 |
| P0-2 | `signed_amount` 双重取反 | 生成列只认 `direction`；`fn_bill_before` 强制 RED 反方向 | T17（故意传 `IN`，落库 `OUT`，`signed_amount = −20`） |
| P0-3 | 概念层承诺 > DDL 能力 | `source_account / account_transaction / payment_receipt / writeoff_record` | T14 / T16 / 收款单已核销额上限 |
| P0-4 | 只统计 POSTED 留并发口子 | `red_reserved_amount` 在红字 INSERT 即累加 | T18（两笔 80 待确认红冲，第二笔创建即被拒） |
| P1-1 | 跨租户引用 | 所有 FK 为 `(tenant_id, id)` 复合外键 | T20 CROSS_TENANT |
| P1-2 | 枚举只在文档 | 17 个 DOMAIN + 状态流转表 + 交叉 CHECK | T1–T3 |
| P1-3 | 「只追加」被可变字段推翻 | D6 分层 + `audit_event` | T21 APPEND_ONLY / T22 |
| P1-4 | 状态机无守卫 | `state_transition` + 三个 before 触发器 | T22 |
| P1-5 | 红字链 / `root_bill_id` 未定义 | BLUE 的 root 恒 NULL；RED 只能引用 BLUE | T20 NESTED_RED |
| P1-6 | 双路径 + 多态关联 | D5 | — |
| P1-7 | 幂等键可空 / 不校验请求体 | `idempotency_record(scope, key, request_hash, state)` | T19 IDEMPOTENCY_CONFLICT |
| P1-8 | 缺期间与审计 | `biz_date / period_close / audit_event / approved_by / posted_by` | 期间封账守卫、审计日志条数 |
| P2 | 索引、头行汇总、币种 | 部分/覆盖索引；延迟约束校验头行汇总与行级累计；币种一致性 | T12 / T20 |
| **新** | 缺会计凭证层 | D9；`ctg_gv_balance` / `ctg_ge_balance` | 05：不平凭证被 `GL_UNBALANCED` 拒绝 |
| **新** | 币种最小单位 / 行级舍入 | D10 + `fn_round_lines` / `fn_money_scale_guard` | 05：JPY 100.50 被拒；Stripe 行级舍入样例 |
| **新** | 已清账账单红冲 | D12 + 三步流程 | 05：Q2 全流程后 `SETTLED` 且子总账 difference = 0 |

## 4. 统一不变式

```
业务层：open_amount(bill) = amount − red_reserved_amount − settled_amount   ≥ 0
        red_reserved = Σ 未终结红字（含 DRAFT/PENDING/CONFIRMED/POSTED）
        red_posted   = Σ 仅 POSTED 红字                       -- 账务净额口径
        settled      = Σ ± writeoff_allocation（APPLY 为正，REVERSAL 为负）
        net_amount   = amount − tax_amount                    -- 不含税金额
        settle_status 按 (amount − red_reserved) 作分母重算

凭证层：对每张 gl_voucher，COMMIT 时
        Σ amount(DEBIT) = Σ amount(CREDIT)     且   Σ amount_minor 借贷差 = 0
        amount > 0，方向由 side 表达；分录行 ≥ 2

对账层：应收统驭科目 1122 余额 = Σ(蓝字 amount − red_posted − settled)
        bill_projection_check 恒为空
```

- 红冲与核销**消费同一个 `open_amount`**，任何一处超额都会撞 `ck_bill_open`。
- `signed_amount` 是逐行代数值，草稿/作废/过期行也有值；净额统计一律走 `bill_ledger`（只含 POSTED）。
- 真正的总账口径走 `gl_trial_balance`（按科目、含冲销凭证），`bill_ledger` 只是单主体业务净额视图。

## 5. 状态机（`state_transition` 种子）

| 实体 | 合法流转 |
|---|---|
| BILL_BLUE | `DRAFT → CONFIRMED → POSTED`；`DRAFT/CONFIRMED → CANCELLED`。**POSTED 无出边** |
| BILL_RED | 免确认 `DRAFT → CONFIRMED → POSTED`；需确认 `DRAFT → PENDING_CONFIRM → CONFIRMED → POSTED`；`PENDING_CONFIRM → EXPIRED/CANCELLED`。**POSTED 不可 CANCELLED** |
| OFFSET_REQUEST | `DRAFT → PENDING_APPROVAL → POSTED → REVERSED`；`DRAFT/PENDING_APPROVAL → CANCELLED` |
| WRITEOFF_RECORD | `POSTED → REVERSED` |
| GL_VOUCHER | `POSTED → REVERSED`（仅状态可变，其余字段与删除一律禁止） |

`PENDING_CONFIRM` 的 `confirm_deadline` 取 `biz_rule.RED_CONFIRM_HOURS`（全局默认 72h，对应数电票红字确认单；租户可覆盖）；`expire_red_bills()` 定时置 EXPIRED 并释放预留额度。

## 6. 事务逻辑（伪代码 / 已服务端化）

### 6.1 通用前置

```
with transaction:
    (is_new, existing_id) = claim_idempotency(tenant, scope, key, sha256(canonical_body), actor, body)
    if not is_new: return existing_id        # 同键不同 hash -> 409 IDEMPOTENCY_CONFLICT
    ... 业务 ...
    complete_idempotency(tenant, scope, key, result_type, new_id)
    # COMMIT 时延迟约束：头行汇总 / 税额累计 / 分配汇总 / 借贷平衡
```

`version` 由应用层显式管理，触发器不自增（避免内部投影更新误触发乐观锁冲突）。

### 6.2 蓝字创建与过账

```
insert bill(status=DRAFT, entry_type=BLUE, amount=gross, tax_amount, currency,
            direction, bill_type, biz_type, biz_date, party_id, ...)
for each line: insert bill_line(amount=gross, tax_amount)   # original_line_id 必须 NULL
UPDATE status='CONFIRMED' -> 'POSTED'
# 触发器：期间未封账；COMMIT 校验 Σline = 头
# AFTER UPDATE POSTED 触发器自动 gl_post_from_bill()：
#   借 1122 gross / 贷 6001 net + 贷 222101 tax
```

### 6.3 红字创建（`create_red_bill()`，Q6/Q7/Q8）

```
1. 幂等检查；锁蓝字 FOR UPDATE，校验 BLUE + POSTED
2. amount ≤ bill_open_amount()；税额累计 ≤ 蓝字税额
3. INVOICE_ERROR：仅首次、必须全额；其他原因允许部分多次
4. 按蓝字各行的「剩余可冲额」比例分摊金额与税额
   fn_round_lines() 行级舍入，尾差归最后一行，保证 Σ行 = 头
5. INSERT RED bill（DRAFT 即预留额度） + bill_line(original_line_id)
6. need_confirm → PENDING_CONFIRM（配置化 deadline）；否则 CONFIRMED → POSTED
   POSTED 自动生成 CREDIT_NOTE 凭证：借贷与蓝字完全对调
```

### 6.4 充抵 / 收款核销过账

```
1. 幂等；锁充抵单/来源账户/目标账单（固定加锁顺序避免死锁）
2. 校验来源可用余额、目标 BLUE+POSTED、同币种、bill_open_amount ≥ allocated
3. INSERT writeoff_record(POSTED) + 逐条 writeoff_allocation(APPLY)
   触发器维护 bill.settled_amount 与 settle_status；超额撞 ck_bill_open
4. 扣减来源账户 + 追加 account_transaction
5. gl_post_from_writeoff()：按每条分配生成一组清账分录
6. COMMIT：Σallocation = writeoff_record.amount；Σ借 = Σ贷
```

`apply_payment_writeoff()` 已把上述逻辑封装为服务端函数；充抵是同一种核销事实的 `source_type='OFFSET'`。

### 6.5 撤销（只追加）

```
INSERT writeoff_record(source_type='REVERSAL', reversal_of_id=原单, amount=原额)
for each 原 APPLY 分配: INSERT writeoff_allocation(direction='REVERSAL')
UPDATE 原核销单 status='REVERSED'；来源账户回冲 + 追加流水
gl_post_from_writeoff() 生成反向清账凭证
# 任何事实行都不被 UPDATE/DELETE
```

### 6.6 已清账账单红冲：主流三步（Q2）

```
直接红冲           -> 拒绝 RED_EXCEEDS_OPEN
reset_clearing(清账凭证)   [SAP FBRA / Oracle unapply]
create_red_bill(...)       [SAP FB08 / credit memo]
apply_payment_writeoff(...) [SAP F-32 / Oracle apply]
```

`reset_clearing()` 按**整张清账凭证**反冲（而不是按单笔账单偷偷改），与 Oracle unapply「重新打开被结清的每张交易」一致；反冲日期所在期间必须开放（Oracle 也在原期间关闭时改用开放期间日期）。

### 6.7 凭证冲销（`gl_reverse_voucher()`）

```
锁原凭证；必须 POSTED、非冲销凭证、原因必填、期间未封账
原凭证 status -> REVERSED（分录一行不动）
INSERT 新凭证 voucher_type='REVERSAL'，reversal_of_id=原凭证
逐行复制分录但 side 借贷对调，金额与科目不变
```

### 6.8 权限

```
bill_app: GRANT SELECT ON ALL TABLES + EXECUTE ON 过账函数
         直接 INSERT/UPDATE/DELETE 账务表 -> permission denied
         调用 SECURITY DEFINER 函数 -> 允许（函数内完成全部校验）
```

## 7. 范围边界

**本版已补**：会计凭证与借贷分录、科目表与科目确定规则、试算平衡、子总账对账、凭证冲销、币种主数据与最小单位、规则配置化、价外税三字段、行级舍入、服务端过账 API 与权限隔离。

**明确不做**（各自需要独立来源单据、审批流或报表体系，不宜塞进 `bill`）：多账簿/多会计准则、外币折算与汇兑损益、税码税率引擎与申报、审批工作流与职责分离、授信/账龄/坏账/催收、结算与清算、退款、对账文件与勾对、计提/摊销/期末结转、多组织公司间往来（对应 Q3）、财务报表体系、凭证归档。

## 8. Q1–Q8 决策（按主流系统做法敲定）

| # | 问题 | 主流做法 | 本项目采用 | 落点 / 依据 |
|---|---|---|---|---|
| Q1 | `offset_allocation` 是否合并进 `writeoff_allocation` | Oracle AR 用单一 receipt application 表；SAP 清账关系集中在清账凭证与行项目 | **保持合并**，不退回双事实表 | D4；`offset_allocation` 兼容视图保住读路径 |
| Q2 | 已全额核销账单能否红冲 | SAP：FBRA 重置清账 → FB08 冲销 → F-32 重新清账；Oracle：unapply → apply | **不自动回冲**，显式三步；`reset_clearing()` 按整张清账凭证反冲 | `reset_clearing` / `create_red_bill` / `apply_payment_writeoff`；05 全流程实测 |
| Q3 | 跨主体充抵 | 走公司间往来 transfer + 审批，不静默对冲 | **保持强制同 party** | `fn_offset_before` PARTY_MISMATCH；`biz_rule.CROSS_PARTY_OFFSET=false` |
| Q4 | 价内税还是价外税 | 中国增值税发票：金额（不含税）+ 税额 = 价税合计 | **价外税**：`amount=gross`、`net_amount` 生成列、`tax_amount` 独立 | `bill_tax_breakdown`；`ck_bill_tax` 保留（`gross ≥ net`） |
| Q5 | 币种最小单位 | Stripe / ISO 4217：金额用最小货币单位整数，JPY 0 位、KWD 3 位 | **`currency_def` + `gl_entry.amount_minor BIGINT` + 精度守卫**；业务层 NUMERIC 保留并在文档写明生产迁移路径 | `money_to_minor` / `fn_money_scale_guard`；05 拒 JPY 100.50 |
| Q6 | 红字确认时限 | 数电票红字确认单 72 小时未确认自动作废；未做用途/入账确认的可直接全额红冲 | **配置化** `RED_CONFIRM_HOURS`（默认 72，租户可覆盖）；只有需对方确认才进 `PENDING_CONFIRM` | `biz_rule` / `fn_bill_before`；05 用租户 24h 实测 |
| Q7 | 事务伪代码是否服务端化 | SAP BAPI、Oracle `AR_RECEIPT_API_PUB.APPLY/UNAPPLY`：只能走 API 过账 | **全部落成 PL/pgSQL 函数 + 权限隔离** | 7 个 `SECURITY DEFINER` 函数 + `bill_app`；05 实测直接写被拒 |
| Q8 | 舍入与尾差归属 | Stripe：税额按行先舍入到最小单位再汇总 | **行级舍入 + 尾差归最后一行** | `fn_round_lines()`；`create_red_bill` 按行分摊时真实使用 |

## 9. 实测结果（PostgreSQL 16）

```
01_schema.sql          OK
02_guards.sql          OK
03_acceptance.sql      OK
04_ledger.sql          OK
05_ledger_acceptance.sql OK   （退出码 0，无 ERROR / TEST_FAIL）
```

| 指标 | 值 |
|---|---|
| 数据库对象 | 21 表 / 6 视图 / 42 函数（含 2 个测试辅助）/ 32 触发器 |
| 账务数据 | 12 张凭证 / 29 条分录 / 7 张账单 / 5 张核销单 / 16 条审计事件 |
| 试算平衡 | Σ借 `600.00` = Σ贷 `600.00` |
| 子总账对账 | 应收总账 `180.00` = 子账未清项 `180.00`，difference `0.00` |
| 投影漂移 | `bill_projection_check` = 0 行 |
| 业务净额 | `bill_ledger` = `210.00`（只含 POSTED；待确认/过期红字不计入） |

关键账单状态：

| 账单 | 类型 | 状态 | gross | net | tax | signed | red_reserved | red_posted | settled | settle_status | open |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 1001 B001 | BLUE | POSTED | 100 | 90 | 10 | +100 | 20 | 20 | 0 | UNSETTLED | 80 |
| 1002 B002 | BLUE | POSTED | 50 | 45 | 5 | +50 | 20 | 20 | 30 | **SETTLED** | 0 |
| 1003 B003 | BLUE | POSTED | 100 | 90 | 10 | +100 | 10 | 0 | 0 | UNSETTLED | 90 |
| 1101 R001 | RED | POSTED | 20 | 18 | 2 | **−20** | — | — | — | — | — |
| 9 R-Q2 | RED | POSTED | 20 | 18 | 2 | −20 | — | — | — | — | — |
| 10 R-CONFIG | RED | PENDING_CONFIRM | 10 | 9 | 1 | −10 | — | — | — | — | — |
| 1102 R002 | RED | EXPIRED | 80 | 72 | 8 | −80（不计入总账） | — | — | — | — | — |

1002 是 Q2 主流程的结果：反清账 50 → 红冲 20 → 重新清账 30，`50 − 20 − 30 = 0`；1003 的 `open = 90` 说明待确认红字仍占预留但不进账务净额。

## 10. 后续路线（按学习价值排序）

1. 读 `LEARNING.md` 第 3、6 节，对照 `gl_trial_balance` / `gl_subledger_check` 把分录与余额手工算一遍。
2. 补并发测试：两个事务同时红冲同一蓝字、同时清账同一账单（验证 `FOR UPDATE` 串行化与 `version` 冲突）。
3. 补「审批工作流 / 职责分离」：制单、复核、过账三人分离，对应主流 ERP 的内控要求。
4. 补外币折算与多账簿，理解 `currency_def` 与汇率表、汇兑损益的关系。
5. 把业务层金额整体改为 `BIGINT` 最小单位，去掉 `NUMERIC` 与 `fn_money_scale_guard`，对齐 Stripe 口径。
6. 补账龄 / 坏账核销 / 退款 / 结算，观察它们如何各自生成凭证而不污染 `bill`。

---

## 11. 前端学习工作台（本轮新增）

| 文件 | 作用 |
|---|---|
| `sql/06_demo_seed.sql` | 应用角色 `bill_clerk`、8 个 `SECURITY DEFINER` 函数（充值 / 充抵 / 期间 / 过期 / 重置 / 2 个违规实验）、演示数据种子与一键重置 |
| `app/server.js` | Node + `pg` REST 服务：单事务执行动作、16 张表/视图 before/after 行级 diff、原样回传数据库错误 |
| `app/web/index.html` / `style.css` / `app.js` | 零构建单页工作台：5 章 22 步业务剧本、五层数据下钻、SQL 与变化、规则实验室、学习地图 |
| `app/package.json` | `npm start` 启动（端口 8787） |

架构：`浏览器 → REST API → bill_clerk → PostgreSQL(15432)`。`bill_clerk` 能制单、能改业务单据状态，但对 `writeoff_* / account_transaction / gl_*` 只有 `SELECT`；所有过账走 `SECURITY DEFINER` 函数。原 `bill_app` 仍是 NOLOGIN 的只读模板角色，验收库不受影响。

验证：应用库 `bill-app-db` 加载 `01 → 02 → 04 → 06`；浏览器环境一键跑完 22 步（`22 / 22`，无脚本错误），主流程借贷始终相等、投影漂移 0 行；10 个规则实验全部被数据库准确拒绝。验收库 `bill-pg-check` 的 `01 → 05` 全绿结果保持独立。
