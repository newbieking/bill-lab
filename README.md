# bill-lab

[![CI](https://github.com/newbieking/bill-lab/actions/workflows/ci.yml/badge.svg)](https://github.com/newbieking/bill-lab/actions/workflows/ci.yml)

**五层账单体系的可运行参考实现（PostgreSQL 16 + 零构建学习工作台）**

复现主流 ERP / 财务 / 支付系统（SAP FI/SD、Oracle Receivables、中国数电票、Stripe / ISO 4217）的账单核心骨架：所有纠错动作都是**追加新凭证**，所有核心不变式都由**数据库硬约束**兜底，而非应用层约定。

- 详细导览与厂商出处：[LEARNING.md](LEARNING.md)
- 终版设计决策与实测记录：[REVIEW.md](REVIEW.md)

---

## 五层架构

```mermaid
flowchart LR
  L1["1. 业务单据<br/>bill / bill_line<br/>payment_receipt / offset_request"]
  L2["2. 会计凭证<br/>gl_voucher / gl_entry<br/>posting_rule"]
  L3["3. 子账未清项<br/>bill.open_amount<br/>writeoff_record / allocation"]
  L4["4. 总账与期间<br/>gl_account / period_close<br/>gl_trial_balance"]
  L5["5. 对账与审计<br/>gl_subledger_check<br/>bill_projection_check / audit_event"]
  L1 --> L2 --> L3 --> L4 --> L5
```

### 核心硬约束与亮点

- **单一余额不变式**：`open_amount = amount - red_reserved_amount - settled_amount ≥ 0`（`ck_bill_open`），红冲预留与核销共用同一额度池。
- **凭证借贷平衡**：延迟约束触发器在 `COMMIT` 时强制校验 `Σ借 = Σ贷` 且 `amount_minor` 借贷差为 0，否则拒绝 `GL_UNBALANCED`。
- **已结清账单红冲（主流三步）**：禁止静默回冲，按 `reset_clearing`（SAP `FBRA` / Oracle `unapply`）→ `create_red_bill`（`FB08` / credit memo）→ `apply_payment_writeoff`（`F-32` / `apply`）显式执行。
- **只追加事实与权限隔离**：事实行不可改删，撤销追加 `direction='REVERSAL'`；应用层登录角色 `bill_clerk` 只能读账务表，所有过账统一走 `SECURITY DEFINER` API。
- **价外税与最小单位**：`amount = net_amount + tax_amount`，币种精度由 `currency_def` + 守卫函数控制（如拒绝 `JPY 100.50`），行级舍入尾差归最后一行。

---

## 快速启动

### 方式一：Docker Compose 一键启动（推荐）

自动拉起 PostgreSQL 16（按 `01 → 02 → 04 → 06` 初始化演示库，不包含验收测试脚本）与学习工作台：

```bash
docker compose up -d --build
```

打开浏览器访问 <http://127.0.0.1:8787>：

- **5 章 22 步业务剧本**：充值、开票、收款、退货、充抵、反清账、确认期、关账
- **SQL 与变化**：单事务执行前/后快照，按五层展示行级 diff
- **规则实验室**：10 种故意违规操作，观察 PostgreSQL 原始 `SQLSTATE` 与拦截提示

> 说明：`06_demo_seed.sql` 中的 `bill_clerk` / `billclerk` 仅用于本地演示环境，切勿直接用于公网生产部署。

### 方式二：手动运行验收断言（独立测试库）

```bash
docker run -d --name bill-pg-check -e POSTGRES_PASSWORD=check -e POSTGRES_DB=billcheck postgres:16
# 等待 pg_isready 就绪后执行：
for f in 01_schema 02_guards 03_acceptance 04_ledger 05_ledger_acceptance; do
  docker exec -i bill-pg-check psql -v ON_ERROR_STOP=1 -U postgres -d billcheck < "sql/$f.sql"
done
```

关键自检视图（断言结束后）：

- `bill_projection_check`：应恒为 **0 行**
- `gl_subledger_check`：`difference` 应为 **0.00**
- `gl_trial_balance`：`Σ借 = Σ贷`

---

## 目录结构

```text
.
├── .github/workflows/ci.yml  # PostgreSQL 16 断言回归 + 工作台语法检查
├── docker-compose.yml        # 一键启动演示库 + 学习工作台
├── LEARNING.md               # 主流账单范式学习导览
├── REVIEW.md                 # 设计决策、状态机、事务逻辑与实测数据
├── sql/
│   ├── 01_schema.sql         # 表 / DOMAIN / 状态流转 / 币种与规则主数据
│   ├── 02_guards.sql         # 守卫触发器、不变式、幂等、投影视图
│   ├── 03_acceptance.sql     # 业务层断言（T1–T22）
│   ├── 04_ledger.sql         # 会计凭证 / 总账 / 过账 API / 权限模板
│   ├── 05_ledger_acceptance.sql # 凭证层断言与三步红冲全流程
│   └── 06_demo_seed.sql      # 演示角色 bill_clerk 与种子数据
└── app/
    ├── Dockerfile
    ├── server.js             # Node + pg REST API（单事务快照 diff）
    └── web/                  # 零构建前端工作台
```

## 后续路线

详见 [REVIEW.md](REVIEW.md#10-后续路线按学习价值排序)：并发测试（双事务同时红冲/清账）、审批工作流与职责分离（SoD）、外币折算与多账簿、账龄与坏账核销。
