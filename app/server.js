'use strict';
/**
 * 账单体系学习工作台 · 后端
 * ---------------------------------------------------------------------------
 * 浏览器 -> REST API -> PostgreSQL(15432, bill_clerk) -> 01/02/04/06 的真实表与触发器
 *
 * 设计要点：
 *  1. 每个业务动作在单个事务内执行，并取 before / after 快照做行级 diff；
 *     前端因此能「自上到下」看到业务单据 -> 凭证 -> 未清项 -> 总账 -> 对账的真实变化。
 *  2. 应用以 bill_clerk 登录：能制单、能改业务单据状态，但不能直接写账务事实表与凭证。
 *     所有过账走 SECURITY DEFINER 函数（对应 SAP BAPI / Oracle AR API 的 Q7 决策）。
 *  3. 事务失败时把 PostgreSQL 的原始错误码与消息返回，用于「规则实验室」教学。
 */
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { Pool } = require('pg');

const TENANT = 1;
const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const WEB = path.join(__dirname, 'web');

const pool = new Pool({
  host: process.env.PGHOST || '127.0.0.1',
  port: Number(process.env.PGPORT || 15432),
  database: process.env.PGDATABASE || 'billapp',
  user: process.env.PGUSER || 'bill_clerk',
  password: process.env.PGPASSWORD || 'billclerk',
  max: 6,
});

// ---------------------------------------------------------------------------
// 快照定义：按五层分组，前端下钻面板直接消费
// ---------------------------------------------------------------------------
const SNAPSHOT = {
  bill: { layer: 1, key: 'id', label: '账单头 bill', sql: `
    SELECT id, bill_no, entry_type, direction, status, amount, tax_amount, net_amount,
           signed_amount, red_reserved_amount, red_posted_amount, settled_amount,
           settle_status,
           CASE WHEN entry_type = 'BLUE' THEN bill_open_amount(1, id) END AS open_amount,
           original_bill_id, reason_type, to_char(confirm_deadline,'YYYY-MM-DD HH24:MI') AS deadline,
           to_char(biz_date,'YYYY-MM-DD') AS biz_date
      FROM bill WHERE tenant_id = ${TENANT} ORDER BY id` },
  bill_line: { layer: 1, key: 'id', label: '账单明细 bill_line', sql: `
    SELECT id, bill_id, line_no, original_line_id, amount, tax_amount
      FROM bill_line WHERE tenant_id = ${TENANT} ORDER BY id` },
  payment_receipt: { layer: 1, key: 'id', label: '收款单 payment_receipt', sql: `
    SELECT id, receipt_no, amount, settled_amount, (amount - settled_amount) AS available,
           currency, status, to_char(biz_date,'YYYY-MM-DD') AS biz_date
      FROM payment_receipt WHERE tenant_id = ${TENANT} ORDER BY id` },
  offset_request: { layer: 1, key: 'id', label: '充抵单 offset_request', sql: `
    SELECT id, offset_no, source_account_id, offset_amount, status,
           to_char(biz_date,'YYYY-MM-DD') AS biz_date
      FROM offset_request WHERE tenant_id = ${TENANT} ORDER BY id` },
  source_account: { layer: 1, key: 'id', label: '来源账户 source_account', sql: `
    SELECT id, party_id, account_type, currency, available_amount, frozen_amount, status
      FROM source_account WHERE tenant_id = ${TENANT} ORDER BY id` },

  gl_voucher: { layer: 2, key: 'id', label: '凭证头 gl_voucher', sql: `
    SELECT id, voucher_no, voucher_type, source_entity, source_id, rule_key, status,
           period, reversal_of_id, memo
      FROM gl_voucher WHERE tenant_id = ${TENANT} ORDER BY id` },
  gl_entry: { layer: 2, key: 'id', label: '借贷分录 gl_entry', sql: `
    SELECT e.id, e.voucher_id, e.line_no, e.side, e.account_code, a.name AS account_name,
           e.amount, e.amount_minor, e.bill_id, e.memo
      FROM gl_entry e JOIN gl_account a
        ON a.code = e.account_code AND a.tenant_id = e.tenant_id
     WHERE e.tenant_id = ${TENANT} ORDER BY e.id` },

  writeoff_record: { layer: 3, key: 'id', label: '核销单 writeoff_record', sql: `
    SELECT id, writeoff_no, source_type, amount, status, reversal_of_id,
           payment_receipt_id, offset_request_id, to_char(biz_date,'YYYY-MM-DD') AS biz_date
      FROM writeoff_record WHERE tenant_id = ${TENANT} ORDER BY id` },
  writeoff_allocation: { layer: 3, key: 'id', label: '核销分配（只追加事实）writeoff_allocation', sql: `
    SELECT id, writeoff_record_id, bill_id, direction, allocated_amount
      FROM writeoff_allocation WHERE tenant_id = ${TENANT} ORDER BY id` },
  account_transaction: { layer: 3, key: 'id', label: '账户流水 account_transaction', sql: `
    SELECT id, account_id, direction, amount, balance_after, ref_type, ref_id
      FROM account_transaction WHERE tenant_id = ${TENANT} ORDER BY id` },

  gl_trial_balance: { layer: 4, key: 'account_code', label: '试算平衡 gl_trial_balance', sql: `
    SELECT account_code, name, account_class, normal_side,
           debit_total, credit_total, balance
      FROM gl_trial_balance WHERE tenant_id = ${TENANT} ORDER BY account_code` },
  period_close: { layer: 4, key: 'period', label: '期间开关 period_close', sql: `
    SELECT period, status, closed_by FROM period_close WHERE tenant_id = ${TENANT} ORDER BY period` },

  gl_subledger_check: { layer: 5, key: 'tenant_id', label: '子账=总账核对 gl_subledger_check', sql: `
    SELECT tenant_id, gl_ar_balance, subledger_open, difference
      FROM gl_subledger_check WHERE tenant_id = ${TENANT}` },
  bill_projection_check: { layer: 5, key: 'id', label: '投影漂移 bill_projection_check（应恒为空）', sql: `
    SELECT * FROM bill_projection_check WHERE tenant_id = ${TENANT}` },
  audit_event: { layer: 5, key: 'id', label: '审计链 audit_event', sql: `
    SELECT id, entity_type, entity_id, action, from_status, to_status
      FROM audit_event WHERE tenant_id = ${TENANT} ORDER BY id` },
  idempotency_record: { layer: 5, key: 'idempotency_key', label: '幂等键 idempotency_record', sql: `
    SELECT idempotency_key, scope, state, result_type, result_id
      FROM idempotency_record WHERE tenant_id = ${TENANT} ORDER BY created_at` },
};

const LAYERS = [
  { id: 1, name: '业务单据', sub: '发生了什么生意', question: '客户买了什么、付了多少、用什么抵的？' },
  { id: 2, name: '会计凭证', sub: '这笔生意怎么记账', question: '借什么、贷什么，金额恒正、方向靠 side？' },
  { id: 3, name: '子账未清项', sub: '还欠多少、怎么结清', question: '哪笔钱结了哪笔账，追加式事实在哪？' },
  { id: 4, name: '总账与期间', sub: '科目余额与期间开关', question: 'Σ借=Σ贷 吗？这个月还能记账吗？' },
  { id: 5, name: '对账与审计', sub: '账平吗、留痕吗', question: '子账=总账？投影漂移？审计链完整？' },
];

// ---------------------------------------------------------------------------
// 教学元数据：业务语义 -> 主流系统 -> 数据库守卫
// ---------------------------------------------------------------------------
const META = {
  topup: {
    business: '客户向预收余额账户充值 300 元。资金进来，但还没有对应任何账单，因此只是「预收负债」。',
    mainstream: 'SAP 中的预收款 / Oracle 的 On-account receipt：先记资金，后续再 Apply 到具体发票。',
    guards: ['account_transaction 只追加（fn_fact_immutable）', '账户余额是流水的投影'],
  },
  create_blue_bill: {
    business: '开一张含两条明细的蓝字应收发票：价税合计 1000，税额 60，不含税 940（价外税）。',
    mainstream: '销售开票（SAP SD VF01 / Oracle AR Transaction）。DRAFT→CONFIRMED→POSTED 由状态机守卫。',
    guards: ['Σbill_line.amount = bill.amount（COMMIT 延迟约束）', 'POSTED 自动生成凭证（fn_bill_gl_post）', 'POSTED 后金额不可改写（POSTED_IMMUTABLE）'],
  },
  create_receipt: {
    business: '客户银行转账 400 元，登记收款单。此时钱已收，但还没和任何账单匹配。',
    mainstream: '收款单 / Receipt。收款与核销是两件事，收款单的 settled_amount 防止被反复使用。',
    guards: ['ck_receipt_settled：已核销额 ≤ 收款额', 'fn_wo_receipt_sync 维护已核销额'],
  },
  apply_payment: {
    business: '用收款单核销应收 400 元：账单从 UNSETTLED 变 PARTIAL，未清余额扣减。',
    mainstream: 'SAP F-28 收款清账 / Oracle Receipt Apply。核销是一条匹配关系，不是改账单金额。',
    guards: ['bill_open_amount ≥ 核销额', 'writeoff_allocation 只追加 APPLY 行', '自动生成 CLEARING 凭证', 'Σ借 = Σ贷（COMMIT 延迟约束）'],
  },
  red: {
    business: '客户退货 100 元，开红字贷项凭证冲减原蓝字发票。按两条明细的剩余可冲额比例分摊，尾差归最后一行。',
    mainstream: 'Credit Memo（SAP VF11 / 中国数电票红字发票）。红字是独立凭证，金额正数、借贷反向，绝不把蓝字改成负数。',
    guards: ['RED_EXCEEDS_OPEN：共用同一可用余额', 'INVOICE_ERROR 只允许首次全额', 'fn_round_lines 行级舍入', '红字在 DRAFT 即预留额度'],
  },
  offset: {
    business: '客户用预收余额 200 元充抵剩余欠费。没有新资金流入，只是「预收负债」与「应收」对冲。',
    mainstream: '应收应付互抵 / On-account application。充抵只是 source_type=OFFSET 的一种核销来源（Q1）。',
    guards: ['OFFSET_EXCEEDS_BALANCE / OFFSET_EXCEEDS_OPEN', 'PARTY_MISMATCH：跨主体充抵被拒（Q3）', 'DRAFT→PENDING_APPROVAL→POSTED 状态机', '账户出账流水只追加'],
  },
  reset_clearing: {
    business: '撤销原来的清账关系，把已结清的账单重新打开，为后续红冲腾出可用余额。',
    mainstream: 'SAP FBRA 重置已清项 / Oracle Unapply。不是把核销行改成取消，而是追加 REVERSAL 事实行。',
    guards: ['ALREADY_RESET：同一清账单只能反清一次', '追加 REVERSAL 核销单与分配行', '生成反向清账凭证：借应收 / 贷银行'],
  },
  confirm_red: {
    business: '对方在确认期内确认红字确认单，红字正式过账并生成反向凭证。',
    mainstream: '中国数电票《红字信息确认单》：需对方确认的情形走 PENDING_CONFIRM，确认后开票。',
    guards: ['PENDING_CONFIRM→CONFIRMED→POSTED（state_transition）', '确认期来自 biz_rule.RED_CONFIRM_HOURS'],
  },
  expire_red: {
    business: '72 小时（可配置）内未确认，定时任务把红字确认单置为 EXPIRED，并释放它预留的额度。',
    mainstream: '数电票红字确认单超时自动作废。释放额度后，被这张待确认单占住的余额重新可用。',
    guards: ['expire_red_bills() 定时任务', 'fn_bill_red_sync_update 回冲 red_reserved_amount'],
  },
  reverse_voucher: {
    business: '发现某张凭证记错，追加一张借贷完全对调的冲销凭证，原凭证置 REVERSED。',
    mainstream: 'SAP FB08 反向凭证。已过账凭证不可改、不可删；冲销凭证本身不可再冲销。',
    guards: ['POSTED_IMMUTABLE / APPEND_ONLY', 'GL_REVERSAL_CHAIN：禁止冲销链', 'GL_REASON_REQUIRED：必须登记原因'],
  },
  close_period: {
    business: '关闭 2026-11 会计期间，禁止再把任何凭证写进已结账月份。',
    mainstream: '期间关账（SAP OB52 / Oracle Close Period）。账务日期 biz_date ≠ 创建时间 created_at。',
    guards: ['fn_gl_voucher_before / fn_bill_before 期间守卫', '反清账需落在开放期间（Oracle 口径）'],
  },
  reopen_period: { business: '教学用：重新打开期间，以便继续跑后续剧本。', mainstream: '生产系统需审批，这里仅作演示。', guards: ['period_close'] },
  reset: { business: '清空演示数据，回到新账期起点。', mainstream: '相当于重新初始化一套演示账套。', guards: ['demo_reset() TRUNCATE + 重建主数据'] },
};

// ---------------------------------------------------------------------------
// 工具
// ---------------------------------------------------------------------------
const q = (v) => {
  if (v === null || v === undefined) return 'NULL';
  if (typeof v === 'number') return String(v);
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  return "'" + String(v).replace(/'/g, "''") + "'";
};
const readable = (sql, params = []) => {
  let out = sql;
  params.forEach((p, i) => { out = out.replace(new RegExp('\\$' + (i + 1) + '(?![0-9])', 'g'), q(p)); });
  return out.replace(/\s+/g, ' ').trim();
};
const sha = (s) => crypto.createHash('sha256').update(s).digest('hex');
const uniq = (p) => `${p}-${Date.now().toString(36).toUpperCase()}${Math.floor(Math.random() * 900 + 100)}`;

async function takeSnapshot(client) {
  const out = {};
  for (const [name, def] of Object.entries(SNAPSHOT)) {
    const r = await client.query(def.sql);
    out[name] = r.rows;
  }
  return out;
}

function diffTables(before, after) {
  const delta = {};
  for (const [name, def] of Object.entries(SNAPSHOT)) {
    const b = before[name] || [], a = after[name] || [];
    const idx = new Map(b.map((r) => [String(r[def.key]), r]));
    const added = [];
    const changed = [];
    for (const row of a) {
      const old = idx.get(String(row[def.key]));
      if (!old) { added.push(row); continue; }
      const fields = {};
      for (const k of Object.keys(row)) {
        if (String(old[k] ?? '') !== String(row[k] ?? '')) fields[k] = { from: old[k], to: row[k] };
      }
      if (Object.keys(fields).length) changed.push({ key: row[def.key], fields });
    }
    delta[name] = { layer: def.layer, label: def.label, added, changed, removed: b.length - (a.length - added.length) };
  }
  return delta;
}

function deriveCtx(s) {
  const bills = s.bill || [], receipts = s.payment_receipt || [];
  const blue = bills.filter((b) => b.entry_type === 'BLUE' && b.status === 'POSTED').sort((a, b) => a.id - b.id);
  const reds = bills.filter((b) => b.entry_type === 'RED');
  const wos = (s.writeoff_record || []).filter((w) => w.source_type !== 'REVERSAL' && w.status === 'POSTED');
  const vouchers = (s.gl_voucher || []).filter((v) => v.voucher_type === 'INVOICE' && v.status === 'POSTED');
  const accounts = s.source_account || [];
  return {
    tenant: TENANT,
    partyId: 100,
    accountId: accounts.length ? accounts[0].id : 100,
    mainBlue: blue.length ? blue[0].id : null,
    secondBlue: blue.length > 1 ? blue[1].id : null,
    latestBlue: blue.length ? blue[blue.length - 1].id : null,
    receipt1: receipts.length ? receipts[0].id : null,
    receipt2: receipts.length > 1 ? receipts[1].id : null,
    latestReceipt: receipts.length ? [...receipts].sort((a, b) => a.id - b.id)[receipts.length - 1].id : null,
    latestWriteoff: wos.length ? wos.sort((a, b) => a.id - b.id)[wos.length - 1].id : null,
    firstVoucher: vouchers.length ? vouchers[0].id : null,
    pendingRed: reds.filter((r) => r.status === 'PENDING_CONFIRM').sort((a, b) => b.id - a.id)[0]?.id ?? null,
    latestRed: reds.filter((r) => r.status === 'POSTED').sort((a, b) => b.id - a.id)[0]?.id ?? null,
    bizDate: '2026-12-06',
  };
}

// ---------------------------------------------------------------------------
// 动作：返回 [{ sql, params, note }]，由执行器逐条跑在同一个事务里
// ---------------------------------------------------------------------------
function buildSteps(action, p, ctx) {
  const T = TENANT;
  const idem = uniq(action.toUpperCase().replace(/[^A-Z]/g, ''));
  const hash = sha(JSON.stringify({ action, ...p }));
  // build(resultId) 用于依赖上一步 RETURNING id 的后继语句
  const A = (sql, params, note, build) => ({ sql, params, note, build });
  const S = (fn, args, note) => A(`SELECT ${fn}(${args.map((_, i) => '$' + (i + 1)).join(',')}) AS result`, args, note);

  switch (action) {
    case 'topup':
      return [S('topup_account', [T, p.accountId ?? ctx.accountId, Number(p.amount), uniq('TOP'), 1],
        '服务端过账：余额充值 + 只追加流水')];

    case 'create_blue_bill': {
      const lines = p.lines || [{ amount: 700, tax: 42 }, { amount: 300, tax: 18 }];
      const amount = Number(p.amount ?? lines.reduce((s, l) => s + Number(l.amount), 0));
      const tax = Number(p.tax ?? lines.reduce((s, l) => s + Number(l.tax), 0));
      const no = p.billNo || uniq('INV');
      const ins = A(`INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type,
                      direction, amount, tax_amount, currency, biz_date, party_id,
                      created_by, status)
                     VALUES ($1,$2,'BLUE','RECEIVABLE','CONSUME','IN',$3,$4,'CNY',$5,$6,1,'DRAFT')
                     RETURNING id`, [T, no, amount, tax, p.bizDate || ctx.bizDate, ctx.partyId],
        '制单：业务单据初始状态必须为 DRAFT');
      ins.capture = 'billId';
      const vals = [], lp = [];
      lines.forEach((l, i) => {
        vals.push(`($1,$2,$${3 + i * 3},$${4 + i * 3},$${5 + i * 3})`);
        lp.push(i + 1, Number(l.amount), Number(l.tax));
      });
      return [
        ins,
        A(`INSERT INTO bill_line (tenant_id, bill_id, line_no, amount, tax_amount)
           VALUES ${vals.join(',')}`, [], '按行录入价税合计与税额（价外税）', (billId) => [T, billId, ...lp]),
        A('UPDATE bill SET status = $1 WHERE id = $2', [], '状态机：DRAFT → CONFIRMED', (id) => ['CONFIRMED', id]),
        A('UPDATE bill SET status = $1 WHERE id = $2', [], '过账：自动生成会计凭证（fn_bill_gl_post）', (id) => ['POSTED', id]),
      ];
    }

    case 'create_receipt':
      return [A(`INSERT INTO payment_receipt
                   (tenant_id, receipt_no, party_id, amount, currency, biz_date, status)
                 VALUES ($1,$2,$3,$4,'CNY',$5,'POSTED') RETURNING id`,
        [T, p.receiptNo || uniq('RC'), ctx.partyId, Number(p.amount), p.bizDate || ctx.bizDate],
        '制单：登记收款单（收款 ≠ 核销）')];

    case 'apply_payment':
      return [S('apply_payment_writeoff',
        [T, Number(p.receiptId ?? ctx.latestReceipt), Number(p.billId ?? ctx.latestBlue),
         Number(p.amount), p.woNo || uniq('WO'), p.bizDate || ctx.bizDate, 1, idem, hash],
        '服务端过账：额度校验 → 核销事实 → 清账凭证（单次事务）')];

    case 'red':
      return [S('create_red_bill',
        [T, Number(p.billId ?? ctx.mainBlue), p.reason || 'RETURN', Number(p.amount), Number(p.tax ?? 0),
         p.billNo || uniq('CN'), Boolean(p.needConfirm), p.bizDate || ctx.bizDate, 1, idem, hash],
        '服务端过账：红字贷项凭证（按行分摊 + 尾差归最后一行 + 预留额度）')];

    case 'offset':
      return [S('post_offset_request',
        [T, Number(p.accountId ?? ctx.accountId), Number(p.billId ?? ctx.mainBlue), Number(p.amount),
         p.offsetNo || uniq('OFF'), p.woNo || uniq('WOF'), p.bizDate || ctx.bizDate, 1, idem, hash],
        '服务端过账：充抵单状态机 → 通用核销事实 → 账户出账 → 清账凭证')];

    case 'reset_clearing':
      return [S('reset_clearing',
        [T, Number(p.writeoffId ?? ctx.latestWriteoff), 1, p.bizDate || ctx.bizDate, idem, hash],
        'FBRA / unapply：追加 REVERSAL 事实，重新打开账单')];

    case 'confirm_red':
      return [
        A('UPDATE bill SET status = $1 WHERE id = $2', ['CONFIRMED', Number(p.redId ?? ctx.pendingRed)], '对方确认：PENDING_CONFIRM → CONFIRMED'),
        A('UPDATE bill SET status = $1 WHERE id = $2', ['POSTED', Number(p.redId ?? ctx.pendingRed)], '红字过账：生成借贷反向的 CREDIT_NOTE 凭证'),
      ];

    case 'expire_red':
      return [S('demo_force_expire', [T, Number(p.redId ?? ctx.pendingRed)],
        '定时任务：超期未确认 → EXPIRED，释放预留额度')];

    case 'reverse_voucher':
      return [S('gl_reverse_voucher',
        [T, Number(p.voucherId ?? ctx.firstVoucher), p.reason || '凭证科目记错，追加反向凭证冲销',
         p.bizDate || ctx.bizDate, 1],
        'FB08 式冲销：原凭证置 REVERSED，追加借贷对调的新凭证')];

    case 'close_period':
      return [S('demo_close_period', [T, p.period || '2026-11', 1], '关闭会计期间')];

    case 'reopen_period':
      return [S('demo_reopen_period', [T, p.period || '2026-11'], '教学用：重新打开期间')];

    case 'reset':
      return [S('demo_reset', [], '演示数据一键重置')];

    default:
      if (action.startsWith('violation:')) return buildViolation(action.slice(10), p, ctx);
      throw Object.assign(new Error('未知动作: ' + action), { status: 400 });
  }
}

// 规则实验室：故意触发数据库约束，展示「为什么系统不让你这么做」
function buildViolation(key, p, ctx) {
  const T = TENANT;
  const A = (sql, params, note) => ({ sql, params, note });
  const mainBlue = Number(p.billId ?? ctx.mainBlue);
  const base = {
    tenant_id: T, bill_no: '', entry_type: '', bill_type: 'RECEIVABLE',
    biz_type: 'REVERSAL', direction: 'OUT', amount: 0, tax_amount: 0,
    currency: 'CNY', biz_date: ctx.bizDate, party_id: ctx.partyId,
    created_by: 1, status: 'DRAFT',
  };
  const insertBill = (over) => {
    const o = { ...base, ...over };
    const cols = Object.keys(o);
    return `INSERT INTO bill (${cols.join(',')}) VALUES (${cols.map((_, i) => '$' + (i + 1)).join(',')})`;
  };

  switch (key) {
    case 'negative_amount':
      return [A(insertBill({ bill_no: uniq('BAD'), entry_type: 'BLUE', biz_type: 'CONSUME', direction: 'IN', amount: -10, tax_amount: 0 }),
        Object.values({ ...base, bill_no: 'BAD-NEG', entry_type: 'BLUE', biz_type: 'CONSUME', direction: 'IN', amount: -10, tax_amount: 0 }),
        '金额恒非负：试图用负数表达方向')];
    case 'over_writeoff':
      return [A(`SELECT apply_payment_writeoff($1,$2,$3,$4,$5,$6,1,NULL,NULL) AS result`,
        [T, ctx.latestReceipt ?? 0, Number(p.billId ?? ctx.latestBlue ?? mainBlue),
         Number(p.amount ?? 99999), uniq('WO-BAD'), ctx.bizDate],
        '核销额超过账单未清余额（红冲与核销共用同一余额）')];
    case 'red_exceeds_open':
      return [A(`SELECT create_red_bill($1,$2,'RETURN',$3,$4,$5,false,$6,1,NULL,NULL) AS result`,
        [T, p.clearedBill ?? ctx.secondBlue ?? mainBlue, 99999, 0, uniq('CN-BAD'), ctx.bizDate],
        '对已全额结清的账单直接红冲（应先反清账）')];
    case 'posted_immutable':
      return [A('UPDATE bill SET amount = 9999 WHERE id = $1', [mainBlue], '改写已过账账单的金额')];
    case 'direct_gl_write':
      return [A('UPDATE gl_voucher SET memo = $1 WHERE id = $2', ['被篡改', ctx.firstVoucher ?? 0],
        '应用角色直接改写会计凭证（应为权限拒绝）')];
    case 'gl_unbalanced':
      return [A('SELECT demo_unbalanced_voucher($1)', [T], '插入借贷 10 / 9 不平的凭证（COMMIT 延迟约束）')];
    case 'idem_conflict':
      return [A('SELECT demo_idem_conflict($1,$2)', [T, uniq('IDEM')], '同一幂等键换请求体重提')];
    case 'cross_tenant':
      return [A(insertBill({ bill_no: uniq('X'), entry_type: 'RED', amount: 10, tax_amount: 0,
        original_bill_id: mainBlue, reason_type: 'RETURN', tenant_id: 2 }),
        Object.values({ ...base, bill_no: 'X-TENANT', entry_type: 'RED', amount: 10, tax_amount: 0,
          tenant_id: 2, original_bill_id: mainBlue, reason_type: 'RETURN' }),
        '跨租户引用原单')];
    case 'nested_red': {
      const red = Number(p.redId ?? ctx.latestRed ?? 0);
      return [A(insertBill({ bill_no: uniq('X'), entry_type: 'RED', amount: 1, tax_amount: 0,
        original_bill_id: red, reason_type: 'RETURN' }),
        Object.values({ ...base, bill_no: 'X-NESTED', entry_type: 'RED', amount: 1, tax_amount: 0,
          original_bill_id: red, reason_type: 'RETURN' }),
        '红字引用红字（禁止红字链）')];
    }
    case 'period_closed':
      return [
        A('SELECT demo_close_period($1,$2,1)', [T, '2026-12'], '先关闭当期'),
        A(`SELECT create_red_bill($1,$2,'RETURN',$3,$4,$5,false,$6,1,NULL,NULL) AS result`,
          [T, mainBlue, 1, 0, uniq('CN-PERIOD'), '2026-12-06'], '在已封账期间红冲'),
      ];
    default:
      throw Object.assign(new Error('未知规则实验: ' + key), { status: 400 });
  }
}

// ---------------------------------------------------------------------------
// 执行器
// ---------------------------------------------------------------------------
async function runAction(name, params) {
  const client = await pool.connect();
  const executed = [];
  let before, after, resultId = null;
  try {
    await client.query('BEGIN');
    before = await takeSnapshot(client);
    const ctx = deriveCtx(before);
    const steps = buildSteps(name, (params && typeof params === 'object') ? params : {}, ctx);

    for (const step of steps) {
      const sql = step.sql;
      const args = step.build ? step.build(resultId) : (step.params || []);
      const r = await client.query(sql, args);
      if (step.capture && r.rows[0]) resultId = r.rows[0][step.capture] ?? r.rows[0].id ?? resultId;
      if (!resultId && r.rows[0]) resultId = r.rows[0].result ?? r.rows[0].id ?? null;
      executed.push({ sql: readable(sql, args || []), note: step.note, rows: r.rowCount });
    }

    after = await takeSnapshot(client);
    await client.query('COMMIT');
    const delta = diffTables(before, after);
    return {
      ok: true, action: name, resultId, sql: executed, delta, state: after,
      ctx: deriveCtx(after), metrics: await metrics(client),
      meta: META[name] || META[name.split(':')[0]] || null,
    };
  } catch (e) {
    try { await client.query('ROLLBACK'); } catch (_) { /* ignore */ }
    const state = await takeSnapshot(pool);
    return {
      ok: false, action: name, sql: executed, state, ctx: deriveCtx(state),
      metrics: await metrics(pool), meta: META[name] || null,
      error: {
        code: e.code || 'APPLICATION',
        message: e.message || String(e),
        detail: e.detail || null,
        hint: e.hint || null,
      },
    };
  } finally {
    client.release();
  }
}

async function metrics(db) {
  const r = await db.query(`
    SELECT
      (SELECT COALESCE(SUM(debit_total),0)  FROM gl_trial_balance WHERE tenant_id=$1) AS sum_debit,
      (SELECT COALESCE(SUM(credit_total),0) FROM gl_trial_balance WHERE tenant_id=$1) AS sum_credit,
      COALESCE((SELECT difference FROM gl_subledger_check WHERE tenant_id=$1), 0) AS recon_diff,
      (SELECT COUNT(*) FROM bill_projection_check WHERE tenant_id=$1) AS projection_drift,
      (SELECT COALESCE(SUM(signed_amount),0) FROM bill_ledger WHERE tenant_id=$1) AS ledger_net,
      (SELECT COALESCE(SUM(amount - red_posted_amount - settled_amount),0)
         FROM bill WHERE tenant_id=$1 AND entry_type='BLUE' AND status='POSTED') AS open_total,
      (SELECT COUNT(*) FROM bill WHERE tenant_id=$1) AS bill_count,
      (SELECT COUNT(*) FROM gl_voucher WHERE tenant_id=$1) AS voucher_count,
      (SELECT COUNT(*) FROM gl_entry WHERE tenant_id=$1) AS entry_count,
      (SELECT COUNT(*) FROM writeoff_allocation WHERE tenant_id=$1) AS allocation_count,
      (SELECT COUNT(*) FROM audit_event WHERE tenant_id=$1) AS audit_count
  `, [TENANT]);
  return r.rows[0];
}

async function getState() {
  const state = await takeSnapshot(pool);
  return { ok: true, state, ctx: deriveCtx(state), metrics: await metrics(pool) };
}

// ---------------------------------------------------------------------------
// HTTP
// ---------------------------------------------------------------------------
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml' };
const send = (res, code, obj, headers = {}) => {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers });
  res.end(JSON.stringify(obj));
};
// 写操作必须是 POST；方法不匹配时明确回 405，避免落到静态文件逻辑变成 404。
const API_METHODS = {
  '/api/health': 'GET', '/api/meta': 'GET', '/api/state': 'GET',
  '/api/action': 'POST', '/api/reset': 'POST',
};

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  try {
    if (url.pathname === '/api/health') return send(res, 200, { ok: true, user: 'bill_clerk', port: PORT });
    if (url.pathname === '/api/meta') return send(res, 200, { ok: true, layers: LAYERS, tables: Object.fromEntries(Object.entries(SNAPSHOT).map(([k, v]) => [k, { layer: v.layer, label: v.label }])), meta: META });
    if (url.pathname === '/api/state') return send(res, 200, await getState());
    if (url.pathname === '/api/action' && req.method === 'POST') {
      let body = '';
      for await (const c of req) body += c;
      const data = JSON.parse(body || '{}');
      return send(res, 200, await runAction(data.name, data.params || {}));
    }
    if (url.pathname === '/api/reset' && req.method === 'POST') return send(res, 200, await runAction('reset', {}));

    const expectedMethod = API_METHODS[url.pathname];
    if (expectedMethod && req.method !== expectedMethod) {
      return send(res, 405, {
        ok: false,
        error: {
          code: 'METHOD_NOT_ALLOWED',
          message: `${url.pathname} 只接受 ${expectedMethod}，收到 ${req.method}`,
          hint: '重置与业务动作都是写操作，必须用 POST；浏览器地址栏直接访问是 GET。',
        },
      }, { Allow: expectedMethod });
    }

    const rel = url.pathname === '/' ? 'index.html' : url.pathname.replace(/^\/+/, '');
    const file = path.join(WEB, rel);
    if (!file.startsWith(WEB)) return send(res, 403, { error: 'forbidden' });
    if (!fs.existsSync(file)) return send(res, 404, { error: 'not found' });
    res.writeHead(200, { 'Content-Type': MIME[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
    return res.end(fs.readFileSync(file));
  } catch (e) {
    console.error(e);
    return send(res, 500, { ok: false, error: { code: e.code || 'SERVER', message: e.message } });
  }
});

server.listen(PORT, HOST, () => {
  console.log(`账单学习工作台: http://${HOST}:${PORT}`);
});
