'use strict';
/* 账单体系学习工作台 · 前端（零构建，原生 ES） */

const API = '/api';
const PROGRESS_KEY = 'bill_workbench_progress_v1';

const LAYERS = [
  { id: 1, name: '业务单据', sub: '发生了什么生意', question: '客户买了什么、钱从哪来、用什么抵了账？看 bill / bill_line / payment_receipt / offset_request / source_account。' },
  { id: 2, name: '会计凭证', sub: '这笔生意怎么记账', question: '每张凭证 Σ借 = Σ贷。金额恒正，方向靠 side；红字是借贷反向的独立凭证，不是负数。' },
  { id: 3, name: '子账未清项', sub: '还欠多少、怎么结清', question: 'writeoff_record + writeoff_allocation 是核销事实来源；bill.settled_amount 只是投影缓存。' },
  { id: 4, name: '总账与期间', sub: '科目余额与期间开关', question: 'gl_trial_balance 按科目汇总发生额；period_close 决定这个月还能不能记账。' },
  { id: 5, name: '对账与审计', sub: '账平吗、留痕吗', question: 'gl_subledger_check 必须 difference = 0，bill_projection_check 必须为空，audit_event 只追加。' },
];

const TABLE_INFO = {
  bill: { layer: 1, desc: '账单头：蓝字与红字共用一张表，金额恒非负' },
  bill_line: { layer: 1, desc: '账单明细：红字行用 original_line_id 精确引用蓝字行' },
  payment_receipt: { layer: 1, desc: '收款单：settled_amount 防止同一笔钱被反复核销' },
  offset_request: { layer: 1, desc: '充抵单：来源账户 → 目标账单的业务申请与审批状态' },
  source_account: { layer: 1, desc: '来源账户：可用余额是流水的投影，不是事实' },
  gl_voucher: { layer: 2, desc: '凭证头：过账即生成，业务字段不可改写' },
  gl_entry: { layer: 2, desc: '借贷分录：amount_minor 是主流支付系统的最小货币单位整数' },
  writeoff_record: { layer: 3, desc: '核销单：PAYMENT / OFFSET / REVERSAL 三类来源统一建模' },
  writeoff_allocation: { layer: 3, desc: '核销分配：只追加，撤销写 direction=REVERSAL 新行' },
  account_transaction: { layer: 3, desc: '账户流水：只追加，余额由此投影' },
  gl_trial_balance: { layer: 4, desc: '试算平衡：按科目汇总借贷发生额与余额' },
  period_close: { layer: 4, desc: '期间开关：账务日期 biz_date 决定落在哪个月' },
  gl_subledger_check: { layer: 5, desc: '子账 = 总账：应收统驭科目余额 vs 蓝字未清项' },
  bill_projection_check: { layer: 5, desc: '投影漂移：有行就说明缓存与事实不一致' },
  audit_event: { layer: 5, desc: '审计链：状态流转只追加，不可改写' },
  idempotency_record: { layer: 5, desc: '幂等键：同键不同请求体返回冲突' },
};

const TABS = [
  ...LAYERS.map((l) => ({ id: 'L' + l.id, label: l.name, num: l.id, kind: 'layer', layer: l.id })),
  { id: 'SQL', label: 'SQL 与变化', kind: 'drill' },
  { id: 'LAB', label: '规则实验室', kind: 'lab' },
  { id: 'MAP', label: '学习地图', kind: 'map' },
];

const LAYER_TABLES = {
  1: ['bill', 'bill_line', 'payment_receipt', 'offset_request', 'source_account'],
  2: ['gl_voucher', 'gl_entry'],
  3: ['writeoff_record', 'writeoff_allocation', 'account_transaction'],
  4: ['gl_trial_balance', 'period_close'],
  5: ['gl_subledger_check', 'bill_projection_check', 'audit_event', 'idempotency_record'],
};

const ERROR_HINT = {
  '42501': '应用层角色 bill_clerk 对账务表只有 SELECT。凭证/事实行只能由 SECURITY DEFINER 过账函数写入 —— 对应 SAP BAPI、Oracle AR API 的「只能通过 API 过账」。',
  '23514': 'CHECK 约束或 DOMAIN 约束被违反：金额恒非负、枚举取值、已核销额上限等都在 DDL 层兜底，不靠应用自觉。',
  '23505': '唯一约束：同一租户内单号 / 幂等键不可重复。',
};
const MSG_HINT = [
  ['RED_EXCEEDS_OPEN', '红冲与核销共用同一可用余额（open = amount − red_reserved − settled）。已结清账单必须先反清账，不能静默回冲。'],
  ['WRITEOFF_EXCEEDS_OPEN', '目标账单未清余额不足。这是 P0-1 的核心不变式，红冲预留额也算进去了。'],
  ['RECEIPT_EXHAUSTED', '收款单可用额不足 —— 核销有两道闸门：先看来源额度，再看目标未清额。'],
  ['OFFSET_EXCEEDS', '充抵额超过来源可用余额或目标未清余额，业务对冲不能凭空产生额度。'],
  ['POSTED_IMMUTABLE', '已过账的业务字段不可改写，纠错只能追加新凭证。'],
  ['APPEND_ONLY', '账务事实行只追加，撤销必须写 direction=REVERSAL 的新行。'],
  ['GL_UNBALANCED', '借贷不平衡由 DEFERRABLE INITIALLY DEFERRED 约束在 COMMIT 时校验，允许先插凭证头再插分录行。'],
  ['PERIOD_CLOSED', '会计期间已封账。账务日期是 biz_date，不是 created_at；跨期红冲要落在开放期间（Oracle 口径）。'],
  ['IDEMPOTENCY_CONFLICT', '同一幂等键换了请求体，返回冲突而不是静默返回旧单。'],
  ['CROSS_TENANT', '跨租户引用被复合外键与触发器拦下。'],
  ['NESTED_RED', '红字只能引用蓝字，禁止红字链，否则累计校验会漏算。'],
  ['ILLEGAL_TRANSITION', '状态流转必须命中 state_transition 表，不能随意把 POSTED 改回 CANCELLED。'],
  ['GL_REVERSAL_CHAIN', '冲销凭证不可再冲销，避免无限冲销链。'],
  ['PARTY_MISMATCH', '跨主体充抵必须走公司间往来 + 审批，不能静默对冲（Q3）。'],
  ['CURRENCY_MISMATCH', '来源、目标、凭证三者币种必须一致。'],
];

// ---------------------------------------------------------------------------
// 业务剧本：从「业务发生了什么」一路走到「数据库为什么这样设计」
// ---------------------------------------------------------------------------
const F = (key, label, value, opts = {}) => ({ key, label, value, ...opts });
const CHAPTERS = [
  { id: 'c1', title: '一笔账从发生到入账', desc: '充值 → 开票 → 收款 → 核销', steps: ['s1', 's2', 's3', 's4'] },
  { id: 'c2', title: '纠错与对冲', desc: '红字贷项凭证 / 预收余额充抵', steps: ['s5', 's6'] },
  { id: 'c3', title: '已结清账单要退货', desc: 'SAP FBRA → FB08 → F-32', steps: ['s7', 's8', 's9', 's10', 's11', 's12', 's13'] },
  { id: 'c4', title: '确认期、期间与冲销', desc: '数电票 72h / 关账 / FB08', steps: ['s14', 's15', 's16', 's17', 's18', 's19', 's20', 's21'] },
  { id: 'c5', title: '对账收尾', desc: '账平吗、留痕吗', steps: ['s22'] },
];

const STEPS = {
  s1: { no: '01', title: '客户充值预收余额', desc: '客户向账户存入 300 元。钱进来了，但还没对应任何账单 —— 这是「预收负债」。', insight: '余额是流水投影：account_transaction 只追加，账户余额由此算出。', action: 'topup', expect: 'ok', fields: [F('amount', '充值金额', () => 300)], params: (f) => ({ amount: Number(f.amount) }) },
  s2: { no: '02', title: '开蓝字应收发票', desc: '两条明细：云资源订阅 700（税 42）+ 技术支持 300（税 18）。价税合计 1000，净额 940（价外税）。', insight: 'DRAFT → CONFIRMED → POSTED；过账瞬间由科目确定规则生成凭证。', action: 'create_blue_bill', expect: 'ok', fields: [F('a1', '明细1 价税合计', () => 700), F('t1', '明细1 税额', () => 42), F('a2', '明细2 价税合计', () => 300), F('t2', '明细2 税额', () => 18)], params: (f) => ({ lines: [{ amount: Number(f.a1), tax: Number(f.t1) }, { amount: Number(f.a2), tax: Number(f.t2) }] }) },
  s3: { no: '03', title: '登记银行收款', desc: '客户银行转账 400 元，登记一张收款单。此时钱已收，但还没和任何账单匹配。', insight: '收款 ≠ 核销。收款单是资金来源，核销是匹配关系。', action: 'create_receipt', expect: 'ok', fields: [F('amount', '收款金额', () => 400)], params: (f) => ({ amount: Number(f.amount) }) },
  s4: { no: '04', title: '收款核销应收', desc: '用这 400 元核销发票 400 元，账单变成 PARTIAL，未清余额 600。', insight: '核销不改账单金额，只追加分配事实；settled_amount 是缓存。', action: 'apply_payment', expect: 'ok', fields: [F('amount', '核销金额', () => 400)], params: (f, c) => ({ amount: Number(f.amount), billId: c.mainBlue, receiptId: c.receipt1 }) },
  s5: { no: '05', title: '退货开红字贷项凭证', desc: '客户退回部分服务，冲减 100 元（税 6）。红字按两条明细剩余可冲额比例分摊，尾差归最后一行。', insight: '红字是独立凭证，金额 +100、借贷反向；绝不是把蓝字改成负数。', action: 'red', expect: 'ok', fields: [F('amount', '红冲价税合计', () => 100), F('tax', '红冲税额', () => 6), F('reason', '红冲原因', () => 'RETURN', { type: 'select', options: ['RETURN', 'ALLOWANCE', 'SERVICE_STOP', 'INVOICE_ERROR'] })], params: (f, c) => ({ billId: c.mainBlue, amount: Number(f.amount), tax: Number(f.tax), reason: f.reason }) },
  s6: { no: '06', title: '预收余额充抵欠费', desc: '用账户里的 200 元预收余额抵掉欠费，没有新资金流入，只是「预收负债」与「应收」对冲。', insight: '充抵只是 source_type=OFFSET 的一种核销来源，事实仍落在同一张分配表。', action: 'offset', expect: 'ok', fields: [F('amount', '充抵金额', () => 200)], params: (f, c) => ({ amount: Number(f.amount), billId: c.mainBlue, accountId: c.accountId }) },
  s7: { no: '07', title: '开第二张发票', desc: '另一笔服务 300 元（税 18），单条明细。', insight: '为「已结清账单退货」准备一张干净的蓝字账单。', action: 'create_blue_bill', expect: 'ok', fields: [F('amount', '价税合计', () => 300), F('tax', '税额', () => 18)], params: (f) => ({ lines: [{ amount: Number(f.amount), tax: Number(f.tax) }] }) },
  s8: { no: '08', title: '登记第二笔收款', desc: '客户再付 300 元，登记收款单。', insight: '收款单的 settled_amount 上限防止同一笔钱被反复使用。', action: 'create_receipt', expect: 'ok', fields: [F('amount', '收款金额', () => 300)], params: (f) => ({ amount: Number(f.amount) }) },
  s9: { no: '09', title: '全额核销 → SETTLED', desc: '收款单 300 元全额核销第二张发票，账单变成已结清，未清余额 0。', insight: '记下这一步生成的核销单号，后面反清账要用它。', action: 'apply_payment', expect: 'ok', fields: [F('amount', '核销金额', () => 300)], params: (f, c) => ({ amount: Number(f.amount), billId: c.secondBlue, receiptId: c.receipt2 }) },
  s10: { no: '10', title: '直接红冲（应被拒绝）', desc: '客户此时要退 60 元，直接对已结清账单开红字 —— 主流系统不允许。', insight: '预期拒绝：RED_EXCEEDS_OPEN。可用余额 0，必须先反清账。', action: 'red', expect: 'block', fields: [F('amount', '红冲金额', () => 60), F('tax', '税额', () => 3.4)], params: (f, c) => ({ billId: c.secondBlue, amount: Number(f.amount), tax: Number(f.tax), reason: 'RETURN' }) },
  s11: { no: '11', title: '反清账（FBRA / unapply）', desc: '撤销原来的清账关系：追加 REVERSAL 核销单与分配行，账单重新打开。', insight: '不是把核销行改成取消，而是新增反向事实，完整清账历史可还原。', action: 'reset_clearing', expect: 'ok', fields: [], params: (f, c, R) => ({ writeoffId: R('s9') || c.latestWriteoff }) },
  s12: { no: '12', title: '红冲 60 元（FB08 / credit memo）', desc: '现在有额度了，开红字冲减 60 元（税 3.40），生成借贷反向的独立凭证。', insight: '红冲后未清余额变成 240，而不是把原单改成 240。', action: 'red', expect: 'ok', fields: [F('amount', '红冲金额', () => 60), F('tax', '税额', () => 3.4)], params: (f, c) => ({ billId: c.secondBlue, amount: Number(f.amount), tax: Number(f.tax), reason: 'RETURN' }) },
  s13: { no: '13', title: '重新清账 240（F-32 / apply）', desc: '用同一张收款单（反清账后已核销额回冲）重新核销剩余 240 元，账单回到 SETTLED。', insight: '全程账史只追加；子账 = 总账差异保持 0。', action: 'apply_payment', expect: 'ok', fields: [F('amount', '重新核销金额', () => 240)], params: (f, c) => ({ amount: Number(f.amount), billId: c.secondBlue, receiptId: c.receipt2 }) },
  s14: { no: '14', title: '发起红字确认单', desc: '客户对第一张发票再提 50 元折让，需要对方确认，进入 PENDING_CONFIRM。', insight: '税法口径：确认期默认 72 小时，来自 biz_rule 配置而非硬编码。', action: 'red', expect: 'ok', fields: [F('amount', '金额', () => 50), F('tax', '税额', () => 3)], params: (f, c) => ({ billId: c.mainBlue, amount: Number(f.amount), tax: Number(f.tax), reason: 'ALLOWANCE', needConfirm: true }) },
  s15: { no: '15', title: '对方确认红字', desc: '确认后红字正式过账，生成 CREDIT_NOTE 凭证。', insight: 'PENDING_CONFIRM → CONFIRMED → POSTED，每一步都要命中状态流转表。', action: 'confirm_red', expect: 'ok', fields: [], params: (f, c) => ({ redId: c.pendingRed }) },
  s16: { no: '16', title: '再发一张待确认红字', desc: '又发起 30 元折让，先不确认。', insight: '注意：待确认红字在 DRAFT 阶段就占用额度，防止并发超额。', action: 'red', expect: 'ok', fields: [F('amount', '金额', () => 30), F('tax', '税额', () => 1.8)], params: (f, c) => ({ billId: c.mainBlue, amount: Number(f.amount), tax: Number(f.tax), reason: 'ALLOWANCE', needConfirm: true }) },
  s17: { no: '17', title: '72h 未确认自动作废', desc: '定时任务扫描超时确认单，置 EXPIRED 并释放预留额度。', insight: '额度被正确归还，未清余额回到未发起前的数值。', action: 'expire_red', expect: 'ok', fields: [], params: (f, c) => ({ redId: c.pendingRed }) },
  s18: { no: '18', title: '关闭上一会计期间', desc: '把 2026-11 设为 CLOSED。', insight: '账务日期 biz_date 决定落在哪个期间，与 created_at 无关。', action: 'close_period', expect: 'ok', fields: [F('period', '期间', () => '2026-11')], params: (f) => ({ period: f.period }) },
  s19: { no: '19', title: '跨期过账（应被拒绝）', desc: '试图在已封账的 2026-12 开红字，期间守卫应拦下。', insight: '预期拒绝：PERIOD_CLOSED。反清账/冲销也要落在开放期间。', action: 'violation:period_closed', expect: 'block', fields: [], params: (f, c) => ({ billId: c.mainBlue }) },
  s20: { no: '20', title: '重新打开期间（教学用）', desc: '生产系统需审批，这里为继续演示而重开。', insight: '期间开关本身也是一张可审计的表。', action: 'reopen_period', expect: 'ok', fields: [F('period', '期间', () => '2026-11')], params: (f) => ({ period: f.period }) },
  s21: { no: '21', title: 'FB08 式凭证冲销', desc: '发现第一张发票凭证记错，追加一张借贷完全对调的冲销凭证，原凭证置 REVERSED。', insight: '注意：教学模型只做凭证层冲销、未联动业务层，子账=总账会出现差异 —— 这正是 SAP 冲销必须重置清账的原因。跑完可重置恢复。', action: 'reverse_voucher', expect: 'ok', fields: [F('reason', '冲销原因', () => '凭证科目记错，追加反向凭证冲销')], params: (f, c) => ({ voucherId: c.firstVoucher, reason: f.reason }) },
  s22: { no: '22', title: '打开对账看板', desc: '检查试算平衡、子账=总账、投影漂移与审计链。', insight: '五项自检：借贷平、差异 0、漂移 0、审计完整、账史只追加。', kind: 'view', expect: 'ok', fields: [], layer: 5 },
};
const STEP_ORDER = CHAPTERS.flatMap((c) => c.steps);

const LAB = [
  { key: 'negative_amount', title: '金额写成负数', desc: '试图用 -10 表达业务方向，看 DOMAIN 约束怎么拦。', expect: 'd_money_check / 23514' },
  { key: 'over_writeoff', title: '超额核销', desc: '收款单还有钱，但目标账单未清余额为 0，仍要核销 50。', expect: 'WRITEOFF_EXCEEDS_OPEN' },
  { key: 'red_exceeds_open', title: '已结清直接红冲', desc: '跳过反清账，直接对全额结清的账单开红字。', expect: 'RED_EXCEEDS_OPEN' },
  { key: 'posted_immutable', title: '改写已过账账单', desc: '把 POSTED 账单的金额改成 9999。', expect: 'POSTED_IMMUTABLE' },
  { key: 'direct_gl_write', title: '应用直改会计凭证', desc: 'bill_clerk 直接 UPDATE gl_voucher，绕过过账 API。', expect: 'permission denied / 42501' },
  { key: 'gl_unbalanced', title: '借贷不平凭证', desc: '插一张借 10 / 贷 9 的凭证，看 COMMIT 延迟约束。', expect: 'GL_UNBALANCED' },
  { key: 'idem_conflict', title: '幂等键换请求体', desc: '同一个 idempotency_key 第二次换一份请求体。', expect: 'IDEMPOTENCY_CONFLICT' },
  { key: 'cross_tenant', title: '跨租户引用原单', desc: '租户 2 的红字引用租户 1 的蓝字。', expect: 'CROSS_TENANT' },
  { key: 'nested_red', title: '红字引用红字', desc: '构造红字链，累计校验会漏算。', expect: 'NESTED_RED' },
  { key: 'period_closed', title: '跨期过账', desc: '在已封账期间红冲，期间守卫应拒绝。', expect: 'PERIOD_CLOSED' },
];

// ---------------------------------------------------------------------------
// 运行时状态
// ---------------------------------------------------------------------------
let S = null;              // 数据库快照
let CTX = {};              // 上下文 ID
let METRICS = {};
let LAST = null;           // 最近一次动作结果
let TAB = 'L1';
let BUSY = false;
let RUN_STATUS = '就绪 · 可单步执行，也可一键跑完整剧本';
let drafts = {};
let results = {};          // step id -> resultId
const collapsed = new Set();
const progress = new Set(loadProgress());

function loadProgress() {
  try { return JSON.parse(localStorage.getItem(PROGRESS_KEY) || '[]'); } catch (_) { return []; }
}
function saveProgress() { localStorage.setItem(PROGRESS_KEY, JSON.stringify([...progress])); }
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const fmt = (v) => {
  if (v === null || v === undefined) return '<span class="tag tag-gray">NULL</span>';
  const s = String(v);
  if (/^-?\d+(\.\d+)?$/.test(s)) return Number(s).toLocaleString('zh-CN', { minimumFractionDigits: /\.00$/.test(s) ? 2 : (s.includes('.') ? 2 : 0), maximumFractionDigits: 2 });
  return esc(s);
};
const isNum = (v) => v !== null && /^-?\d+(\.\d+)?$/.test(String(v));
const tagClass = (v) => {
  const s = String(v);
  if (['RED', 'REVERSAL', 'CANCELLED', 'EXPIRED', 'CLOSED', 'OUT'].includes(s)) return 'tag-red';
  if (['POSTED', 'SETTLED', 'ACTIVE', 'COMPLETED', 'APPLY', 'OPEN'].includes(s)) return 'tag-teal';
  if (['BLUE', 'PENDING_CONFIRM', 'PENDING_APPROVAL', 'PARTIAL', 'UNSETTLED', 'DRAFT'].includes(s)) return 'tag-blue';
  return 'tag-gray';
};
const isTagCol = (k) => ['status', 'settle_status', 'entry_type', 'direction', 'side', 'source_type', 'voucher_type', 'action', 'state', 'account_class', 'normal_side', 'account_type', 'ref_type', 'voucher_type'].includes(k);
const cell = (k, v) => {
  if (v === null || v === undefined) return '<span class="tag tag-gray">NULL</span>';
  if (isTagCol(k)) return `<span class="tag ${tagClass(v)}">${esc(v)}</span>`;
  return fmt(v);
};
const toast = (msg) => {
  const t = document.getElementById('toast');
  t.textContent = msg; t.classList.add('show');
  clearTimeout(t._timer); t._timer = setTimeout(() => t.classList.remove('show'), 2600);
};

async function api(path, body) {
  // body 传入（哪怕是 {}）即为 POST；不传才是 GET。
  // 有写动作的端点一律显式传参，避免误发 GET 撞上 405/404。
  const opt = body !== undefined
    ? { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) }
    : {};
  const r = await fetch(API + path, opt);
  let j;
  try { j = await r.json(); }
  catch (_) { throw new Error(`HTTP ${r.status} ${r.statusText}：响应不是 JSON`); }
  if (!r.ok) {
    const detail = typeof j.error === 'string' ? j.error : (j.error?.message || '请求失败');
    throw new Error(`HTTP ${r.status} ${r.statusText}：${detail}`);
  }
  return j;
}
async function refreshState() {
  const j = await api('/state');
  S = j.state; CTX = j.ctx; METRICS = j.metrics;
  renderKpi(); renderScenario(); renderTabs(); renderBody();
}

// ---------------------------------------------------------------------------
// 渲染：KPI / 导航 / 剧本
// ---------------------------------------------------------------------------
function renderKpi() {
  const m = METRICS || {};
  const balanced = Number(m.sum_debit) === Number(m.sum_credit);
  const diff = Number(m.recon_diff ?? 0);
  const drift = Number(m.projection_drift ?? 0);
  const cards = [
    { label: '借贷平衡 Σ借 / Σ贷', value: `${fmt(m.sum_debit)} / ${fmt(m.sum_credit)}`, sub: balanced ? '每张凭证借贷相等' : '不平！检查凭证分录', cls: balanced ? 'good' : 'bad' },
    { label: '子账 = 总账差异', value: fmt(m.recon_diff ?? 0), sub: diff === 0 ? '应收统驭科目与未清项一致' : 'FB08 冲销未联动业务层（剧本 21 步），点重置恢复', cls: diff === 0 ? 'good' : 'bad' },
    { label: '投影漂移行数', value: fmt(m.projection_drift ?? 0), sub: '应恒为 0', cls: drift === 0 ? 'good' : 'bad' },
    { label: '账务净额（仅 POSTED）', value: fmt(m.ledger_net ?? 0), sub: 'bill_ledger 视图，草稿不计入', cls: '' },
    { label: '蓝字未清项合计', value: fmt(m.open_total ?? 0), sub: 'amount − 已过账红字 − 已核销', cls: '' },
    { label: '凭证 / 分录 / 审计', value: `${m.voucher_count ?? 0} / ${m.entry_count ?? 0} / ${m.audit_count ?? 0}`, sub: '账只追加，不删除', cls: '' },
  ];
  document.getElementById('kpiBar').innerHTML = cards.map((c) =>
    `<div class="kpi ${c.cls}"><div class="k-label">${esc(c.label)}</div><div class="k-value">${c.value}</div><div class="k-sub">${esc(c.sub)}</div></div>`).join('');
  document.getElementById('progressPill').textContent = `${progress.size} / ${STEP_ORDER.length}`;
}

function renderTabs() {
  document.getElementById('tabs').innerHTML = TABS.map((t) =>
    `<button class="tab ${TAB === t.id ? 'active' : ''}" data-tab="${t.id}">${t.num ? `<span class="num">${t.num}</span>` : ''}${esc(t.label)}</button>`).join('');
  document.querySelectorAll('.tab').forEach((b) => b.addEventListener('click', () => { TAB = b.dataset.tab; renderTabs(); renderBody(); }));
}

function renderRunner() {
  const el = document.getElementById('runner');
  el.innerHTML = `<span class="run-status" id="runStatus">${esc(RUN_STATUS)}</span>
    <button class="btn btn-xs" id="btnClearProgress">清除进度</button>`;
  document.getElementById('btnClearProgress').onclick = () => { progress.clear(); saveProgress(); renderKpi(); renderScenario(); toast('进度已清除，数据保留'); };
}

function fieldHtml(step, f) {
  const id = step;
  const val = drafts[id]?.[f.key] ?? (typeof f.value === 'function' ? f.value(CTX) : f.value);
  if (f.type === 'select') {
    return `<div class="field"><label>${esc(f.label)}</label><select data-step="${id}" data-key="${f.key}">${f.options.map((o) => `<option ${o === val ? 'selected' : ''}>${esc(o)}</option>`).join('')}</select></div>`;
  }
  return `<div class="field"><label>${esc(f.label)}</label><input data-step="${id}" data-key="${f.key}" value="${esc(val)}"></div>`;
}

function renderScenario() {
  renderRunner();
  const html = CHAPTERS.map((ch) => {
    const done = ch.steps.filter((id) => progress.has(id)).length;
    const isCollapsed = collapsed.has(ch.id);
    const stepsHtml = ch.steps.map((id) => {
      const s = STEPS[id];
      const isDone = progress.has(id);
      const st = results[id];
      const status = isDone ? (st === 'unblocked' ? '<span class="step-status tag tag-amber">未被拦截</span>' : `<span class="step-status tag ${s.expect === 'block' ? 'tag-red' : 'tag-teal'}">${s.expect === 'block' ? '已验证拒绝' : '已执行'}</span>`) : '';
      return `<div class="step ${isDone ? 'done' : ''}" data-step="${id}">
        <div class="step-top">
          <div class="step-no">${s.no}</div>
          <div class="step-main">
            <div class="step-title">${esc(s.title)} ${status}</div>
            <div class="step-desc">${esc(s.desc)}</div>
            <div class="step-insight ${s.expect === 'block' ? 'block' : ''}">${s.expect === 'block' ? '预期拒绝 · ' : ''}${esc(s.insight)}</div>
          </div>
          <div class="step-actions">
            <button class="btn btn-xs ${isDone ? '' : 'btn-run'}" data-run="${id}" ${BUSY ? 'disabled' : ''}>${s.kind === 'view' ? '查看' : '执行'}</button>
            ${s.fields.length ? `<button class="link-btn" data-fields="${id}">参数</button>` : ''}
          </div>
        </div>
        ${s.fields.length ? `<div class="fields" id="fields-${id}" style="display:${collapsed.has('f-' + id) ? 'none' : 'block'}">${s.fields.map((f) => fieldHtml(id, f)).join('')}</div>` : ''}
      </div>`;
    }).join('');
    return `<div class="chapter ${isCollapsed ? 'collapsed' : ''}" data-chapter="${ch.id}">
      <div class="chapter-head" data-toggle-ch="${ch.id}">
        <span class="ch-no">${ch.id.slice(1)}</span><h3>${esc(ch.title)}</h3>
        <span class="ch-count">${done}/${ch.steps.length}</span>
        <button class="btn btn-xs" data-run-chapter="${ch.id}" ${BUSY ? 'disabled' : ''}>运行本章</button>
        <span class="caret">${isCollapsed ? '展开' : '收起'}</span>
      </div>
      <div class="chapter-body">${stepsHtml}</div>
    </div>`;
  }).join('');
  document.getElementById('scenario').innerHTML = html;

  document.querySelectorAll('[data-toggle-ch]').forEach((h) => h.addEventListener('click', (e) => {
    if (e.target.dataset.runChapter) return;
    const id = h.dataset.toggleCh;
    collapsed.has(id) ? collapsed.delete(id) : collapsed.add(id);
    renderScenario();
  }));
  document.querySelectorAll('[data-run-chapter]').forEach((b) => b.addEventListener('click', (e) => { e.stopPropagation(); runSequence(CHAPTERS.find((c) => c.id === b.dataset.runChapter).steps); }));
  document.querySelectorAll('[data-run]').forEach((b) => b.addEventListener('click', () => runSequence([b.dataset.run])));
  document.querySelectorAll('[data-fields]').forEach((b) => b.addEventListener('click', () => {
    const id = 'f-' + b.dataset.fields;
    const box = document.getElementById('fields-' + b.dataset.fields);
    if (collapsed.has(id)) { collapsed.delete(id); box.style.display = 'block'; } else { collapsed.add(id); box.style.display = 'none'; }
  }));
  document.querySelectorAll('.fields input, .fields select').forEach((i) => i.addEventListener('input', () => {
    drafts[i.dataset.step] = drafts[i.dataset.step] || {};
    drafts[i.dataset.step][i.dataset.key] = i.value;
  }));
}

// ---------------------------------------------------------------------------
// 执行
// ---------------------------------------------------------------------------
function stepFields(id) {
  const out = {};
  for (const f of STEPS[id].fields) {
    const v = drafts[id]?.[f.key] ?? (typeof f.value === 'function' ? f.value(CTX) : f.value);
    out[f.key] = v;
  }
  return out;
}
function setStatus(txt) { RUN_STATUS = txt; const e = document.getElementById('runStatus'); if (e) e.textContent = txt; }

async function runSequence(ids) {
  if (BUSY) return;
  BUSY = true; renderScenario();
  let stopped = false;
  try {
    for (const id of ids) {
      const s = STEPS[id];
      if (s.kind === 'view') {
        TAB = 'L' + (s.layer || 5);
        progress.add(id); saveProgress();
        renderTabs(); renderBody(); renderKpi(); renderScenario();
        continue;
      }
      setStatus(`执行 ${s.no} ${s.title} …`);
      const params = s.params(stepFields(id), CTX, (k) => results[k + '_id']) || {};
      const r = await api('/action', { name: s.action, params });
      LAST = r;
      const expected = s.expect === 'block' ? !r.ok : r.ok;
      if (expected) {
        progress.add(id);
        if (r.ok) results[id + '_id'] = r.resultId;
        results[id] = 'done';
      } else {
        results[id] = 'unblocked';
        toast(`${s.no} ${s.title}：${r.ok ? '预期被拒绝却成功了' : '执行失败：' + (r.error?.message || '')}`);
        stopped = true;
      }
      saveProgress();
      S = r.state; CTX = r.ctx; METRICS = r.metrics;
      renderKpi(); renderScenario(); renderTabs();
      TAB = 'SQL'; renderTabs(); renderBody();
      if (stopped) break;
    }
    setStatus(stopped ? '已停止：请查看右侧下钻结果' : '执行完成');
  } catch (e) {
    setStatus('执行中断：' + e.message);
    toast('请求失败：' + e.message);
  } finally {
    BUSY = false;
    renderScenario();
  }
}

async function runLab(item) {
  if (BUSY) return;
  BUSY = true;
  const c = CTX;
  const params = {
    negative_amount: () => ({}),
    over_writeoff: () => ({ amount: 50, billId: c.latestBlue }),
    red_exceeds_open: () => ({ billId: c.secondBlue }),
    posted_immutable: () => ({ billId: c.mainBlue }),
    direct_gl_write: () => ({}),
    gl_unbalanced: () => ({}),
    idem_conflict: () => ({}),
    cross_tenant: () => ({}),
    nested_red: () => ({ redId: c.latestRed }),
    period_closed: () => ({ billId: c.mainBlue }),
  }[item.key]();
  toast('正在尝试：' + item.title);
  try {
    const r = await api('/action', { name: 'violation:' + item.key, params });
    r.meta = {
      business: item.desc,
      mainstream: '主流系统把不变式下沉到 DDL / 触发器，而不是靠应用自觉；失败事务完整回滚，不留脏数据。',
      guards: ['预期错误：' + item.expect, '实际结果见上方横幅与错误码'],
    };
    LAST = r; S = r.state; CTX = r.ctx; METRICS = r.metrics;
    TAB = 'SQL';
    renderKpi(); renderTabs(); renderBody();
    toast(r.ok ? '异常：这次操作没有被数据库拦下' : '已被数据库拒绝：' + (r.error?.code || ''));
  } catch (e) {
    toast('请求失败：' + e.message);
  } finally {
    BUSY = false;
    renderScenario();
  }
}

// ---------------------------------------------------------------------------
// 渲染：主工作区
// ---------------------------------------------------------------------------
function renderBody() {
  const el = document.getElementById('tabBody');
  const t = TABS.find((x) => x.id === TAB);
  if (!S) { el.innerHTML = '<div class="placeholder">正在连接数据库…</div>'; return; }
  if (t.kind === 'layer') el.innerHTML = renderLayer(t.layer);
  else if (t.kind === 'drill') el.innerHTML = renderDrill();
  else if (t.kind === 'lab') el.innerHTML = renderLab();
  else el.innerHTML = renderMap();
  bindBody();
}

function renderLayer(layer) {
  const L = LAYERS[layer - 1];
  const keys = LAYER_TABLES[layer];
  const tables = keys.map((k) => renderTable(k, S[k] || [])).join('');
  const count = keys.reduce((n, k) => n + (S[k] || []).length, 0);
  return `<div class="layer-intro"><h3>第 ${layer} 层 · ${esc(L.name)}　<span style="font-weight:400;font-size:11px">${esc(L.sub)}</span></h3><p>${esc(L.question)}</p></div>
    <div class="section-title">本层数据表　${count} 行记录</div>${tables}`;
}

function renderTable(name, rows) {
  const info = TABLE_INFO[name] || { desc: '' };
  const coll = collapsed.has('t-' + name);
  const delta = LAST?.delta?.[name] || { added: [], changed: [] };
  const keyOf = (r) => String(r.id ?? r.account_code ?? r.period ?? r.tenant_id ?? r.idempotency_key ?? '');
  const addedKeys = new Set(delta.added.map(keyOf));
  const changedKeys = new Set(delta.changed.map((c) => String(c.key)));
  const cols = rows.length ? Object.keys(rows[0]) : [];
  const body = rows.length ? `<div class="table-wrap"><table class="grid"><thead><tr>${cols.map((c) => `<th class="${isNum(rows[0][c]) ? 'num' : ''}">${esc(c)}</th>`).join('')}</tr></thead><tbody>
    ${rows.map((r) => {
      const k = keyOf(r);
      const cls = addedKeys.has(k) ? 'row-added' : (changedKeys.has(k) ? 'row-changed' : '');
      return `<tr class="${cls}">${cols.map((c) => `<td class="${isNum(r[c]) ? 'num' : ''}">${cell(c, r[c])}</td>`).join('')}</tr>`;
    }).join('')}</tbody></table></div>`
    : `<div class="empty">暂无记录 —— 执行左侧业务剧本后，这里会出现真实写入的行</div>`;
  return `<div class="table-card">
    <div class="table-card-head" data-toggle-t="${name}">
      <span class="tname">${esc(name)}</span><span class="tdesc">${esc(info.desc)}</span>
      <span class="count-badge ${delta.added.length || delta.changed.length ? 'hot' : ''}">${rows.length} 行${delta.added.length ? ` · +${delta.added.length}` : ''}</span>
      <span class="caret">${coll ? '展开' : '收起'}</span>
    </div>${coll ? '' : body}</div>`;
}

function explainError(e) {
  if (!e) return '';
  const msg = e.message || '';
  for (const [needle, hint] of MSG_HINT) if (msg.includes(needle)) return hint;
  return ERROR_HINT[e.code] || '数据库约束或触发器拒绝了这次写入 —— 这正是账务系统把规则下沉到 DDL 的意义。';
}

function renderDrill() {
  if (!LAST) return `<div class="placeholder"><h3>还没有执行任何业务动作</h3><p>点击左侧剧本任一步的「执行」，这里会显示：真实 SQL、五层数据变化、借贷分录，以及数据库为什么接受或拒绝。</p></div>`;
  const r = LAST;
  const banner = r.ok
    ? `<div class="result-banner ok"><h3>已提交 · 事务 COMMIT 成功</h3><div>所有约束、触发器与借贷平衡延迟约束都通过；${r.sql.length} 条语句在同一事务内写入。</div></div>`
    : `<div class="result-banner err"><h3>被数据库拒绝 · 事务已 ROLLBACK</h3>
        <div class="r-code">[${esc(r.error.code)}] ${esc(r.error.message)}</div>
        <div class="r-hint">${esc(explainError(r.error))}</div></div>`;
  const meta = r.meta ? `<div class="meta-grid">
      <div class="meta-card"><h4>业务语义</h4><p>${esc(r.meta.business || '规则实验')}</p></div>
      <div class="meta-card"><h4>主流系统对应</h4><p>${esc(r.meta.mainstream || '—')}</p></div>
      <div class="meta-card"><h4>数据库守卫</h4><ul>${(r.meta.guards || []).map((g) => `<li>${esc(g)}</li>`).join('') || '<li>—</li>'}</ul></div>
    </div>` : '';
  const sql = r.sql.length ? `<div class="section-title">实际执行的 SQL（参数已代入，执行时用参数化占位符）</div>
    <div class="sql-list">${r.sql.map((s, i) => `<div class="sql-item"><div class="sql-note">${i + 1}. ${esc(s.note || '')}　·　影响 ${s.rows ?? 0} 行</div><pre class="sql-code">${esc(s.sql)}</pre></div>`).join('')}</div>` : '';
  const groups = [];
  if (r.delta) {
    for (let layer = 1; layer <= 5; layer++) {
      const names = LAYER_TABLES[layer].filter((n) => { const d = r.delta[n]; return d && (d.added.length || d.changed.length); });
      if (!names.length) continue;
      const lines = names.flatMap((n) => {
        const d = r.delta[n];
        const brief = (row) => Object.entries(row).slice(0, 7).map(([k, v]) => `${k}=${v}`).join('  ');
        return [
          ...d.added.map((row) => `<div class="delta-line"><b>+ ${esc(n)}</b>　${esc(brief(row))}</div>`),
          ...d.changed.map((c) => `<div class="delta-line chg"><b>~ ${esc(n)}#${esc(c.key)}</b>　${Object.entries(c.fields).map(([k, v]) => `${esc(k)}: ${esc(v.from)} → <b>${esc(v.to)}</b>`).join('　')}</div>`),
        ];
      });
      groups.push(`<div class="delta-group"><div class="delta-head">第 ${layer} 层 · ${esc(LAYERS[layer - 1].name)}　${lines.length} 处变化</div>${lines.join('')}</div>`);
    }
  }
  return `${banner}${meta}${sql}
    <div class="section-title">自上而下的行级变化（+ 新增 / ~ 变更）</div>
    ${groups.length ? groups.join('') : '<div class="empty">本次操作没有产生数据变化（例如预期被拒绝的动作，事务已回滚）。</div>'}`;
}

function renderLab() {
  return `<div class="layer-intro"><h3>规则实验室 · 故意做错，看数据库怎么拦</h3><p>主流账务系统把不变式下沉到 DDL / 触发器，而不是靠应用自觉。以下操作都会开一个事务尝试写入，失败后完整回滚，不污染演示数据。</p></div>
    <div class="lab-grid">${LAB.map((l, i) => `<div class="lab-card">
      <h4>${String(i + 1).padStart(2, '0')} ${esc(l.title)}</h4><p>${esc(l.desc)}</p>
      <span class="expect">预期：${esc(l.expect)}</span><br>
      <button class="btn btn-xs" data-lab="${l.key}" ${BUSY ? 'disabled' : ''}>尝试执行</button>
    </div>`).join('')}</div>`;
}

function renderMap() {
  const nodes = LAYERS.map((l) => `<div class="map-node" data-goto="L${l.id}">
      <div class="mn-no">LAYER ${l.id}</div><h4>${esc(l.name)}</h4><p>${esc(l.sub)}</p>
      <div class="mn-tables">${esc(LAYER_TABLES[l.id].join(' · '))}</div></div>`).join('');
  const rules = [
    ['金额恒非负，方向显式化', 'd_money CHECK (>=0) + direction / side；红字是金额为正的反向凭证，不做双重取反。'],
    ['已过账不可改，纠错追加反向凭证', 'fn_fact_immutable / fn_gl_voucher_guard / gl_reverse_voucher()；撤销写 direction=REVERSAL 新行。'],
    ['红冲与核销共用同一可用余额', 'open = amount − red_reserved_amount − settled_amount ≥ 0，由 ck_bill_open 兜底。'],
    ['已清账账单红冲必须显式三步', '反清账（FBRA / unapply）→ 红冲（FB08 / credit memo）→ 重新清账（F-32 / apply），绝不自动回冲。'],
    ['子账余额 = 总账统驭科目余额', 'gl_subledger_check.difference 应为 0；凭证冲销若未联动业务层，差异会立刻暴露。'],
    ['应用层只能走过账 API', 'bill_clerk 对 gl_voucher / writeoff_* 只有 SELECT；写入靠 SECURITY DEFINER 函数。'],
    ['幂等 = 唯一键 + 请求体哈希', '同一 key 换金额返回 IDEMPOTENCY_CONFLICT，而不是静默返回旧单。'],
    ['币种最小单位与行级舍入', 'currency_def.minor_units + amount_minor BIGINT + fn_round_lines() 尾差归最后一行。'],
  ].map(([h, d], i) => `<div class="rule-row"><div class="rn">${String(i + 1).padStart(2, '0')}</div><div><b>${esc(h)}</b><br><span style="color:var(--ink-2)">${esc(d)}</span></div></div>`).join('');
  return `<div class="layer-intro"><h3>主流账单系统的五层结构</h3><p>业务单据可以快速变，账务层不能变；两者靠「科目确定规则 posting_rule」解耦。点击任一节点查看该层的真实数据。</p></div>
    <div class="map-flow">${nodes}</div>
    <div class="section-title">八条硬规矩与本项目落点</div><div class="rule-list">${rules}</div>
    <div class="section-title">厂商对照</div>
    <div class="table-card"><div class="table-wrap"><table class="grid">
      <thead><tr><th>本项目</th><th>SAP FI / SD</th><th>Oracle Receivables</th><th>中国数电票</th><th>Stripe / ISO 4217</th></tr></thead>
      <tbody>
        <tr><td>红字贷项凭证</td><td>Credit Memo / FB08 反向凭证</td><td>Credit Memo / Adjustment</td><td>红字发票 + 红字确认单</td><td>Credit note</td></tr>
        <tr><td>核销 / 清账</td><td>F-28 / F-32 Clearing</td><td>Receipt Apply</td><td>—</td><td>Invoice payment</td></tr>
        <tr><td>反清账</td><td>FBRA 重置已清项</td><td>Unapply</td><td>—</td><td>—</td></tr>
        <tr><td>72h 确认期</td><td>—</td><td>—</td><td>72 小时未确认自动作废</td><td>—</td></tr>
        <tr><td>最小货币单位</td><td>货币小数位配置</td><td>币种精度</td><td>两位小数</td><td>minor units 整数</td></tr>
      </tbody></table></div></div>`;
}

function bindBody() {
  document.querySelectorAll('[data-toggle-t]').forEach((h) => h.addEventListener('click', () => {
    const k = 't-' + h.dataset.toggleT;
    collapsed.has(k) ? collapsed.delete(k) : collapsed.add(k);
    renderBody();
  }));
  document.querySelectorAll('[data-lab]').forEach((b) => b.addEventListener('click', () => runLab(LAB.find((l) => l.key === b.dataset.lab))));
  document.querySelectorAll('[data-goto]').forEach((n) => n.addEventListener('click', () => { TAB = n.dataset.goto; renderTabs(); renderBody(); }));
}

// ---------------------------------------------------------------------------
// init
// ---------------------------------------------------------------------------
document.getElementById('btnRunAll').addEventListener('click', () => runSequence(STEP_ORDER.filter((id) => !progress.has(id))));
document.getElementById('btnRefresh').addEventListener('click', async () => { await refreshState(); toast('账本已刷新'); });
document.getElementById('btnReset').addEventListener('click', async () => {
  if (BUSY) return;
  if (!confirm('重置会清空演示库的所有业务单据、凭证与审计记录（保留科目/规则主数据），并清除剧本进度。继续？')) return;
  BUSY = true;
  setStatus('正在重置演示数据…');
  try {
    // 重置是写操作，必须 POST；不传 body 会被 api() 当成 GET。
    const r = await api('/reset', {});
    if (!r.ok) throw new Error(r.error?.message || r.error?.code || '数据库重置失败');
    LAST = null; progress.clear(); results = {}; drafts = {}; saveProgress();
    S = r.state; CTX = r.ctx; METRICS = r.metrics;
    TAB = 'L1';
    renderKpi(); renderTabs(); renderBody();
    toast('演示数据已重置，可以重新跑一遍剧本');
    setStatus('就绪 · 演示数据已重置，可重新跑完整剧本');
  } catch (e) {
    // 失败也要把界面解锁，并且把真实错误显示出来，不能静默留下 BUSY=true。
    try { await refreshState(); } catch (_) { /* 数据库不可用时保留旧快照 */ }
    renderKpi(); renderScenario(); renderTabs(); renderBody();
    toast('重置失败：' + e.message);
    setStatus('重置失败：' + e.message);
  } finally {
    BUSY = false;
    renderScenario();
  }
});

(async function init() {
  try { await refreshState(); }
  catch (e) { document.getElementById('tabBody').innerHTML = `<div class="result-banner err"><h3>无法连接应用数据库</h3><div class="r-code">${esc(e.message)}</div><div class="r-hint">确认 bill-app-db 容器在运行、15432 端口可用，且后端服务已启动。</div></div>`; }
})();
