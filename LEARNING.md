# 主流账单系统设计 · 学习导览

> 本项目的目标不是自己发明一套账单表，而是用一份能真实运行的 PostgreSQL 模型，复现主流
> ERP / 财务 / 支付系统的账单骨架。本文解释「主流系统为什么这么做」，以及每个概念在本项目
> 里落在哪张表、哪个函数、哪条断言上。配套终版说明见 `REVIEW.md`。

---

## 0. 一句话抓住本质

**主流系统不是「一张 bill 表 + 几个状态」，而是「业务单据 → 会计凭证 → 子账未清项 → 总账/期间 → 对账」五层。**
所有纠错动作都是**追加一张新凭证**，不是**改掉一行旧记录**。

由此推出三条最容易做错的判断：

| 直觉做法 | 主流做法 |
|---|---|
| 红冲 = 把金额改成负数 | 红冲 = 一张借贷反向的独立凭证，金额仍是正数 |
| 撤销 = 把状态改回 CANCELLED | 撤销 = 追加一张冲销凭证，原凭证留痕并置 REVERSED |
| 已结清的账单要红冲 = 自动把核销退回去 | 先**反清账**（FBRA / unapply）→ 红冲 → **重新清账**（F-32 / apply） |

---

## 1. 五层结构与本项目落点

| 层 | 回答的问题 | 主流系统载体 | 本项目 |
|---|---|---|---|
| 1 业务单据 | 发生了什么生意 | 销售订单、发票、收款单、红字确认单 | `bill` / `bill_line` / `payment_receipt` / `offset_request` |
| 2 会计凭证 | 这笔生意怎么记账 | 凭证头 + 借贷分录（SAP BKPF/BSEG） | `gl_voucher` / `gl_entry` / `posting_rule` |
| 3 子账未清项 | 哪笔账还欠多少 | AR/AP open item、清账凭证 | `bill.open_amount` / `writeoff_record` / `writeoff_allocation` |
| 4 总账与期间 | 科目余额、这个月能不能记 | 科目表、期间开关、试算平衡 | `gl_account` / `gl_trial_balance` / `period_close` |
| 5 对账与报表 | 双方一致吗、账平吗 | 子总账核对、账龄、审计链 | `gl_subledger_check` / `bill_projection_check` / `audit_event` |

**分层的关键收益**：业务层可以按产品需求快速改，账务层不能改；两者通过「科目确定规则」解耦。
`bill` 里没有借贷科目，改账单展示逻辑不会碰总账；`posting_rule` 里换科目，也不用改业务表。

---

## 2. 三个词在主流系统里的真名

| 本项目 | SAP FI/SD | Oracle Receivables | 中国数电票 | 本质 |
|---|---|---|---|---|
| 红冲 / 贷项凭证 | Credit Memo（VF11）、凭证冲销（FB08） | Credit Memo、Adjustment | 红字数电发票 + 《红字发票信息确认单》 | 独立凭证，引用原蓝票，金额正数，借贷反向 |
| 核销 / 清账 | Clearing（F-28 收款清账、F-32 手工清账） | Receipt **Apply** | — | 把来源与账单匹配，结清未清项 |
| 充抵 | 应收应付互抵、预收清账 | On-account application / netting | — | 用已有余额/债权结清目标，无新资金 |
| 反清账 | **FBRA** 重置已清项 | **Unapply**（`AR_RECEIPT_API_PUB.UNAPPLY`） | — | 撤销清账关系，重新打开账单 |
| 冲正 / 冲销 | FB08 反向凭证 | Reverse receipt | 红票作废后重开 | 反向分录纠错误，不改原凭证 |

**术语边界**：红冲改的是「原凭证金额对不对」；核销回答「这笔账结了多少」；充抵是核销的一种**无新资金来源**；冲正纠的是「分录记错了」。四者互不替代。

---

## 3. 一笔账在主流系统里长什么样

以本项目实测数据为例（`amount` 是价税合计，`tax_amount` 是税额，`net_amount` 是不含税金额）：

| 业务动作 | 借方 | 贷方 | 本项目凭证类型 |
|---|---|---|---|
| 蓝字应收 100（净 90 + 税 10） | 应收账款 1122 `100` | 主营业务收入 6001 `90`；应交税费-销项税 222101 `10` | `INVOICE` |
| 收款清账 50 | 银行存款 1002 `50` | 应收账款 1122 `50` | `CLEARING` |
| 预收余额充抵 80 | 预收账款 2202 `80` | 应收账款 1122 `80` | `CLEARING` |
| 退货红字 20（净 18 + 税 2） | 主营业务收入 6001 `18`；应交税费 222101 `2` | 应收账款 1122 `20` | `CREDIT_NOTE` |
| 反清账（冲回收款 50） | 应收账款 1122 `50` | 银行存款 1002 `50` | `REVERSAL` |
| 凭证记错要冲销 | 原凭证全部科目借贷对调 | 同左 | `REVERSAL` |

三条要点：

1. **红字不是 `-20`**，而是把蓝字的借贷方向整体对调，金额仍是 `+20`。业务表的 `direction` 只表达本主体视角的增减，总账里靠 `side` 表达。
2. **`Σ借 = Σ贷` 是数据库硬约束**，不是应用层约定。本项目用延迟约束触发器 `ctg_gv_balance` 在 COMMIT 时校验，验收里故意插入 10/9 的不平凭证会被 `GL_UNBALANCED` 拒绝。
3. **价外税**：中国增值税发票的「金额 / 税额 / 价税合计」对应 `net_amount / tax_amount / amount`；`gross = net + tax`。税率按不含税金额计算，不按价税合计。

---

## 4. 主流系统的八条硬规矩

| # | 规矩 | 本项目落点 | 违反后果 |
|---|---|---|---|
| 1 | 金额恒非负，方向显式化 | `d_money CHECK (>=0)`、`direction`、`side` | 双重取反把红字记成增加债权 |
| 2 | 已过账不可改写，纠错追加反向凭证 | `fn_fact_immutable` / `fn_gl_voucher_guard` / `gl_reverse_voucher()` | 账史被抹掉，审计无法通过 |
| 3 | 已清账不能直接冲销 | `reset_clearing()` → `create_red_bill()` → `apply_payment_writeoff()` | 静默回冲核销，来源账户与应收同时错 |
| 4 | 红冲与核销共用同一可用余额 | `ck_bill_open`：`amount − red_reserved − settled ≥ 0` | 超额核销、状态永远停在 PARTIAL |
| 5 | 账务日期 ≠ 创建时间，期间可封账 | `biz_date` / `period_close` / 过账守卫 | 跨期红冲重写已结账月份 |
| 6 | 子账余额 = 总账统驭科目余额 | `gl_subledger_check`（实测 difference = 0） | 报表与明细对不上 |
| 7 | 幂等 + 请求体哈希 + 审计链 | `idempotency_record` / `audit_event` | 重复提交重复记账，同 key 换金额静默返回旧单 |
| 8 | 应用层只能走 posting API | `bill_app` 角色只读表 + `SECURITY DEFINER` 函数 | 绕过校验直接写凭证/账单 |

第 8 条容易被忽略但很主流：SAP 的 BAPI、Oracle 的 `AR_RECEIPT_API_PUB.APPLY/UNAPPLY` 都是「只能通过 API 过账」，应用代码不直接 INSERT 账务表。本项目在验收里实测了 `bill_app` 直接 INSERT 凭证被 `permission denied` 拒绝，但调用 `gl_backfill_all()` 可以过账。

---

## 5. 主流厂商做法对照（本轮决策的依据）

| 来源 | 关键做法 | 影响本项目的决策 |
|---|---|---|
| **SAP FI** | 含已清项目的凭证不能直接冲销，须先用 FBRA 重置清账再 FB08；冲销凭证对每个总账项目用相反的 +/- 符号生成对应项目；原凭证期间必须开放，否则用当前开放期间 | Q2 不自动回冲，走「反清账 → 红冲 → 重新清账」；`gl_reverse_voucher()` 借贷对调；期间封账同时作用于业务层与凭证层 |
| **SAP S/4HANA Cloud** | 冲销凭证会清算业务伙伴项目或创建抵销项目；冲销付款凭证时重置清账数据，并在清账历史里留痕 | 撤销只追加事实行（`writeoff_allocation.direction='REVERSAL'`），不改写 `status=CANCELLED` |
| **Oracle Receivables** | Unapply 会重新打开被结清的每张交易/交易行，并生成 reversal accounting date；若原应用日期在关闭期间，改用系统日期或最近开放期间的最后一天；`APPLY / UNAPPLY` 是标准 API | `reset_clearing()` 按整张清账凭证反冲；期间封账用反冲日期所在期间判断；Q7 服务端过账 API |
| **中国数电票** | 《红字发票信息确认单》发起后 **72 小时**未确认自动作废；蓝票未做用途/入账确认时开票方可直接全额红冲；已确认需对方确认；部分红冲按行改数量或金额、税额自动计算 | `PENDING_CONFIRM` 状态机与 72h 不是拍脑袋，默认配置来自 `biz_rule`；只有需对方确认才进待确认；红字按行分摊、税额自动按比例计算 |
| **Stripe / ISO 4217** | 金额用最小货币单位整数（10 USD = 1000，10 JPY = 10）；JPY/KRW/VND 零小数，KWD/BHD 三位小数；税额在**行项目级**先舍入到最小单位再汇总 | `currency_def.minor_units`、`money_to_minor()`、`gl_entry.amount_minor BIGINT`、`fn_round_lines()` 尾差归最后一行 |

> 本项目业务层仍用 `NUMERIC(18,2)`（便于阅读和 SQL 教学），凭证层用 `amount_minor BIGINT` 演示整数口径，并用 `fn_money_scale_guard()` 拦住 `JPY 100.50` 这类非法金额。**生产系统应把金额字段整体改成 BIGINT 最小单位**，这是学习时最值得记住的差距。

---

## 6. 一次完整的「已结清账单退货」流程（主流范式）

以验收里的 1002 号账单为例：应收 50，已被收款单全额核销 50，客户退货 20。

```
1. 直接红冲 20        → 拒绝 RED_EXCEEDS_OPEN（可用余额 0）
2. reset_clearing(4003)  [FBRA / unapply]
     └ 追加 REVERSAL 核销单 50 + REVERSAL 分配行
     └ 原清账单置 REVERSED，收款单已核销额回冲
     └ 生成反向清账凭证：借应收 50 / 贷银行 50
     └ 1002 回到 UNSETTLED，open = 50
3. create_red_bill(20)   [FB08 / credit memo]
     └ 独立红字凭证，借贷对调：借收入 18 + 借税 2 / 贷应收 20
     └ open = 30
4. apply_payment_writeoff(30)  [F-32 / apply 重新清账]
     └ 收款单重新核销剩余 30，生成清账凭证
     └ SETTLED，open = 0
5. 对账：应收总账 180.00 = 子账未清项 180.00，difference = 0
```

注意第 2 步**不是**把核销行的 `status` 改成取消，而是新增一行反向事实；因此任何时点都能从 `writeoff_allocation` 还原完整清账历史。

---

## 7. 生产系统还会多什么（继续学习的路线）

本项目是「账单主链路」的教学模型，以下主流能力**有意不做**，避免把范围撑爆：

| 方向 | 主流系统有什么 |
|---|---|
| 多账簿与准则 | 主账簿 / 副账簿、IFRS 与本地 GAAP 并行、调整簿 |
| 外币 | 汇率表、交易日/结算日折算、汇兑损益、重估 |
| 税务 | 税码与税率引擎、进项/销项、税务申报与发票池 |
| 流程 | 审批工作流、影像与附件、职责分离（制单/审核/过账分离） |
| 信用风控 | 授信额度占用/释放、账龄桶、逾期、催收、坏账核销 |
| 资金 | 结算、清算、银行流水导入、对账文件与勾对、退款 |
| 期末 | 计提/摊销、损益结转、期末结账、报表体系 |
| 组织 | 多法人/多组织、公司间往来（对应 Q3 跨主体充抵） |
| 运维 | 凭证归档、审计留痕、数据迁移与补账、幂等重放 |

`REVIEW.md` 第 7 节列了本版的明确边界；`sql/04_ledger.sql` 的 `gl_backfill_all()` 演示了「上线补账」这一类迁移场景。

---

## 8. 怎么自己跑一遍

```bash
# 在仓库根目录执行
docker run -d --name bill-pg-check -e POSTGRES_PASSWORD=check -e POSTGRES_DB=billcheck postgres:16
# 等 pg_isready 就绪后按顺序加载
for f in 01_schema 02_guards 03_acceptance 04_ledger 05_ledger_acceptance; do
  docker exec -i bill-pg-check psql -v ON_ERROR_STOP=1 -U postgres -d billcheck \
    < "sql/$f.sql"
done
```

- `03_acceptance.sql`：业务层 T1–T22 断言
- `05_ledger_acceptance.sql`：凭证层断言（借贷平衡、冲销、期间、权限、子总账对账）
- 关键自检视图：`bill_projection_check`（应恒为空）、`gl_subledger_check`（difference 应为 0）、`gl_trial_balance`（Σ借 = Σ贷）

---

## 9. 可核实出处

- SAP Help — Reversal Entry In Accounting：https://help.sap.com/docs/SUPPORT_CONTENT/fiaccounting/3361880370.html
- SAP S/4HANA Cloud — 冲销凭证：https://help.sap.com/docs/SAP_S4HANA_CLOUD/cdccca8e03d74101a0135863bc522b49/f705c5536a51204be10000000a174cb4.html?locale=zh-CN
- Oracle Fusion Financials — How can I reapply a receipt applied in error：https://docs.oracle.com/en/cloud/saas/financials/26d/faofc/how-can-i-reapply-a-receipt-applied-in-error.html
- Oracle Fusion Financials — Reverse or unapply bills receivable receipts：https://docs.oracle.com/en/cloud/saas/financials/26c/faofc/can-i-reverse-or-unapply-bills-receivable-receipts.html
- Stripe — Supported currencies（最小货币单位、零小数币种）：https://docs.stripe.com/currencies
- Stripe — Rounding rules for fees（行级舍入）：https://support.stripe.com/questions/rounding-rules-for-stripe-fees
- 国家税务总局江苏省税务局 — 红字增值税专用发票开具申请（72 小时确认）：https://jiangsu.chinatax.gov.cn/art/2025/12/31/art_16716_362488.html
- 国家税务总局上海市税务局 — 全面数字化电子发票快问快答（第二期）（部分红冲、72 小时）：https://shanghai.chinatax.gov.cn/qptax/ztzl/nsrxt/kjxz/202209/P020220922601952457886.pdf

---

## 10. 前端学习工作台（从业务到实现，自上到下）

文档只能读，工作台能**亲手把一笔账做错、被数据库拦下，再看到它究竟落在哪一层**。它把前面九节的五层结构变成可操作的界面：左侧是业务剧本，右侧是同一时刻的五层数据库快照。

### 10.1 两套库、两套角色，互不干扰

| 库 | 容器 / 端口 | 用途 | 加载脚本 |
|---|---|---|---|
| 验收库 | `bill-pg-check`（无端口映射） | 跑 T1–T22 与凭证层断言 | `01 → 02 → 03 → 04 → 05` |
| 应用库 | `bill-app-db`（`15432:5432`） | 给前端真实读写 | `01 → 02 → 04 → 06_demo_seed` |

应用库**刻意不加载验收脚本**（它们会插入固定 ID 的测试单据）。`sql/06_demo_seed.sql` 补了两件此前只写在文档里的事：

1. **真实的登录角色 `bill_clerk`**：`GRANT SELECT` 全表 + 业务单据表的 `INSERT/UPDATE`，但 `writeoff_* / account_transaction / gl_*` 一律不给写权限。浏览器经 API 以这个角色连库，所以「应用层只能走过账 API」不是一句口号，而是规则实验室里能复现的 `permission denied`。
2. **补齐服务端过账 API**：`topup_account()`、`post_offset_request()`（充抵完整事务）、`demo_close_period()/demo_reopen_period()`、`demo_force_expire()`、`demo_reset()`，以及两个违规实验函数，共 8 个 `SECURITY DEFINER` 函数。加上 04 里已有的 7 个，业务动作全部走 API。

### 10.2 启动

```bash
# 在仓库根目录执行
docker run -d --name bill-app-db -p 15432:5432 \
  -e POSTGRES_PASSWORD=appcheck -e POSTGRES_DB=billapp postgres:16
# 等 pg_isready 就绪
for f in 01_schema 02_guards 04_ledger 06_demo_seed; do
  docker exec -i bill-app-db psql -v ON_ERROR_STOP=1 -U postgres -d billapp \
    < "sql/$f.sql"
done
cd app && npm ci && npm start
# 打开 http://127.0.0.1:8787
```

### 10.3 界面怎么对应五层

| 界面 | 回答的问题 | 对应层 |
|---|---|---|
| 左侧「业务剧本」5 章 22 步 | 充值、开票、收款、退货、充抵、反清账、确认期、关账… | 业务视角 |
| 标签 ① 业务单据 | 写了哪些 `bill / bill_line / payment_receipt / offset_request` | 第 1 层 |
| 标签 ② 会计凭证 | 每张凭证的借贷分录、`amount_minor` | 第 2 层 |
| 标签 ③ 子账未清项 | `writeoff_allocation` 追加了什么、`settled_amount` 怎么变 | 第 3 层 |
| 标签 ④ 总账与期间 | 试算平衡、`period_close` | 第 4 层 |
| 标签 ⑤ 对账与审计 | 差异、投影漂移、审计链 | 第 5 层 |
| 「SQL 与变化」 | 这一步真实执行的 SQL + 按层分组的行级 diff | 全部 |
| 「规则实验室」 | 10 种故意违规，看数据库用什么错误码拒绝 | 全部 |
| 「学习地图」 | 五层结构 + 八条硬规矩 + 厂商对照 | 全部 |

每个动作在**单个事务**里执行：先取 16 张表/视图的 before 快照，执行业务动作，再取 after 快照，把行级 diff 返回前端。失败时原样回传 PostgreSQL 的 `SQLSTATE`、消息与提示，事务完整回滚，不留脏数据。

### 10.4 建议的自上而下走法

1. 只跑第 1 章，每跑一步就切「SQL 与变化」，先建立「业务动作 → 写了几行」的直觉。
2. 回到标签 ② 看开票生成的凭证：借应收 1000 / 贷收入 940 + 贷销项税 60，理解价外税与 `Σ借 = Σ贷`。
3. 切标签 ③ 看核销后 `open_amount` 从 1000 → 600，并注意 `settled_amount` 只是缓存。
4. **重点跑第 3 章**（步骤 10–13）：先看到「已结清直接红冲」被 `RED_EXCEEDS_OPEN` 拒绝，再依次反清账 → 红冲 → 重新清账，理解 SAP 为什么必须 `FBRA → FB08 → F-32` 三步。
5. 跑「规则实验室」的 10 个实验，把 `42501 / 23514 / GL_UNBALANCED / IDEMPOTENCY_CONFLICT` 与 DDL 里的约束一一对上。
6. 最后切标签 ⑤，确认 `difference = 0`、`projection_drift = 0`。

### 10.5 一个刻意的「不完美」

步骤 21 的 `gl_reverse_voucher()` 只冲销凭证层、没有联动业务层，跑完后 `gl_subledger_check.difference = -1000`。这不是 bug，而是把主流系统的内控理由摆在眼前：**SAP 冲销凭证必须同时重置清账数据并生成抵销项目**，否则子账与总账立刻对不上。教学模型保留这个可观察的差异，点「重置演示数据」即可恢复。

### 10.6 仍未做

并发测试、审批工作流/职责分离、外币折算与多账簿、账龄与坏账核销 —— 仍是 `REVIEW.md` 第 10 节的路线；前端工作台让这些后续扩展有了可验证的落点。

---

## 11. 版本管理与从零复现

本仓库用 Git 管理：**源码、SQL 与文档是唯一真源**；数据库容器、数据卷、`node_modules` 都是可重建的运行时产物，不入库。

### 11.1 仓库结构

```text
.
├── .gitignore             # 排除依赖、本地配置、运行时产物、.workbuddy 记忆
├── .gitattributes         # 统一 LF，Windows 检出不转 CRLF
├── LEARNING.md            # 主流范式导览（本文件）
├── REVIEW.md              # 终版设计说明与决策记录
├── sql/                   # 数据库真源，按编号顺序加载
│   ├── 01_schema.sql      #   表 / DOMAIN 枚举 / 状态流转 / 配置
│   ├── 02_guards.sql      #   约束触发器、不变式、幂等、视图
│   ├── 03_acceptance.sql  #   业务层断言（验收库）
│   ├── 04_ledger.sql      #   会计凭证 / 总账 / 过账 API
│   ├── 05_ledger_acceptance.sql  # 凭证层断言（验收库）
│   └── 06_demo_seed.sql   #   应用角色 + 演示种子（应用库）
└── app/
    ├── package.json       # npm start / npm run check
    ├── package-lock.json  # 必须提交，保证 npm ci 可复现
    ├── server.js          # REST API + 单事务快照 diff
    └── web/               # 零构建单页：index.html / style.css / app.js
```

### 11.2 克隆后的最小复现路径

```bash
git clone <repo-url> bill && cd bill        # 所有命令都在仓库根目录执行
docker run -d --name bill-app-db -p 15432:5432 \
  -e POSTGRES_PASSWORD=appcheck -e POSTGRES_DB=billapp postgres:16
# 等 pg_isready 就绪后，按第 10.2 节的 01 → 02 → 04 → 06 顺序加载
cd app && npm ci && npm run check && npm start
```

验收库（跑全部断言）用第 8 节的 `01 → 02 → 03 → 04 → 05`；两套库互不干扰，应用库**不要**加载 03/05（会插入固定 ID 的测试单据）。

### 11.3 本地配置与凭据

- 后端连接参数全部可用环境变量覆盖：`PGHOST / PGPORT / PGDATABASE / PGUSER / PGPASSWORD / PORT`，默认值见 `app/server.js`。
- `.env`、`.env.*`、日志、备份、`*.dump` 已被忽略；`.env.example` 可作为配置模板入库。
- **注意**：`sql/06_demo_seed.sql` 创建 `bill_clerk` 时的默认口令 `billclerk`、以及 `app/server.js` 的同名默认值，是本地演示用的明文配套值。推送到远端 / 公共仓库前请先替换，或改为由 CI 环境变量注入。
- `.workbuddy/` 是本地工作记忆，不入库；文件仍保留在磁盘，不影响运行。

### 11.4 提交约定

- 主分支 `main`；首个提交为整仓基线快照。
- 改 `01 / 02 / 04` 任一文件后，必须在验收库重跑 `03 → 05` 全部断言再提交；只改前端或文档时至少跑 `npm run check`。
- 改 `server.js` 后需重启 Node 进程；`web/` 静态文件每次请求实时读取，无需重启。
- 提交前确认 `git status --short` 干净、`git check-ignore -v app/node_modules` 命中忽略规则。
