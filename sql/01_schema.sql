-- ============================================================================
-- 账单 / 结算体系  修订版 DDL  (PostgreSQL 14+)
-- 修订基线：第一轮评审的 P0 / P1
-- 核心不变式：open_amount = amount - red_reserved_amount - settled_amount >= 0
--   红冲与核销共享同一余额；红字在 DRAFT 即占用额度（预留），POSTED 才进入账务净额
-- 分层：业务单据头可变（带状态流转日志）；账务事实行只追加（撤销靠 REVERSAL 行）
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. 域类型：把枚举与金额约束落到 DDL，而不是只写在文档里
-- ---------------------------------------------------------------------------
CREATE DOMAIN d_entry_type AS VARCHAR(8)
    CHECK (VALUE IN ('BLUE','RED'));
CREATE DOMAIN d_direction AS VARCHAR(8)
    CHECK (VALUE IN ('IN','OUT'));
CREATE DOMAIN d_bill_type AS VARCHAR(32)
    CHECK (VALUE IN ('RECEIVABLE','PAYABLE','PREPAID','DEPOSIT','FEE'));
CREATE DOMAIN d_biz_type AS VARCHAR(32)
    CHECK (VALUE IN ('CONSUME','RECHARGE','REFUND','FEE','REVERSAL'));
CREATE DOMAIN d_reason_type AS VARCHAR(32)
    CHECK (VALUE IN ('RETURN','ALLOWANCE','SERVICE_STOP','INVOICE_ERROR'));
CREATE DOMAIN d_bill_status AS VARCHAR(24)
    CHECK (VALUE IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED','CANCELLED','EXPIRED'));
CREATE DOMAIN d_settle_status AS VARCHAR(16)
    CHECK (VALUE IN ('UNSETTLED','PARTIAL','SETTLED','VOID'));
CREATE DOMAIN d_offset_status AS VARCHAR(24)
    CHECK (VALUE IN ('DRAFT','PENDING_APPROVAL','POSTED','CANCELLED','REVERSED'));
CREATE DOMAIN d_writeoff_source AS VARCHAR(16)
    CHECK (VALUE IN ('PAYMENT','OFFSET','REVERSAL'));
CREATE DOMAIN d_writeoff_status AS VARCHAR(16)
    CHECK (VALUE IN ('POSTED','REVERSED'));
CREATE DOMAIN d_alloc_direction AS VARCHAR(8)
    CHECK (VALUE IN ('APPLY','REVERSAL'));
CREATE DOMAIN d_account_type AS VARCHAR(24)
    CHECK (VALUE IN ('PREPAID','DEPOSIT','CREDIT'));
CREATE DOMAIN d_currency AS CHAR(3)
    CHECK (VALUE::text ~ '^[A-Z]{3}$');
CREATE DOMAIN d_money AS NUMERIC(18,2)
    CHECK (VALUE >= 0);
CREATE DOMAIN d_pos_money AS NUMERIC(18,2)
    CHECK (VALUE > 0);

-- ---------------------------------------------------------------------------
-- 0.1 币种主数据（ISO 4217 minor units）
--     主流支付/账单系统（Stripe 等）金额以「最小货币单位整数」存储与传输：
--     10 USD = 1000，10 JPY = 10，KWD 有 3 位小数。业务层保留 NUMERIC 便于阅读，
--     凭证层用 amount_minor BIGINT 演示整数口径；这里的表是两者换算与校验的依据。
-- ---------------------------------------------------------------------------
CREATE TABLE currency_def (
    code            d_currency    PRIMARY KEY,
    minor_units     SMALLINT      NOT NULL CHECK (minor_units BETWEEN 0 AND 4),
    rounding_mode   VARCHAR(16)   NOT NULL DEFAULT 'HALF_UP'
                    CHECK (rounding_mode IN ('HALF_UP','HALF_EVEN','BANKERS')),
    name            VARCHAR(64)   NOT NULL
);
INSERT INTO currency_def (code, minor_units, name) VALUES
    ('CNY', 2, '人民币'), ('USD', 2, '美元'),   ('EUR', 2, '欧元'),
    ('GBP', 2, '英镑'),   ('HKD', 2, '港元'),   ('JPY', 0, '日元'),
    ('KRW', 0, '韩元'),   ('VND', 0, '越南盾'), ('KWD', 3, '科威特第纳尔'),
    ('BHD', 3, '巴林第纳尔');

-- ---------------------------------------------------------------------------
-- 0.2 业务规则配置（主流 ERP 用配置而非硬编码）
--     tenant_id = 0 表示全局默认；租户级配置优先。
-- ---------------------------------------------------------------------------
CREATE TABLE biz_rule (
    tenant_id       BIGINT        NOT NULL,
    rule_key        VARCHAR(64)   NOT NULL,
    rule_value      JSONB         NOT NULL,
    description     VARCHAR(255)  NULL,
    updated_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, rule_key)
);
INSERT INTO biz_rule (tenant_id, rule_key, rule_value, description) VALUES
    (0, 'RED_CONFIRM_HOURS',   '{"hours": 72}',
       '数电票红字确认单发起后 72 小时未确认自动作废（税法规则，非拍脑袋）'),
    (0, 'REQUIRE_RED_CONFIRM', '{"when": "USED_OR_BOOKED"}',
       '仅当蓝票已做用途确认/入账确认才需对方确认；未确认可直接开红票'),
    (0, 'ROUNDING_MODE',       '{"mode": "HALF_UP", "level": "LINE"}',
       '税额/金额按行先舍入到最小货币单位，再汇总（Stripe 口径）'),
    (0, 'ROUNDING_RESIDUAL',   '{"target": "LAST_LINE"}',
       '行级舍入尾差归最后一行，保证 Σ行 = 单据总额'),
    (0, 'TAX_BASIS',           '{"basis": "TAX_EXCLUSIVE"}',
       '价外税：gross = net + tax；中国增值税发票的金额/税额/价税合计口径'),
    (0, 'CROSS_PARTY_OFFSET',  '{"allowed": false}',
       '跨主体充抵必须走公司间往来 transfer + 审批，不允许静默对冲'),
    (0, 'CLEARED_BILL_RED',    '{"policy": "RESET_CLEARING_FIRST"}',
       '已清账账单红冲：先反清账（FBRA），再红冲（FB08），再重新清账（F-32）');

-- ---------------------------------------------------------------------------
-- 1. 主数据与来源账户
-- ---------------------------------------------------------------------------
CREATE TABLE party (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT        NOT NULL,
    name            VARCHAR(200)  NOT NULL,
    status          VARCHAR(16)   NOT NULL DEFAULT 'ACTIVE'
                    CHECK (status IN ('ACTIVE','FROZEN','CLOSED')),
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT uk_party_tenant_id UNIQUE (tenant_id, id)
);

-- 充抵来源统一为「账户」：红字产生的可抵扣额度先入 CREDIT 账户再用于充抵，
-- 消除原设计 source_type + source_id 的多态关联（P1-6）。
CREATE TABLE source_account (
    id                BIGSERIAL PRIMARY KEY,
    tenant_id         BIGINT        NOT NULL,
    party_id          BIGINT        NOT NULL,
    account_type      d_account_type NOT NULL,
    currency          d_currency    NOT NULL,
    available_amount  d_money       NOT NULL DEFAULT 0,
    frozen_amount     d_money       NOT NULL DEFAULT 0,
    status            VARCHAR(16)   NOT NULL DEFAULT 'ACTIVE'
                      CHECK (status IN ('ACTIVE','FROZEN','CLOSED')),
    version           INT           NOT NULL DEFAULT 0,
    created_at        TIMESTAMPTZ   NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ,
    CONSTRAINT uk_account_tenant_id UNIQUE (tenant_id, id),
    CONSTRAINT uk_account_natural   UNIQUE (tenant_id, party_id, account_type, currency),
    CONSTRAINT fk_account_party FOREIGN KEY (tenant_id, party_id)
        REFERENCES party (tenant_id, id)
);

-- 账户余额流水：只追加，余额是投影
CREATE TABLE account_transaction (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT        NOT NULL,
    account_id      BIGINT        NOT NULL,
    direction       VARCHAR(8)    NOT NULL CHECK (direction IN ('CREDIT','DEBIT')),
    amount          d_pos_money   NOT NULL,
    balance_after   d_money       NOT NULL,
    ref_type        VARCHAR(32)   NOT NULL,
    ref_id          BIGINT        NOT NULL,
    created_by      BIGINT        NOT NULL,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT uk_acctx_tenant_id UNIQUE (tenant_id, id),
    CONSTRAINT fk_acctx_account FOREIGN KEY (tenant_id, account_id)
        REFERENCES source_account (tenant_id, id)
);
CREATE INDEX idx_acctx_account ON account_transaction (tenant_id, account_id, id);

-- 收款单：让「非充抵类核销」有真实来源（P0-3）
CREATE TABLE payment_receipt (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT        NOT NULL,
    receipt_no      VARCHAR(64)   NOT NULL,
    party_id        BIGINT        NOT NULL,
    amount          d_pos_money   NOT NULL,
    settled_amount  d_money       NOT NULL DEFAULT 0,   -- 已核销额，防止同一收款单被反复使用
    currency        d_currency    NOT NULL,
    status          VARCHAR(16)   NOT NULL DEFAULT 'POSTED'
                    CHECK (status IN ('POSTED','REVERSED')),
    biz_date        DATE          NOT NULL,
    received_at     TIMESTAMPTZ   NOT NULL DEFAULT now(),
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT ck_receipt_settled CHECK (settled_amount <= amount),
    CONSTRAINT uk_receipt_no      UNIQUE (tenant_id, receipt_no),
    CONSTRAINT uk_receipt_ten_id  UNIQUE (tenant_id, id),
    CONSTRAINT fk_receipt_party FOREIGN KEY (tenant_id, party_id)
        REFERENCES party (tenant_id, id)
);

-- ---------------------------------------------------------------------------
-- 2. 账单头 / 账单明细
-- ---------------------------------------------------------------------------
CREATE TABLE bill (
    id                  BIGSERIAL PRIMARY KEY,
    tenant_id           BIGINT        NOT NULL,
    bill_no             VARCHAR(64)   NOT NULL,

    entry_type          d_entry_type  NOT NULL,
    bill_type           d_bill_type   NOT NULL,
    biz_type            d_biz_type    NOT NULL,
    direction           d_direction   NOT NULL,

    -- Q4 主流发票口径（价外税）：amount = 价税合计 gross，tax_amount = 税额，
    -- net_amount = 不含税金额；gross = net + tax，三者恒非负。
    -- 头行汇总仍校验 Σline.amount = bill.amount（明细 amount 同为价税合计）。
    amount              d_money       NOT NULL,
    tax_amount          d_money       NOT NULL DEFAULT 0,
    net_amount          NUMERIC(18,2) GENERATED ALWAYS AS (amount - tax_amount) STORED,
    currency            d_currency    NOT NULL,

    -- P0-2：方向是唯一的符号来源，entry_type 只做分类，不再二次取反。
    -- RED.direction 由触发器强制置为蓝字的反方向。
    signed_amount       NUMERIC(18,2) GENERATED ALWAYS AS
        (CASE WHEN direction = 'IN' THEN amount ELSE -amount END) STORED,

    original_bill_id    BIGINT        NULL,
    root_bill_id        BIGINT        NULL,   -- BLUE 恒为 NULL（自身即根）；RED 指向蓝字根
    reason_type         d_reason_type NULL,

    status              d_bill_status NOT NULL DEFAULT 'DRAFT',
    confirm_deadline    TIMESTAMPTZ   NULL,
    posted_at           TIMESTAMPTZ   NULL,
    cancelled_at        TIMESTAMPTZ   NULL,

    party_id            BIGINT        NULL,
    biz_ref_no          VARCHAR(128)  NULL,
    biz_date            DATE          NOT NULL,   -- 账务日期，期间封账依据（P1-8）

    idempotency_scope   VARCHAR(48)   NULL,
    idempotency_key     VARCHAR(128)  NULL,

    -- 三个投影字段均由事实行触发器维护；RED 行恒为 0
    settled_amount      d_money       NOT NULL DEFAULT 0,   -- Σ ACTIVE 核销分配（含 REVERSAL 负向）
    red_reserved_amount d_money       NOT NULL DEFAULT 0,   -- Σ 未终结红字（含 DRAFT/PENDING/CONFIRMED/POSTED）
    red_posted_amount   d_money       NOT NULL DEFAULT 0,   -- Σ 仅 POSTED 红字（账务净额口径）
    settle_status       d_settle_status NOT NULL DEFAULT 'UNSETTLED',

    version             INT           NOT NULL DEFAULT 0,
    remark              VARCHAR(500)  NULL,
    created_by          BIGINT        NOT NULL,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),
    updated_by          BIGINT        NULL,
    updated_at          TIMESTAMPTZ   NULL,

    CONSTRAINT ck_bill_tax
        CHECK (tax_amount <= amount),
    -- P0-1 核心不变式：红冲与核销共享同一可用余额，DB 层硬兜底
    CONSTRAINT ck_bill_open
        CHECK (amount >= settled_amount + red_reserved_amount),
    CONSTRAINT ck_bill_red_posted_le_reserved
        CHECK (red_posted_amount <= red_reserved_amount),

    CONSTRAINT ck_bill_red_ref
        CHECK (entry_type <> 'RED'  OR original_bill_id IS NOT NULL),
    CONSTRAINT ck_bill_blue_ref
        CHECK (entry_type <> 'BLUE' OR original_bill_id IS NULL),
    CONSTRAINT ck_bill_blue_root
        CHECK (entry_type <> 'BLUE' OR root_bill_id IS NULL),
    CONSTRAINT ck_bill_red_root
        CHECK (entry_type <> 'RED'  OR root_bill_id IS NOT NULL),
    CONSTRAINT ck_bill_red_reason
        CHECK (entry_type <> 'RED'  OR reason_type IS NOT NULL),
    CONSTRAINT ck_bill_blue_reason
        CHECK (entry_type <> 'BLUE' OR reason_type IS NULL),
    CONSTRAINT ck_bill_self_ref
        CHECK (original_bill_id IS NULL OR original_bill_id <> id),
    CONSTRAINT ck_bill_blue_status
        CHECK (entry_type <> 'BLUE' OR status NOT IN ('PENDING_CONFIRM','EXPIRED')),
    CONSTRAINT ck_bill_red_cache
        CHECK (entry_type <> 'RED'  OR
               (settled_amount = 0 AND red_reserved_amount = 0
                AND red_posted_amount = 0 AND settle_status = 'UNSETTLED')),
    CONSTRAINT ck_bill_confirm_deadline
        CHECK (status <> 'PENDING_CONFIRM' OR confirm_deadline IS NOT NULL),
    CONSTRAINT ck_bill_posted_at
        CHECK (status <> 'POSTED'    OR posted_at IS NOT NULL),
    CONSTRAINT ck_bill_cancelled_at
        CHECK (status <> 'CANCELLED' OR cancelled_at IS NOT NULL),
    CONSTRAINT ck_bill_idem_pair
        CHECK ((idempotency_key IS NULL AND idempotency_scope IS NULL)
            OR (idempotency_key IS NOT NULL AND idempotency_scope IS NOT NULL)),

    CONSTRAINT uk_bill_tenant_id UNIQUE (tenant_id, id),
    CONSTRAINT fk_bill_original FOREIGN KEY (tenant_id, original_bill_id)
        REFERENCES bill (tenant_id, id) DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT fk_bill_root FOREIGN KEY (tenant_id, root_bill_id)
        REFERENCES bill (tenant_id, id) DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT fk_bill_party FOREIGN KEY (tenant_id, party_id)
        REFERENCES party (tenant_id, id)
);

CREATE UNIQUE INDEX uk_bill_no   ON bill (tenant_id, bill_no);
CREATE UNIQUE INDEX uk_bill_idem ON bill (tenant_id, idempotency_scope, idempotency_key)
    WHERE idempotency_key IS NOT NULL;
-- 红字累计查询覆盖索引（P2）
CREATE INDEX idx_bill_original ON bill
    (tenant_id, original_bill_id, entry_type, status) INCLUDE (amount, tax_amount);
CREATE INDEX idx_bill_root     ON bill (tenant_id, root_bill_id);
CREATE INDEX idx_bill_party    ON bill (tenant_id, party_id, status);
CREATE INDEX idx_bill_biz_date ON bill (tenant_id, biz_type, biz_date);
-- 过期定时任务的部分索引（P2）
CREATE INDEX idx_bill_expire   ON bill (confirm_deadline) WHERE status = 'PENDING_CONFIRM';

CREATE TABLE bill_line (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT        NOT NULL,
    bill_id         BIGINT        NOT NULL,
    line_no         INT           NOT NULL,
    original_line_id BIGINT       NULL,
    item_code       VARCHAR(64)   NULL,
    description     VARCHAR(255)  NULL,
    quantity        NUMERIC(18,4) NOT NULL DEFAULT 1 CHECK (quantity >= 0),
    amount          d_money       NOT NULL,          -- 行价税合计
    tax_amount      d_money       NOT NULL DEFAULT 0, -- 行税额（按行舍入后的值）
    net_amount      NUMERIC(18,2) GENERATED ALWAYS AS (amount - tax_amount) STORED,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT ck_line_tax CHECK (tax_amount <= amount),
    CONSTRAINT uk_line_tenant_id UNIQUE (tenant_id, id),
    CONSTRAINT uk_line_bill_no   UNIQUE (bill_id, line_no),
    CONSTRAINT fk_line_bill FOREIGN KEY (tenant_id, bill_id)
        REFERENCES bill (tenant_id, id),
    CONSTRAINT fk_line_original FOREIGN KEY (tenant_id, original_line_id)
        REFERENCES bill_line (tenant_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX idx_line_original ON bill_line (tenant_id, original_line_id);
CREATE INDEX idx_line_bill     ON bill_line (tenant_id, bill_id);

-- ---------------------------------------------------------------------------
-- 3. 状态机、幂等、审计、期间封账
-- ---------------------------------------------------------------------------
CREATE TABLE state_transition (
    entity_type     VARCHAR(24)   NOT NULL,
    from_status     VARCHAR(24)   NOT NULL,
    to_status       VARCHAR(24)   NOT NULL,
    note            VARCHAR(200)  NULL,
    PRIMARY KEY (entity_type, from_status, to_status)
);

INSERT INTO state_transition (entity_type, from_status, to_status, note) VALUES
    ('BILL_BLUE','DRAFT',           'CONFIRMED',        '蓝字确认'),
    ('BILL_BLUE','CONFIRMED',       'POSTED',           '蓝字过账'),
    ('BILL_BLUE','DRAFT',           'CANCELLED',        '未过账可取消'),
    ('BILL_BLUE','CONFIRMED',       'CANCELLED',        '未过账可取消'),
    ('BILL_RED', 'DRAFT',           'PENDING_CONFIRM',  '需对方确认'),
    ('BILL_RED', 'DRAFT',           'CONFIRMED',        '免确认路径'),
    ('BILL_RED', 'PENDING_CONFIRM', 'CONFIRMED',        '对方确认'),
    ('BILL_RED', 'CONFIRMED',       'POSTED',           '红字过账'),
    ('BILL_RED', 'PENDING_CONFIRM', 'EXPIRED',          '超时释放预留额度'),
    ('BILL_RED', 'PENDING_CONFIRM', 'CANCELLED',        '释放预留额度'),
    ('BILL_RED', 'DRAFT',           'CANCELLED',        NULL),
    ('BILL_RED', 'CONFIRMED',       'CANCELLED',        NULL),
    ('OFFSET_REQUEST','DRAFT',             'PENDING_APPROVAL', NULL),
    ('OFFSET_REQUEST','PENDING_APPROVAL',  'POSTED',            '充抵过账'),
    ('OFFSET_REQUEST','POSTED',            'REVERSED',          '追加冲正而非改写账史'),
    ('OFFSET_REQUEST','DRAFT',             'CANCELLED',         NULL),
    ('OFFSET_REQUEST','PENDING_APPROVAL',  'CANCELLED',         NULL),
    ('WRITEOFF_RECORD','POSTED',           'REVERSED',          NULL);

CREATE TABLE idempotency_record (
    tenant_id       BIGINT        NOT NULL,
    scope           VARCHAR(48)   NOT NULL,
    idempotency_key VARCHAR(128)  NOT NULL,
    request_hash    CHAR(64)      NOT NULL,     -- sha256(canonical_json) hex
    state           VARCHAR(16)   NOT NULL DEFAULT 'IN_PROGRESS'
                    CHECK (state IN ('IN_PROGRESS','COMPLETED')),
    result_type     VARCHAR(32)   NULL,
    result_id       BIGINT        NULL,
    payload         JSONB         NULL,
    created_by      BIGINT        NULL,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    completed_at    TIMESTAMPTZ   NULL,
    PRIMARY KEY (tenant_id, scope, idempotency_key),
    CONSTRAINT ck_idem_completed CHECK
        (state <> 'COMPLETED' OR (result_id IS NOT NULL AND completed_at IS NOT NULL))
);

CREATE TABLE audit_event (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT        NOT NULL,
    entity_type     VARCHAR(32)   NOT NULL,
    entity_id       BIGINT        NOT NULL,
    action          VARCHAR(32)   NOT NULL,
    from_status     VARCHAR(24)   NULL,
    to_status       VARCHAR(24)   NULL,
    actor_id        BIGINT        NULL,
    payload         JSONB         NULL,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now()
);
CREATE INDEX idx_audit_entity ON audit_event (tenant_id, entity_type, entity_id, id);

CREATE TABLE period_close (
    tenant_id       BIGINT        NOT NULL,
    period          VARCHAR(7)    NOT NULL CHECK (period ~ '^\d{4}-\d{2}$'),
    status          VARCHAR(16)   NOT NULL DEFAULT 'CLOSED'
                    CHECK (status IN ('OPEN','CLOSED')),
    closed_by       BIGINT        NULL,
    closed_at       TIMESTAMPTZ   NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, period)
);

-- ---------------------------------------------------------------------------
-- 4. 充抵单（业务单据）+ 草稿分配行
-- ---------------------------------------------------------------------------
CREATE TABLE offset_request (
    id                  BIGSERIAL PRIMARY KEY,
    tenant_id           BIGINT        NOT NULL,
    offset_no           VARCHAR(64)   NOT NULL,
    source_account_id   BIGINT        NOT NULL,
    party_id            BIGINT        NOT NULL,
    currency            d_currency    NOT NULL,
    offset_amount       d_pos_money   NOT NULL,
    biz_date            DATE          NOT NULL,
    status              d_offset_status NOT NULL DEFAULT 'DRAFT',
    idempotency_scope   VARCHAR(48)   NULL,
    idempotency_key     VARCHAR(128)  NULL,
    approved_by         BIGINT        NULL,
    approved_at         TIMESTAMPTZ   NULL,
    posted_at           TIMESTAMPTZ   NULL,
    cancelled_at        TIMESTAMPTZ   NULL,
    version             INT           NOT NULL DEFAULT 0,
    created_by          BIGINT        NOT NULL,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT uk_offset_no       UNIQUE (tenant_id, offset_no),
    CONSTRAINT uk_offset_ten_id   UNIQUE (tenant_id, id),
    CONSTRAINT ck_offset_posted   CHECK (status <> 'POSTED'    OR posted_at IS NOT NULL),
    CONSTRAINT ck_offset_cancel   CHECK (status <> 'CANCELLED' OR cancelled_at IS NOT NULL),
    CONSTRAINT ck_offset_idem_pair CHECK
        ((idempotency_key IS NULL AND idempotency_scope IS NULL)
      OR (idempotency_key IS NOT NULL AND idempotency_scope IS NOT NULL)),
    CONSTRAINT fk_offset_account FOREIGN KEY (tenant_id, source_account_id)
        REFERENCES source_account (tenant_id, id),
    CONSTRAINT fk_offset_party FOREIGN KEY (tenant_id, party_id)
        REFERENCES party (tenant_id, id)
);
CREATE UNIQUE INDEX uk_offset_idem ON offset_request
    (tenant_id, idempotency_scope, idempotency_key) WHERE idempotency_key IS NOT NULL;
CREATE INDEX idx_offset_status ON offset_request (tenant_id, status, created_at);

-- 草稿阶段的分配行，可改可删；过账后冻结，正式事实写入 writeoff_allocation
CREATE TABLE offset_request_item (
    id                  BIGSERIAL PRIMARY KEY,
    tenant_id           BIGINT        NOT NULL,
    offset_request_id   BIGINT        NOT NULL,
    bill_id             BIGINT        NOT NULL,
    allocated_amount    d_pos_money   NOT NULL,
    CONSTRAINT uk_item_req_bill UNIQUE (offset_request_id, bill_id),
    CONSTRAINT fk_item_request  FOREIGN KEY (tenant_id, offset_request_id)
        REFERENCES offset_request (tenant_id, id),
    CONSTRAINT fk_item_bill     FOREIGN KEY (tenant_id, bill_id)
        REFERENCES bill (tenant_id, id)
);
CREATE INDEX idx_item_bill ON offset_request_item (tenant_id, bill_id);

-- ---------------------------------------------------------------------------
-- 5. 通用核销事实（P0-3）：充抵只是 source_type=OFFSET 的一种来源
--    原 offset_allocation 合并进 writeoff_allocation，避免两张分配表喂同一个缓存
-- ---------------------------------------------------------------------------
CREATE TABLE writeoff_record (
    id                  BIGSERIAL PRIMARY KEY,
    tenant_id           BIGINT        NOT NULL,
    writeoff_no         VARCHAR(64)   NOT NULL,
    source_type         d_writeoff_source NOT NULL,
    offset_request_id   BIGINT        NULL,
    payment_receipt_id  BIGINT        NULL,
    reversal_of_id      BIGINT        NULL,
    amount              d_pos_money   NOT NULL,
    currency            d_currency    NOT NULL,
    biz_date            DATE          NOT NULL,
    status              d_writeoff_status NOT NULL DEFAULT 'POSTED',
    idempotency_scope   VARCHAR(48)   NULL,
    idempotency_key     VARCHAR(128)  NULL,
    posted_at           TIMESTAMPTZ   NOT NULL DEFAULT now(),
    created_by          BIGINT        NOT NULL,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT ck_wo_source_ref CHECK (
           (source_type = 'OFFSET'   AND offset_request_id  IS NOT NULL
                                     AND payment_receipt_id IS NULL AND reversal_of_id IS NULL)
        OR (source_type = 'PAYMENT'  AND payment_receipt_id IS NOT NULL
                                     AND offset_request_id  IS NULL AND reversal_of_id IS NULL)
        OR (source_type = 'REVERSAL' AND reversal_of_id     IS NOT NULL
                                     AND offset_request_id  IS NULL AND payment_receipt_id IS NULL)
    ),
    CONSTRAINT ck_wo_idem_pair CHECK
        ((idempotency_key IS NULL AND idempotency_scope IS NULL)
      OR (idempotency_key IS NOT NULL AND idempotency_scope IS NOT NULL)),
    CONSTRAINT uk_wo_no       UNIQUE (tenant_id, writeoff_no),
    CONSTRAINT uk_wo_ten_id   UNIQUE (tenant_id, id),
    CONSTRAINT fk_wo_offset   FOREIGN KEY (tenant_id, offset_request_id)
        REFERENCES offset_request (tenant_id, id),
    CONSTRAINT fk_wo_payment  FOREIGN KEY (tenant_id, payment_receipt_id)
        REFERENCES payment_receipt (tenant_id, id),
    CONSTRAINT fk_wo_reversal FOREIGN KEY (tenant_id, reversal_of_id)
        REFERENCES writeoff_record (tenant_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX uk_wo_idem ON writeoff_record
    (tenant_id, idempotency_scope, idempotency_key) WHERE idempotency_key IS NOT NULL;

-- 账务事实行：只 INSERT，禁止 UPDATE/DELETE；撤销用 direction=REVERSAL 的新行
CREATE TABLE writeoff_allocation (
    id                  BIGSERIAL PRIMARY KEY,
    tenant_id           BIGINT        NOT NULL,
    writeoff_record_id  BIGINT        NOT NULL,
    bill_id             BIGINT        NOT NULL,
    direction           d_alloc_direction NOT NULL,   -- APPLY(+1) / REVERSAL(-1)
    allocated_amount    d_pos_money   NOT NULL,
    created_by          BIGINT        NOT NULL,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT uk_wa_ten_id UNIQUE (tenant_id, id),
    CONSTRAINT uk_wa_rec_bill_dir UNIQUE (writeoff_record_id, bill_id, direction),
    CONSTRAINT fk_wa_record FOREIGN KEY (tenant_id, writeoff_record_id)
        REFERENCES writeoff_record (tenant_id, id),
    CONSTRAINT fk_wa_bill   FOREIGN KEY (tenant_id, bill_id)
        REFERENCES bill (tenant_id, id)
);
CREATE INDEX idx_wa_bill ON writeoff_allocation (tenant_id, bill_id);

-- 读兼容视图：保留旧设计里 offset_allocation 的查询面，避免下游回归
CREATE VIEW offset_allocation AS
SELECT wa.id,
       wa.tenant_id,
       COALESCE(wr.offset_request_id, rv.offset_request_id) AS offset_request_id,
       wa.bill_id,
       wa.allocated_amount,
       CASE WHEN wa.direction = 'REVERSAL' THEN 'CANCELLED' ELSE 'ACTIVE' END AS status,
       wa.created_at
FROM writeoff_allocation wa
JOIN writeoff_record wr ON wr.id = wa.writeoff_record_id
                       AND wr.tenant_id = wa.tenant_id
LEFT JOIN writeoff_record rv ON rv.id = wr.reversal_of_id
                            AND rv.tenant_id = wr.tenant_id
WHERE wr.source_type IN ('OFFSET','REVERSAL');
