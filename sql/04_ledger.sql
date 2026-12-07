-- ============================================================================
-- 04_ledger.sql  会计凭证层 + 服务端过账 API   (PostgreSQL 14+)
-- 加载顺序：01_schema.sql -> 02_guards.sql -> [03_acceptance.sql] -> 04 -> 05
--
-- 主流账单/财务系统的骨架：业务单据不直接改总账，过账时由「科目确定规则」
-- 生成一张借贷平衡的会计凭证；红冲 = 反向凭证，核销 = 清账凭证，纠错 = 冲销凭证。
-- 凭证与分录一经过账不可改写，冲销只能追加一张借贷对调的新凭证（SAP FB08 范式）。
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. 借贷方向域、科目表（chart of accounts）、过账模板（科目确定）
-- ---------------------------------------------------------------------------
CREATE DOMAIN d_drcr AS VARCHAR(8) CHECK (VALUE IN ('DEBIT','CREDIT'));

CREATE TABLE gl_account (
    tenant_id       BIGINT       NOT NULL,
    code            VARCHAR(32)  NOT NULL,
    name            VARCHAR(128) NOT NULL,
    account_class   VARCHAR(24)  NOT NULL
                    CHECK (account_class IN
                           ('ASSET','LIABILITY','EQUITY','REVENUE','EXPENSE','CONTROL')),
    normal_side     d_drcr       NOT NULL,
    is_control      BOOLEAN      NOT NULL DEFAULT false,  -- 统驭科目：必须挂子账（party/bill）
    PRIMARY KEY (tenant_id, code)
);

INSERT INTO gl_account (tenant_id, code, name, account_class, normal_side, is_control) VALUES
    (1, '1002',   '银行存款',            'ASSET',     'DEBIT',  false),
    (1, '1122',   '应收账款',            'CONTROL',   'DEBIT',  true),
    (1, '2202',   '预收账款',            'LIABILITY', 'CREDIT', false),
    (1, '222101', '应交税费-销项税额',   'LIABILITY', 'CREDIT', false),
    (1, '6001',   '主营业务收入',        'REVENUE',   'CREDIT', false),
    (1, '2241',   '其他应付款-保证金',   'LIABILITY', 'CREDIT', false);

-- 过账规则：一个业务事件对应一组分录模板，金额来源只能是 gross / net / tax
CREATE TABLE posting_rule (
    tenant_id    BIGINT      NOT NULL,
    rule_key     VARCHAR(64) NOT NULL,
    description  VARCHAR(255),
    PRIMARY KEY (tenant_id, rule_key)
);

CREATE TABLE posting_rule_line (
    tenant_id      BIGINT      NOT NULL,
    rule_key       VARCHAR(64) NOT NULL,
    line_no        INT         NOT NULL,
    side           d_drcr      NOT NULL,
    account_code   VARCHAR(32) NOT NULL,
    amount_source  VARCHAR(16) NOT NULL
                   CHECK (amount_source IN ('GROSS','NET','TAX')),
    PRIMARY KEY (tenant_id, rule_key, line_no),
    CONSTRAINT fk_prl_rule FOREIGN KEY (tenant_id, rule_key)
        REFERENCES posting_rule (tenant_id, rule_key),
    CONSTRAINT fk_prl_account FOREIGN KEY (tenant_id, account_code)
        REFERENCES gl_account (tenant_id, code)
);

INSERT INTO posting_rule (tenant_id, rule_key, description) VALUES
    (1, 'BLUE_RECEIVABLE',            '蓝字应收：借应收 / 贷收入 + 销项税（价外税）'),
    (1, 'RED_RECEIVABLE',             '红字贷项凭证：借收入 + 借销项税 / 贷应收（反向分录）'),
    (1, 'WRITEOFF_PAYMENT',           '收款清账：借银行 / 贷应收'),
    (1, 'WRITEOFF_OFFSET',            '余额充抵：借预收 / 贷应收'),
    (1, 'WRITEOFF_REVERSAL_PAYMENT',  '反清账（收款）：借应收 / 贷银行'),
    (1, 'WRITEOFF_REVERSAL_OFFSET',   '反清账（充抵）：借应收 / 贷预收');

INSERT INTO posting_rule_line
    (tenant_id, rule_key, line_no, side, account_code, amount_source) VALUES
    (1, 'BLUE_RECEIVABLE', 1, 'DEBIT',  '1122',   'GROSS'),
    (1, 'BLUE_RECEIVABLE', 2, 'CREDIT', '6001',   'NET'),
    (1, 'BLUE_RECEIVABLE', 3, 'CREDIT', '222101', 'TAX'),

    (1, 'RED_RECEIVABLE',  1, 'DEBIT',  '6001',   'NET'),
    (1, 'RED_RECEIVABLE',  2, 'DEBIT',  '222101', 'TAX'),
    (1, 'RED_RECEIVABLE',  3, 'CREDIT', '1122',   'GROSS'),

    (1, 'WRITEOFF_PAYMENT', 1, 'DEBIT',  '1002',   'GROSS'),
    (1, 'WRITEOFF_PAYMENT', 2, 'CREDIT', '1122',   'GROSS'),
    (1, 'WRITEOFF_OFFSET',  1, 'DEBIT',  '2202',   'GROSS'),
    (1, 'WRITEOFF_OFFSET',  2, 'CREDIT', '1122',   'GROSS'),

    (1, 'WRITEOFF_REVERSAL_PAYMENT', 1, 'DEBIT',  '1122',   'GROSS'),
    (1, 'WRITEOFF_REVERSAL_PAYMENT', 2, 'CREDIT', '1002',   'GROSS'),
    (1, 'WRITEOFF_REVERSAL_OFFSET',  1, 'DEBIT',  '1122',   'GROSS'),
    (1, 'WRITEOFF_REVERSAL_OFFSET',  2, 'CREDIT', '2202',   'GROSS');

INSERT INTO state_transition (entity_type, from_status, to_status, note) VALUES
    ('GL_VOUCHER', 'POSTED', 'REVERSED', '凭证冲销：原凭证不可改，只追加反向凭证')
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------------
-- 2. 凭证头 / 分录行
--    amount 恒正，方向由 side 表达；amount_minor 是主流支付系统的整数口径
-- ---------------------------------------------------------------------------
CREATE TABLE gl_voucher (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT       NOT NULL,
    voucher_no      VARCHAR(64)  NOT NULL,
    voucher_type    VARCHAR(24)  NOT NULL
                    CHECK (voucher_type IN
                           ('INVOICE','CREDIT_NOTE','CLEARING','REVERSAL','JOURNAL')),
    source_entity   VARCHAR(32)  NOT NULL,
    source_id       BIGINT       NOT NULL,
    reversal_of_id  BIGINT       NULL,
    rule_key        VARCHAR(64)  NOT NULL,
    biz_date        DATE         NOT NULL,
    period          VARCHAR(7)   NOT NULL,
    currency        d_currency   NOT NULL,
    status          VARCHAR(16)  NOT NULL DEFAULT 'POSTED'
                    CHECK (status IN ('POSTED','REVERSED')),
    memo            VARCHAR(255) NULL,
    created_by      BIGINT       NOT NULL,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT uk_gv_no      UNIQUE (tenant_id, voucher_no),
    CONSTRAINT uk_gv_ten_id  UNIQUE (tenant_id, id),
    -- 一个来源单据每种凭证类型只允许一张，天然防重复过账
    CONSTRAINT uk_gv_source  UNIQUE (tenant_id, source_entity, source_id, voucher_type),
    CONSTRAINT fk_gv_reversal FOREIGN KEY (tenant_id, reversal_of_id)
        REFERENCES gl_voucher (tenant_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX idx_gv_period ON gl_voucher (tenant_id, period, status);

CREATE TABLE gl_entry (
    id              BIGSERIAL PRIMARY KEY,
    tenant_id       BIGINT       NOT NULL,
    voucher_id      BIGINT       NOT NULL,
    line_no         INT          NOT NULL,
    side            d_drcr       NOT NULL,
    account_code    VARCHAR(32)  NOT NULL,
    amount          d_pos_money  NOT NULL,
    amount_minor    BIGINT       NOT NULL,
    currency        d_currency   NOT NULL,
    party_id        BIGINT       NULL,
    bill_id         BIGINT       NULL,
    memo            VARCHAR(255) NULL,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT uk_ge_ten_id  UNIQUE (tenant_id, id),
    CONSTRAINT uk_ge_line    UNIQUE (voucher_id, line_no),
    CONSTRAINT ck_ge_minor   CHECK (amount_minor > 0),
    CONSTRAINT fk_ge_voucher FOREIGN KEY (tenant_id, voucher_id)
        REFERENCES gl_voucher (tenant_id, id),
    CONSTRAINT fk_ge_account FOREIGN KEY (tenant_id, account_code)
        REFERENCES gl_account (tenant_id, code)
);
CREATE INDEX idx_ge_account ON gl_entry (tenant_id, account_code);
CREATE INDEX idx_ge_bill    ON gl_entry (tenant_id, bill_id);

-- ---------------------------------------------------------------------------
-- 3. 守卫：期间封账、事实不可变、借贷平衡、最小单位换算
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_gl_voucher_before() RETURNS trigger AS $$
DECLARE v_period varchar(7);
BEGIN
    IF TG_OP = 'INSERT' AND NEW.status <> 'POSTED' THEN
        RAISE EXCEPTION 'GL_STATUS: 凭证必须直接过账，不存在草稿凭证';
    END IF;
    v_period := to_char(NEW.biz_date, 'YYYY-MM');
    NEW.period := v_period;
    IF TG_OP = 'INSERT' OR NEW.biz_date IS DISTINCT FROM OLD.biz_date THEN
        IF EXISTS (SELECT 1 FROM period_close
                    WHERE tenant_id = NEW.tenant_id AND period = v_period
                      AND status = 'CLOSED') THEN
            RAISE EXCEPTION 'PERIOD_CLOSED: 会计期间 % 已封账', v_period;
        END IF;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM currency_def WHERE code = NEW.currency) THEN
        RAISE EXCEPTION 'CURRENCY_NOT_DEFINED: %', NEW.currency;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 凭证只有 status 可变（POSTED -> REVERSED），其余字段与删除一律禁止
CREATE OR REPLACE FUNCTION fn_gl_voucher_guard() RETURNS trigger AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'APPEND_ONLY: 会计凭证不可删除，请追加冲销凭证';
    END IF;
    IF (to_jsonb(NEW) - 'status') IS DISTINCT FROM (to_jsonb(OLD) - 'status') THEN
        RAISE EXCEPTION 'POSTED_IMMUTABLE: 已过账凭证的业务字段不可改写';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status
       AND NOT EXISTS (
            SELECT 1 FROM state_transition
             WHERE entity_type = 'GL_VOUCHER'
               AND from_status = OLD.status AND to_status = NEW.status
       ) THEN
        RAISE EXCEPTION 'ILLEGAL_TRANSITION: GL_VOUCHER % -> %', OLD.status, NEW.status;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_gl_entry_before() RETURNS trigger AS $$
DECLARE
    v_cur   d_currency;
    v_ctrl  boolean;
BEGIN
    SELECT currency INTO v_cur FROM gl_voucher
     WHERE id = NEW.voucher_id AND tenant_id = NEW.tenant_id;
    IF NOT FOUND THEN RAISE EXCEPTION '凭证 % 不存在', NEW.voucher_id; END IF;
    IF v_cur IS DISTINCT FROM NEW.currency THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: 分录与凭证头币种不一致';
    END IF;

    NEW.amount_minor := money_to_minor(NEW.amount, NEW.currency);
    IF NEW.amount_minor <= 0 THEN
        RAISE EXCEPTION 'GL_AMOUNT_TOO_SMALL: 金额 % 小于 % 的最小货币单位',
            NEW.amount, NEW.currency;
    END IF;
    IF money_from_minor(NEW.amount_minor, NEW.currency) <> NEW.amount THEN
        RAISE EXCEPTION 'MONEY_SCALE: 金额 % 无法无损表示为最小货币单位整数', NEW.amount;
    END IF;

    SELECT is_control INTO v_ctrl FROM gl_account
     WHERE tenant_id = NEW.tenant_id AND code = NEW.account_code;
    IF v_ctrl AND NEW.bill_id IS NULL THEN
        RAISE EXCEPTION 'CONTROL_ACCOUNT_REQUIRES_SUBLEDGER: 统驭科目 % 必须挂账单',
            NEW.account_code;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 延迟到 COMMIT 校验，允许「先插凭证头、再插分录行」的事务顺序
CREATE OR REPLACE FUNCTION fn_gl_deferred() RETURNS trigger AS $$
DECLARE
    v_id bigint;
    v_n  int;
    v_d  numeric;
    v_c  numeric;
    v_m  bigint;
BEGIN
    IF TG_TABLE_NAME = 'gl_voucher' THEN
        IF TG_OP = 'DELETE' THEN v_id := OLD.id; ELSE v_id := NEW.id; END IF;
    ELSE
        IF TG_OP = 'DELETE' THEN v_id := OLD.voucher_id; ELSE v_id := NEW.voucher_id; END IF;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gl_voucher WHERE id = v_id) THEN RETURN NULL; END IF;

    SELECT COUNT(*),
           COALESCE(SUM(CASE WHEN side = 'DEBIT'  THEN amount ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN side = 'CREDIT' THEN amount ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN side = 'DEBIT'  THEN amount_minor
                             ELSE -amount_minor END), 0)
      INTO v_n, v_d, v_c, v_m
      FROM gl_entry WHERE voucher_id = v_id;

    IF v_n < 2 THEN
        RAISE EXCEPTION 'GL_UNBALANCED: 凭证 % 至少需要两条分录', v_id;
    END IF;
    IF v_d <> v_c THEN
        RAISE EXCEPTION 'GL_UNBALANCED: 凭证 % 借贷不平，借 % / 贷 %', v_id, v_d, v_c;
    END IF;
    IF v_m <> 0 THEN
        RAISE EXCEPTION 'GL_UNBALANCED: 凭证 % 最小货币单位口径借贷不平', v_id;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_gv_before
    BEFORE INSERT OR UPDATE ON gl_voucher FOR EACH ROW
    EXECUTE FUNCTION fn_gl_voucher_before();
CREATE TRIGGER trg_gv_guard
    BEFORE UPDATE OR DELETE ON gl_voucher FOR EACH ROW
    EXECUTE FUNCTION fn_gl_voucher_guard();
CREATE TRIGGER trg_ge_before
    BEFORE INSERT ON gl_entry FOR EACH ROW EXECUTE FUNCTION fn_gl_entry_before();
CREATE TRIGGER trg_ge_immutable
    BEFORE UPDATE OR DELETE ON gl_entry FOR EACH ROW
    EXECUTE FUNCTION fn_fact_immutable();
CREATE CONSTRAINT TRIGGER ctg_gv_balance
    AFTER INSERT OR UPDATE ON gl_voucher DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_gl_deferred();
CREATE CONSTRAINT TRIGGER ctg_ge_balance
    AFTER INSERT OR UPDATE OR DELETE ON gl_entry DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_gl_deferred();

-- ---------------------------------------------------------------------------
-- 4. 过账 API（SECURITY DEFINER：应用层不得直接写凭证表）
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION gl_post_from_bill(p_tenant bigint, p_bill_id bigint)
RETURNS bigint AS $$
DECLARE
    b        record;
    r        record;
    v_vid    bigint;
    v_no     text;
    v_rule   text;
    v_type   varchar(24);
    v_amount numeric(18,2);
    v_line   int := 0;
BEGIN
    SELECT * INTO b FROM bill
     WHERE id = p_bill_id AND tenant_id = p_tenant FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION '账单 % 不存在', p_bill_id; END IF;
    IF b.status <> 'POSTED' THEN
        RAISE EXCEPTION 'GL_NOT_POSTED: 账单 % 未过账，不生成凭证', p_bill_id;
    END IF;

    v_type := CASE WHEN b.entry_type = 'BLUE' THEN 'INVOICE' ELSE 'CREDIT_NOTE' END;
    v_rule := CASE WHEN b.entry_type = 'BLUE' THEN 'BLUE_' ELSE 'RED_' END
              || b.bill_type::text;
    IF NOT EXISTS (SELECT 1 FROM posting_rule
                    WHERE tenant_id = p_tenant AND rule_key = v_rule) THEN
        RAISE EXCEPTION 'POSTING_RULE_MISSING: 缺少过账规则 %', v_rule;
    END IF;

    v_no := 'VB-' || b.bill_no || '-' || b.entry_type::text;
    SELECT id INTO v_vid FROM gl_voucher
     WHERE tenant_id = p_tenant AND voucher_no = v_no;
    IF FOUND THEN RETURN v_vid; END IF;   -- 幂等：同一来源只过账一次

    INSERT INTO gl_voucher
        (tenant_id, voucher_no, voucher_type, source_entity, source_id, rule_key,
         biz_date, period, currency, status, memo, created_by)
    VALUES
        (p_tenant, v_no, v_type, 'BILL', p_bill_id, v_rule,
         b.biz_date, to_char(b.biz_date, 'YYYY-MM'), b.currency, 'POSTED',
         CASE WHEN b.entry_type = 'RED'
              THEN '红字贷项凭证，冲减蓝字 ' || b.original_bill_id
              ELSE '蓝字发票过账' END,
         b.created_by)
    RETURNING id INTO v_vid;

    FOR r IN SELECT * FROM posting_rule_line
              WHERE tenant_id = p_tenant AND rule_key = v_rule ORDER BY line_no LOOP
        v_amount := CASE r.amount_source
                        WHEN 'GROSS' THEN b.amount
                        WHEN 'NET'   THEN b.net_amount
                        ELSE b.tax_amount END;
        IF v_amount <= 0 THEN CONTINUE; END IF;   -- 零税/零收入不产生 0 金额分录
        v_line := v_line + 1;
        INSERT INTO gl_entry
            (tenant_id, voucher_id, line_no, side, account_code, amount, amount_minor,
             currency, party_id, bill_id, memo)
        VALUES
            (p_tenant, v_vid, v_line, r.side, r.account_code, v_amount,
             money_to_minor(v_amount, b.currency), b.currency,
             b.party_id, p_bill_id, r.amount_source);
    END LOOP;
    RETURN v_vid;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 清账凭证：按核销分配逐条生成，一张分配 = 一组借贷分录
CREATE OR REPLACE FUNCTION gl_post_from_writeoff(p_tenant bigint, p_wo_id bigint)
RETURNS bigint AS $$
DECLARE
    w        record;
    a        record;
    r        record;
    v_vid    bigint;
    v_no     text;
    v_rule   text;
    v_type   varchar(24);
    v_src    d_writeoff_source;
    v_line   int := 0;
BEGIN
    SELECT * INTO w FROM writeoff_record
     WHERE id = p_wo_id AND tenant_id = p_tenant FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION '核销单 % 不存在', p_wo_id; END IF;

    v_no := 'VW-' || w.writeoff_no;
    SELECT id INTO v_vid FROM gl_voucher
     WHERE tenant_id = p_tenant AND voucher_no = v_no;
    IF FOUND THEN RETURN v_vid; END IF;

    IF w.source_type = 'REVERSAL' THEN
        SELECT source_type INTO v_src FROM writeoff_record
         WHERE id = w.reversal_of_id AND tenant_id = p_tenant;
        IF NOT FOUND THEN RAISE EXCEPTION '反清账引用的原核销单不存在'; END IF;
        v_rule := 'WRITEOFF_REVERSAL_' || v_src::text;
        v_type := 'REVERSAL';
    ELSE
        v_rule := 'WRITEOFF_' || w.source_type::text;
        v_type := 'CLEARING';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM posting_rule
                    WHERE tenant_id = p_tenant AND rule_key = v_rule) THEN
        RAISE EXCEPTION 'POSTING_RULE_MISSING: 缺少过账规则 %', v_rule;
    END IF;

    INSERT INTO gl_voucher
        (tenant_id, voucher_no, voucher_type, source_entity, source_id, rule_key,
         biz_date, period, currency, status, memo, created_by)
    VALUES
        (p_tenant, v_no, v_type, 'WRITEOFF_RECORD', p_wo_id, v_rule,
         w.biz_date, to_char(w.biz_date, 'YYYY-MM'), w.currency, 'POSTED',
         '清账凭证 / ' || w.source_type::text, w.created_by)
    RETURNING id INTO v_vid;

    FOR a IN
        SELECT wa.bill_id, wa.allocated_amount, b.party_id
          FROM writeoff_allocation wa
          JOIN bill b ON b.id = wa.bill_id AND b.tenant_id = wa.tenant_id
         WHERE wa.writeoff_record_id = p_wo_id AND wa.tenant_id = p_tenant
         ORDER BY wa.id
    LOOP
        FOR r IN SELECT * FROM posting_rule_line
                  WHERE tenant_id = p_tenant AND rule_key = v_rule ORDER BY line_no LOOP
            v_line := v_line + 1;
            INSERT INTO gl_entry
                (tenant_id, voucher_id, line_no, side, account_code, amount, amount_minor,
                 currency, party_id, bill_id, memo)
            VALUES
                (p_tenant, v_vid, v_line, r.side, r.account_code, a.allocated_amount,
                 money_to_minor(a.allocated_amount, w.currency), w.currency,
                 a.party_id, a.bill_id, w.source_type::text);
        END LOOP;
    END LOOP;
    RETURN v_vid;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 主流冲销（SAP FB08）：借贷对调、金额相同、引用原凭证、原凭证置 REVERSED
CREATE OR REPLACE FUNCTION gl_reverse_voucher(
    p_tenant bigint, p_voucher_id bigint, p_reason text,
    p_biz_date date, p_actor bigint
) RETURNS bigint AS $$
DECLARE
    v      record;
    e      record;
    v_new  bigint;
    v_no   text;
    v_line int := 0;
BEGIN
    SELECT * INTO v FROM gl_voucher
     WHERE id = p_voucher_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '凭证 % 不存在', p_voucher_id; END IF;
    IF v.status <> 'POSTED' THEN
        RAISE EXCEPTION 'GL_ALREADY_REVERSED: 凭证 % 已冲销', p_voucher_id;
    END IF;
    IF v.voucher_type = 'REVERSAL' THEN
        RAISE EXCEPTION 'GL_REVERSAL_CHAIN: 冲销凭证不可再冲销';
    END IF;
    IF p_reason IS NULL OR length(trim(p_reason)) = 0 THEN
        RAISE EXCEPTION 'GL_REASON_REQUIRED: 冲销必须登记原因';
    END IF;

    v_no := 'VR-' || v.voucher_no;
    IF EXISTS (SELECT 1 FROM gl_voucher WHERE tenant_id = p_tenant AND voucher_no = v_no) THEN
        RAISE EXCEPTION 'GL_DUPLICATE_REVERSAL: 凭证 % 已存在冲销凭证', p_voucher_id;
    END IF;

    UPDATE gl_voucher SET status = 'REVERSED' WHERE id = p_voucher_id;
    INSERT INTO gl_voucher
        (tenant_id, voucher_no, voucher_type, source_entity, source_id,
         reversal_of_id, rule_key, biz_date, period, currency, status, memo, created_by)
    VALUES
        (p_tenant, v_no, 'REVERSAL', v.source_entity, v.source_id, p_voucher_id,
         v.rule_key, p_biz_date, to_char(p_biz_date, 'YYYY-MM'), v.currency,
         'POSTED', '冲销 ' || v.voucher_no || '：' || p_reason, p_actor)
    RETURNING id INTO v_new;

    FOR e IN SELECT * FROM gl_entry WHERE voucher_id = p_voucher_id ORDER BY line_no LOOP
        v_line := v_line + 1;
        INSERT INTO gl_entry
            (tenant_id, voucher_id, line_no, side, account_code, amount, amount_minor,
             currency, party_id, bill_id, memo)
        VALUES
            (p_tenant, v_new, v_line,
             CASE WHEN e.side = 'DEBIT' THEN 'CREDIT'::d_drcr ELSE 'DEBIT'::d_drcr END,
             e.account_code, e.amount, e.amount_minor, e.currency,
             e.party_id, e.bill_id, 'REVERSAL');
    END LOOP;
    RETURN v_new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 上线补账：对已有已过账业务单据补生成凭证（同一来源重复调用是幂等的）
CREATE OR REPLACE FUNCTION gl_backfill_all(p_tenant bigint) RETURNS int AS $$
DECLARE r record; v_count int := 0;
BEGIN
    FOR r IN SELECT id FROM bill
              WHERE tenant_id = p_tenant AND status = 'POSTED' ORDER BY id LOOP
        PERFORM gl_post_from_bill(p_tenant, r.id);
        v_count := v_count + 1;
    END LOOP;
    FOR r IN SELECT id FROM writeoff_record
              WHERE tenant_id = p_tenant ORDER BY id LOOP
        PERFORM gl_post_from_writeoff(p_tenant, r.id);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 业务单据过账即生成凭证（bill 头自身完整，无依赖，可自动挂钩）
CREATE OR REPLACE FUNCTION fn_bill_gl_post() RETURNS trigger AS $$
BEGIN
    PERFORM gl_post_from_bill(NEW.tenant_id, NEW.id);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_bill_gl_post
    AFTER UPDATE OF status ON bill FOR EACH ROW
    WHEN (NEW.status = 'POSTED' AND OLD.status <> 'POSTED')
    EXECUTE FUNCTION fn_bill_gl_post();

-- 核销单依赖分配行，必须由服务端 API 在写完分配后显式过账，
-- 不用 AFTER INSERT 立即触发器（否则分配行尚未插入）。

-- ---------------------------------------------------------------------------
-- 5. 服务端业务 API（Q2 / Q7：应用层只能走 posting API，不能直接写账）
-- ---------------------------------------------------------------------------

-- FBRA 反清账：按「整张清账凭证」冲回，不静默改写已清账事实
CREATE OR REPLACE FUNCTION reset_clearing(
    p_tenant bigint, p_writeoff_id bigint, p_actor bigint,
    p_biz_date date DEFAULT CURRENT_DATE,
    p_idem_key text DEFAULT NULL, p_hash text DEFAULT NULL
) RETURNS bigint AS $$
DECLARE
    w          record;
    a          record;
    v_new      bigint;
    v_no       text;
    v_is_new   boolean;
    v_existing bigint;
    v_hash     text;
BEGIN
    v_hash := COALESCE(p_hash, md5('RESET:' || p_writeoff_id));
    SELECT * INTO v_is_new, v_existing
      FROM claim_idempotency(p_tenant, 'RESET_CLEARING', p_idem_key, v_hash,
                             p_actor, '{}'::jsonb);
    IF NOT v_is_new THEN RETURN v_existing; END IF;

    SELECT * INTO w FROM writeoff_record
     WHERE id = p_writeoff_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '核销单 % 不存在', p_writeoff_id; END IF;
    IF w.source_type = 'REVERSAL' THEN
        RAISE EXCEPTION 'RESET_TARGET_INVALID: 不能对反清账单再次反清账';
    END IF;
    IF w.status <> 'POSTED' THEN
        RAISE EXCEPTION 'RESET_TARGET_INVALID: 核销单 % 不是 POSTED', p_writeoff_id;
    END IF;
    IF EXISTS (SELECT 1 FROM writeoff_record
                WHERE tenant_id = p_tenant AND reversal_of_id = p_writeoff_id) THEN
        RAISE EXCEPTION 'ALREADY_RESET: 核销单 % 已被反清账', p_writeoff_id;
    END IF;

    v_no := 'W-REV-' || p_writeoff_id;
    INSERT INTO writeoff_record
        (tenant_id, writeoff_no, source_type, reversal_of_id, amount, currency,
         biz_date, status, created_by)
    VALUES
        (p_tenant, v_no, 'REVERSAL', p_writeoff_id, w.amount, w.currency,
         p_biz_date, 'POSTED', p_actor)
    RETURNING id INTO v_new;

    FOR a IN SELECT bill_id, allocated_amount
               FROM writeoff_allocation
              WHERE writeoff_record_id = p_writeoff_id AND direction = 'APPLY'
              ORDER BY id LOOP
        INSERT INTO writeoff_allocation
            (tenant_id, writeoff_record_id, bill_id, direction, allocated_amount, created_by)
        VALUES (p_tenant, v_new, a.bill_id, 'REVERSAL', a.allocated_amount, p_actor);
    END LOOP;

    UPDATE writeoff_record SET status = 'REVERSED' WHERE id = p_writeoff_id;
    PERFORM gl_post_from_writeoff(p_tenant, v_new);
    PERFORM complete_idempotency(p_tenant, 'RESET_CLEARING', p_idem_key,
                                 'WRITEOFF_RECORD', v_new);
    RETURN v_new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 创建红字：额度校验、原因规则、按行比例分摊 + 尾差归最后一行、确认期配置
CREATE OR REPLACE FUNCTION create_red_bill(
    p_tenant bigint, p_blue_id bigint, p_reason d_reason_type,
    p_amount numeric, p_tax numeric, p_bill_no text,
    p_need_confirm boolean, p_biz_date date, p_actor bigint,
    p_idem_key text DEFAULT NULL, p_hash text DEFAULT NULL
) RETURNS bigint AS $$
DECLARE
    b             record;
    rec           record;
    v_red         bigint;
    v_is_new      boolean;
    v_existing    bigint;
    v_hash        text;
    v_open        numeric(18,2);
    v_red_tax     numeric(18,2);
    v_line_ids    bigint[]  := ARRAY[]::bigint[];
    v_rem         numeric[] := ARRAY[]::numeric[];
    v_tax_rem     numeric[] := ARRAY[]::numeric[];
    v_raw         numeric[] := ARRAY[]::numeric[];
    v_raw_tax     numeric[] := ARRAY[]::numeric[];
    v_amt_arr     numeric[];
    v_tax_arr     numeric[];
    v_total_rem   numeric := 0;
    v_total_trem  numeric := 0;
    v_n           int;
    i             int;
BEGIN
    v_hash := COALESCE(p_hash, md5('RED:' || p_blue_id || ':' || p_amount || ':' || p_bill_no));
    SELECT * INTO v_is_new, v_existing
      FROM claim_idempotency(p_tenant, 'RED_CREATE', p_idem_key, v_hash,
                             p_actor, '{}'::jsonb);
    IF NOT v_is_new THEN RETURN v_existing; END IF;

    SELECT * INTO b FROM bill
     WHERE id = p_blue_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '蓝字账单 % 不存在', p_blue_id; END IF;
    IF b.entry_type <> 'BLUE' OR b.status <> 'POSTED' THEN
        RAISE EXCEPTION 'RED_TARGET_INVALID: 只能红冲已过账蓝字';
    END IF;
    IF p_amount <= 0 OR p_tax < 0 OR p_tax > p_amount THEN
        RAISE EXCEPTION 'RED_AMOUNT_INVALID: 金额必须为正且税额不超过金额';
    END IF;

    v_open := bill_open_amount(p_tenant, p_blue_id);
    IF p_amount > v_open THEN
        RAISE EXCEPTION 'RED_EXCEEDS_OPEN: 红冲 % 超过可用余额 %（已清账需先反清账）',
            p_amount, v_open;
    END IF;
    SELECT COALESCE(SUM(r.tax_amount), 0) INTO v_red_tax
      FROM bill r
     WHERE r.original_bill_id = p_blue_id AND r.entry_type = 'RED'
       AND r.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED');
    IF p_tax + v_red_tax > b.tax_amount THEN
        RAISE EXCEPTION 'RED_TAX_EXCEEDS: 红字税额累计超过蓝字税额';
    END IF;

    -- 主流「开票有误」：全额一次，且此前无任何有效红字
    IF p_reason = 'INVOICE_ERROR' THEN
        IF v_open <> b.amount OR v_red_tax <> 0
           OR EXISTS (SELECT 1 FROM bill r
                       WHERE r.original_bill_id = p_blue_id AND r.entry_type = 'RED'
                         AND r.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')) THEN
            RAISE EXCEPTION 'INVOICE_ERROR_FULL_ONLY: 开票有误只允许首次全额红冲';
        END IF;
        IF p_amount <> b.amount OR p_tax <> b.tax_amount THEN
            RAISE EXCEPTION 'INVOICE_ERROR_FULL_ONLY: 开票有误必须全额红冲';
        END IF;
    END IF;

    INSERT INTO bill
        (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
         amount, tax_amount, currency, biz_date, party_id, created_by,
         original_bill_id, reason_type, status)
    VALUES
        (p_tenant, p_bill_no, 'RED', b.bill_type, 'REVERSAL', b.direction,
         p_amount, p_tax, b.currency, p_biz_date, b.party_id, p_actor,
         p_blue_id, p_reason, 'DRAFT')
    RETURNING id INTO v_red;

    -- 按蓝字各行的剩余可冲额比例分摊；行级舍入尾差归最后一行（Q8）
    FOR rec IN
        SELECT l.id AS line_id,
               GREATEST(l.amount - COALESCE((
                   SELECT SUM(rl.amount) FROM bill_line rl
                   JOIN bill rb ON rb.id = rl.bill_id
                   WHERE rl.original_line_id = l.id
                     AND rb.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')), 0), 0) AS remaining,
               GREATEST(l.tax_amount - COALESCE((
                   SELECT SUM(rl.tax_amount) FROM bill_line rl
                   JOIN bill rb ON rb.id = rl.bill_id
                   WHERE rl.original_line_id = l.id
                     AND rb.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')), 0), 0) AS tax_remaining
          FROM bill_line l WHERE l.bill_id = p_blue_id ORDER BY l.line_no
    LOOP
        v_line_ids := array_append(v_line_ids, rec.line_id);
        v_rem      := array_append(v_rem, rec.remaining);
        v_tax_rem  := array_append(v_tax_rem, rec.tax_remaining);
        v_total_rem  := v_total_rem  + rec.remaining;
        v_total_trem := v_total_trem + rec.tax_remaining;
    END LOOP;

    v_n := COALESCE(array_length(v_line_ids, 1), 0);
    IF v_n = 0 THEN RAISE EXCEPTION 'BLUE_HAS_NO_LINES: 蓝字没有明细行'; END IF;
    IF v_total_rem < p_amount THEN
        RAISE EXCEPTION 'RED_EXCEEDS_LINES: 明细可冲余额不足';
    END IF;
    FOR i IN 1..v_n LOOP
        v_raw     := array_append(v_raw, p_amount * v_rem[i] / v_total_rem);
        v_raw_tax := array_append(v_raw_tax,
                        CASE WHEN v_total_trem > 0
                             THEN p_tax * v_tax_rem[i] / v_total_trem ELSE 0 END);
    END LOOP;
    v_amt_arr := fn_round_lines(v_raw, b.currency);
    v_tax_arr := fn_round_lines(v_raw_tax, b.currency);

    FOR i IN 1..v_n LOOP
        IF v_amt_arr[i] > v_rem[i] OR v_tax_arr[i] > v_tax_rem[i] THEN
            RAISE EXCEPTION 'RED_LINE_EXCEEDS: 第 % 行分摊额超过可冲余额（尾差需调整）', i;
        END IF;
        INSERT INTO bill_line
            (tenant_id, bill_id, line_no, original_line_id, amount, tax_amount)
        VALUES (p_tenant, v_red, i, v_line_ids[i], v_amt_arr[i], v_tax_arr[i]);
    END LOOP;

    IF p_need_confirm THEN
        UPDATE bill SET status = 'PENDING_CONFIRM' WHERE id = v_red;
    ELSE
        UPDATE bill SET status = 'CONFIRMED' WHERE id = v_red;
        UPDATE bill SET status = 'POSTED'    WHERE id = v_red;
    END IF;

    PERFORM complete_idempotency(p_tenant, 'RED_CREATE', p_idem_key, 'BILL', v_red);
    RETURN v_red;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 收款核销（重新清账）：来源额度、目标余额、事实行、清账凭证一次性提交
CREATE OR REPLACE FUNCTION apply_payment_writeoff(
    p_tenant bigint, p_receipt_id bigint, p_bill_id bigint, p_amount numeric,
    p_wo_no text, p_biz_date date, p_actor bigint,
    p_idem_key text DEFAULT NULL, p_hash text DEFAULT NULL
) RETURNS bigint AS $$
DECLARE
    rc         record;
    b          record;
    v_new      bigint;
    v_is_new   boolean;
    v_existing bigint;
    v_hash     text;
BEGIN
    v_hash := COALESCE(p_hash, md5('PAY:' || p_wo_no));
    SELECT * INTO v_is_new, v_existing
      FROM claim_idempotency(p_tenant, 'PAYMENT_WRITEOFF', p_idem_key, v_hash,
                             p_actor, '{}'::jsonb);
    IF NOT v_is_new THEN RETURN v_existing; END IF;

    SELECT * INTO rc FROM payment_receipt
     WHERE id = p_receipt_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '收款单 % 不存在', p_receipt_id; END IF;
    SELECT * INTO b FROM bill
     WHERE id = p_bill_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '账单 % 不存在', p_bill_id; END IF;
    IF rc.currency <> b.currency THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: 收款单与目标账单币种不一致';
    END IF;
    IF rc.amount - rc.settled_amount < p_amount THEN
        RAISE EXCEPTION 'RECEIPT_EXHAUSTED: 收款单可用额不足';
    END IF;
    IF bill_open_amount(p_tenant, p_bill_id) < p_amount THEN
        RAISE EXCEPTION 'WRITEOFF_EXCEEDS_OPEN: 超过账单可核销余额';
    END IF;

    INSERT INTO writeoff_record
        (tenant_id, writeoff_no, source_type, payment_receipt_id, amount,
         currency, biz_date, status, created_by)
    VALUES
        (p_tenant, p_wo_no, 'PAYMENT', p_receipt_id, p_amount,
         b.currency, p_biz_date, 'POSTED', p_actor)
    RETURNING id INTO v_new;

    INSERT INTO writeoff_allocation
        (tenant_id, writeoff_record_id, bill_id, direction, allocated_amount, created_by)
    VALUES (p_tenant, v_new, p_bill_id, 'APPLY', p_amount, p_actor);

    PERFORM gl_post_from_writeoff(p_tenant, v_new);
    PERFORM complete_idempotency(p_tenant, 'PAYMENT_WRITEOFF', p_idem_key,
                                 'WRITEOFF_RECORD', v_new);
    RETURN v_new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- 6. 权限模型：应用层角色只读表 + 只能调用过账 API
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bill_app') THEN
        EXECUTE 'CREATE ROLE bill_app NOLOGIN';
    END IF;
END $$;
GRANT USAGE ON SCHEMA public TO bill_app;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO bill_app;
GRANT EXECUTE ON FUNCTION gl_post_from_bill(bigint, bigint) TO bill_app;
GRANT EXECUTE ON FUNCTION gl_backfill_all(bigint) TO bill_app;
GRANT EXECUTE ON FUNCTION create_red_bill(bigint, bigint, d_reason_type, numeric,
    numeric, text, boolean, date, bigint, text, text) TO bill_app;
GRANT EXECUTE ON FUNCTION reset_clearing(bigint, bigint, bigint, date, text, text) TO bill_app;
GRANT EXECUTE ON FUNCTION apply_payment_writeoff(bigint, bigint, bigint, numeric,
    text, date, bigint, text, text) TO bill_app;

-- ---------------------------------------------------------------------------
-- 7. 总账报表与对账视图
-- ---------------------------------------------------------------------------
-- 试算平衡：按科目汇总借贷发生额与余额（含冲销凭证，净额自然相消）
CREATE VIEW gl_trial_balance AS
SELECT v.tenant_id, e.account_code, a.name, a.account_class, a.normal_side,
       SUM(CASE WHEN e.side = 'DEBIT'  THEN e.amount ELSE 0 END) AS debit_total,
       SUM(CASE WHEN e.side = 'CREDIT' THEN e.amount ELSE 0 END) AS credit_total,
       SUM(CASE WHEN a.normal_side = 'DEBIT'
                THEN CASE WHEN e.side = 'DEBIT' THEN e.amount ELSE -e.amount END
                ELSE CASE WHEN e.side = 'CREDIT' THEN e.amount ELSE -e.amount END
           END) AS balance
FROM gl_entry e
JOIN gl_voucher v ON v.id = e.voucher_id AND v.tenant_id = e.tenant_id
JOIN gl_account a ON a.code = e.account_code AND a.tenant_id = e.tenant_id
GROUP BY v.tenant_id, e.account_code, a.name, a.account_class, a.normal_side;

-- 主流「子账 = 总账」核对：应收统驭科目余额 应等于 蓝字未清项合计
CREATE VIEW gl_subledger_check AS
SELECT COALESCE(g.tenant_id, s.tenant_id) AS tenant_id,
       COALESCE(g.balance, 0)      AS gl_ar_balance,
       COALESCE(s.open_total, 0)   AS subledger_open,
       COALESCE(g.balance, 0) - COALESCE(s.open_total, 0) AS difference
FROM (
    SELECT tenant_id, SUM(balance) AS balance
      FROM gl_trial_balance WHERE account_code = '1122' GROUP BY tenant_id
) g
FULL JOIN (
    SELECT tenant_id,
           SUM(amount - red_posted_amount - settled_amount) AS open_total
      FROM bill WHERE entry_type = 'BLUE' AND status = 'POSTED' GROUP BY tenant_id
) s ON s.tenant_id = g.tenant_id;

-- 价外税三字段口径展示（Q4）
CREATE VIEW bill_tax_breakdown AS
SELECT id, tenant_id, bill_no, entry_type, currency,
       net_amount, tax_amount, amount AS gross_amount,
       round(tax_amount / NULLIF(net_amount, 0) * 100, 4) AS effective_tax_rate
FROM bill;
