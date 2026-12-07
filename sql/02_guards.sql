-- ============================================================================
-- 约束触发器 / 守卫函数 / 对账视图   (在 01_schema.sql 之后执行)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 通用计算：配置、最小货币单位、行级舍入、币种精度守卫
-- ---------------------------------------------------------------------------
-- 主流 ERP 的规则不写死在代码里；租户级配置优先于 tenant_id=0 的全局默认
CREATE OR REPLACE FUNCTION biz_rule_int(
    p_tenant bigint, p_key text, p_field text, p_default int
) RETURNS int AS $$
DECLARE v int;
BEGIN
    SELECT (rule_value->>p_field)::int INTO v
      FROM biz_rule
     WHERE rule_key = p_key AND tenant_id IN (p_tenant, 0)
     ORDER BY tenant_id DESC LIMIT 1;
    RETURN COALESCE(v, p_default);
END;
$$ LANGUAGE plpgsql STABLE;

-- 最小货币单位换算（Stripe / ISO 4217 口径）
CREATE OR REPLACE FUNCTION money_to_minor(p_amount numeric, p_currency d_currency)
RETURNS bigint AS $$
DECLARE v_units int;
BEGIN
    SELECT minor_units INTO v_units FROM currency_def WHERE code = p_currency;
    IF NOT FOUND THEN RAISE EXCEPTION 'CURRENCY_NOT_DEFINED: %', p_currency; END IF;
    RETURN round(p_amount * (10::numeric ^ v_units));
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION money_from_minor(p_minor bigint, p_currency d_currency)
RETURNS numeric AS $$
DECLARE v_units int;
BEGIN
    SELECT minor_units INTO v_units FROM currency_def WHERE code = p_currency;
    IF NOT FOUND THEN RAISE EXCEPTION 'CURRENCY_NOT_DEFINED: %', p_currency; END IF;
    RETURN p_minor::numeric / (10::numeric ^ v_units);
END;
$$ LANGUAGE plpgsql STABLE;

-- Q8：行级先舍入到最小货币单位，尾差归最后一行（保证 Σ行 = 单据总额）
CREATE OR REPLACE FUNCTION fn_round_lines(p_lines numeric[], p_currency d_currency)
RETURNS numeric[] AS $$
DECLARE
    v_units  int;
    v_factor numeric;
    v_total  bigint;
    v_sum    bigint := 0;
    v_res    numeric[] := ARRAY[]::numeric[];
    v_m      bigint;
    v_n      int;
    v_i      int;
BEGIN
    SELECT minor_units INTO v_units FROM currency_def WHERE code = p_currency;
    IF NOT FOUND THEN RAISE EXCEPTION 'CURRENCY_NOT_DEFINED: %', p_currency; END IF;
    v_n := COALESCE(array_length(p_lines, 1), 0);
    IF v_n = 0 THEN RETURN v_res; END IF;
    v_factor := 10::numeric ^ v_units;
    v_total  := round((SELECT sum(x) FROM unnest(p_lines) AS x) * v_factor);
    FOR v_i IN 1..v_n LOOP
        v_m   := round(p_lines[v_i] * v_factor);
        v_res := array_append(v_res, v_m / v_factor);
        v_sum := v_sum + v_m;
    END LOOP;
    v_res[v_n] := v_res[v_n] + (v_total - v_sum) / v_factor;
    RETURN v_res;
END;
$$ LANGUAGE plpgsql STABLE;

-- Q5：金额小数位不得超过币种 exponent；币种必须先在主数据里定义
CREATE OR REPLACE FUNCTION fn_money_scale_guard() RETURNS trigger AS $$
DECLARE
    v_j     jsonb;
    v_cur   text;
    v_units int;
    v_amt   numeric;
    v_tax   numeric;
BEGIN
    v_j   := to_jsonb(NEW);
    v_cur := v_j->>'currency';
    IF v_cur IS NULL THEN RETURN NEW; END IF;
    SELECT minor_units INTO v_units FROM currency_def WHERE code = v_cur::d_currency;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'CURRENCY_NOT_DEFINED: 币种 % 未在 currency_def 定义', v_cur;
    END IF;
    v_amt := COALESCE((v_j->>'amount')::numeric, (v_j->>'offset_amount')::numeric);
    v_tax := (v_j->>'tax_amount')::numeric;
    IF v_amt IS NOT NULL AND round(v_amt, v_units) <> v_amt THEN
        RAISE EXCEPTION 'MONEY_SCALE: 金额 % 超出币种 % 的 % 位小数', v_amt, v_cur, v_units;
    END IF;
    IF v_tax IS NOT NULL AND round(v_tax, v_units) <> v_tax THEN
        RAISE EXCEPTION 'MONEY_SCALE: 税额 % 超出币种 % 的 % 位小数', v_tax, v_cur, v_units;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_calc_settle_status(
    p_amount numeric, p_red_reserved numeric, p_settled numeric
) RETURNS d_settle_status AS $$
DECLARE v_net numeric(18,2);
BEGIN
    v_net := p_amount - p_red_reserved;
    IF v_net <= 0 THEN RETURN 'VOID'::d_settle_status; END IF;
    IF p_settled = 0 THEN RETURN 'UNSETTLED'::d_settle_status; END IF;
    IF p_settled >= v_net THEN RETURN 'SETTLED'::d_settle_status; END IF;
    RETURN 'PARTIAL'::d_settle_status;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- 红冲与核销共用的可用余额（P0-1）
CREATE OR REPLACE FUNCTION bill_open_amount(p_tenant bigint, p_bill_id bigint)
RETURNS numeric AS $$
DECLARE v_open numeric(18,2);
BEGIN
    SELECT amount - red_reserved_amount - settled_amount INTO v_open
    FROM bill WHERE id = p_bill_id AND tenant_id = p_tenant AND entry_type = 'BLUE';
    IF NOT FOUND THEN
        RAISE EXCEPTION '账单 % 不存在或非蓝字', p_bill_id;
    END IF;
    RETURN v_open;
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------------------------------------------------------------------------
-- 幂等：先占坑再完成；同键不同请求体返回冲突，同键并发由唯一约束串行化
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION claim_idempotency(
    p_tenant bigint, p_scope text, p_key text, p_hash text,
    p_actor bigint, p_payload jsonb,
    OUT is_new boolean, OUT result_id bigint
) AS $$
DECLARE
    v_hash   char(64);
    v_state  varchar(16);
    v_rid    bigint;
BEGIN
    IF p_key IS NULL OR p_scope IS NULL THEN
        is_new := true; result_id := NULL; RETURN;
    END IF;

    INSERT INTO idempotency_record
        (tenant_id, scope, idempotency_key, request_hash, state, payload, created_by)
    VALUES
        (p_tenant, p_scope, p_key, p_hash, 'IN_PROGRESS', p_payload, p_actor)
    ON CONFLICT (tenant_id, scope, idempotency_key) DO NOTHING;

    IF FOUND THEN
        is_new := true; result_id := NULL; RETURN;
    END IF;

    SELECT request_hash, state, ir.result_id INTO v_hash, v_state, v_rid
    FROM idempotency_record ir
    WHERE ir.tenant_id = p_tenant AND ir.scope = p_scope AND ir.idempotency_key = p_key;

    IF v_hash <> p_hash THEN
        RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT: 同一幂等键对应不同请求体';
    END IF;
    IF v_state <> 'COMPLETED' THEN
        RAISE EXCEPTION 'IDEMPOTENCY_IN_PROGRESS: 并发重复提交，请稍后重试';
    END IF;
    is_new := false; result_id := v_rid; RETURN;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION complete_idempotency(
    p_tenant bigint, p_scope text, p_key text,
    p_result_type text, p_result_id bigint
) RETURNS void AS $$
BEGIN
    IF p_key IS NULL OR p_scope IS NULL THEN RETURN; END IF;
    UPDATE idempotency_record
       SET state = 'COMPLETED', result_type = p_result_type,
           result_id = p_result_id, completed_at = now()
     WHERE tenant_id = p_tenant AND scope = p_scope
       AND idempotency_key = p_key AND state = 'IN_PROGRESS';
    IF NOT FOUND THEN
        RAISE EXCEPTION '幂等记录缺失或已被完成';
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- bill 头：引用继承、状态机、过账守卫
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_bill_before() RETURNS trigger AS $$
DECLARE
    v_tenant     bigint;
    v_entry      d_entry_type;
    v_status     d_bill_status;
    v_direction  d_direction;
    v_currency   d_currency;
    v_bill_type  d_bill_type;
    v_blue_id    bigint;
    v_period     varchar(7);
BEGIN
    IF TG_OP = 'INSERT' AND NEW.status <> 'DRAFT' THEN
        RAISE EXCEPTION '初始状态必须为 DRAFT，状态变更请走 state_transition';
    END IF;

    IF NEW.entry_type = 'RED' THEN
        SELECT b.tenant_id, b.entry_type, b.status, b.direction, b.currency, b.bill_type, b.id
          INTO v_tenant, v_entry, v_status, v_direction, v_currency, v_bill_type, v_blue_id
          FROM bill b WHERE b.id = NEW.original_bill_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION '红字引用的蓝字账单 % 不存在', NEW.original_bill_id;
        END IF;
        IF v_tenant <> NEW.tenant_id THEN
            RAISE EXCEPTION 'CROSS_TENANT: 红字与原单不属于同一租户';
        END IF;
        IF v_entry <> 'BLUE' THEN
            RAISE EXCEPTION 'NESTED_RED: 红字只能引用蓝字，禁止红字链';
        END IF;
        IF v_status <> 'POSTED' THEN
            RAISE EXCEPTION '红字只能冲减已 POSTED 的蓝字账单';
        END IF;

        -- P0-2：方向是唯一符号来源；红字方向强制为蓝字反方向
        NEW.direction      := CASE WHEN v_direction = 'IN' THEN 'OUT'::d_direction
                                   ELSE 'IN'::d_direction END;
        NEW.currency       := v_currency;
        NEW.bill_type      := v_bill_type;
        NEW.root_bill_id   := v_blue_id;
        NEW.settled_amount      := 0;
        NEW.red_reserved_amount := 0;
        NEW.red_posted_amount   := 0;
        NEW.settle_status       := 'UNSETTLED'::d_settle_status;
    ELSE
        NEW.settle_status := fn_calc_settle_status(
            NEW.amount, NEW.red_reserved_amount, NEW.settled_amount);
    END IF;

    IF TG_OP = 'UPDATE' THEN
        NEW.updated_at := now();

        IF NEW.entry_type IS DISTINCT FROM OLD.entry_type THEN
            RAISE EXCEPTION 'entry_type 不可变更';
        END IF;

        IF NEW.status IS DISTINCT FROM OLD.status THEN
            IF OLD.status IN ('CANCELLED','EXPIRED') THEN
                RAISE EXCEPTION '终态 % 不可再流转', OLD.status;
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM state_transition
                 WHERE entity_type = 'BILL_' || NEW.entry_type::text
                   AND from_status = OLD.status::text
                   AND to_status   = NEW.status::text
            ) THEN
                RAISE EXCEPTION 'ILLEGAL_TRANSITION: % % -> %',
                    NEW.entry_type, OLD.status, NEW.status;
            END IF;
        END IF;

        -- 已 POSTED 的业务字段不可回写（投影字段除外）
        IF OLD.status = 'POSTED' AND (
               NEW.amount IS DISTINCT FROM OLD.amount
            OR NEW.tax_amount IS DISTINCT FROM OLD.tax_amount
            OR NEW.entry_type IS DISTINCT FROM OLD.entry_type
            OR NEW.original_bill_id IS DISTINCT FROM OLD.original_bill_id
            OR NEW.root_bill_id IS DISTINCT FROM OLD.root_bill_id
            OR NEW.bill_no IS DISTINCT FROM OLD.bill_no
            OR NEW.currency IS DISTINCT FROM OLD.currency
            OR NEW.direction IS DISTINCT FROM OLD.direction
            OR NEW.bill_type IS DISTINCT FROM OLD.bill_type
            OR NEW.biz_type IS DISTINCT FROM OLD.biz_type
            OR NEW.party_id IS DISTINCT FROM OLD.party_id
            OR NEW.biz_date IS DISTINCT FROM OLD.biz_date
            OR NEW.reason_type IS DISTINCT FROM OLD.reason_type
        ) THEN
            RAISE EXCEPTION 'POSTED_IMMUTABLE: 已过账单不可改写金额或业务字段';
        END IF;
    END IF;

    -- Q6：确认时限来自配置（默认 72h，对应数电票红字确认单的法定确认期）
    IF NEW.status = 'PENDING_CONFIRM' AND NEW.confirm_deadline IS NULL THEN
        NEW.confirm_deadline := now()
            + (biz_rule_int(NEW.tenant_id, 'RED_CONFIRM_HOURS', 'hours', 72)
               || ' hours')::interval;
    END IF;

    -- 仅在 UPDATE 分支引用 OLD；INSERT 时初始状态恒为 DRAFT
    IF TG_OP = 'UPDATE' THEN
        IF NEW.status = 'POSTED' AND OLD.status <> 'POSTED' THEN
            NEW.posted_at := COALESCE(NEW.posted_at, now());
            -- 跨期红冲不能写入已封账期间
            v_period := to_char(NEW.biz_date, 'YYYY-MM');
            IF EXISTS (
                SELECT 1 FROM period_close
                 WHERE tenant_id = NEW.tenant_id AND period = v_period AND status = 'CLOSED'
            ) THEN
                RAISE EXCEPTION 'PERIOD_CLOSED: 会计期间 % 已封账', v_period;
            END IF;
        END IF;
        IF NEW.status = 'CANCELLED' AND OLD.status <> 'CANCELLED' THEN
            NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 红字额度投影：在蓝字头上串行化累加（P0-4 的关键）
CREATE OR REPLACE FUNCTION fn_apply_red_delta(
    p_blue_id bigint, p_delta_reserved numeric, p_delta_posted numeric
) RETURNS void AS $$
DECLARE v_dummy bigint;
BEGIN
    IF p_delta_reserved = 0 AND p_delta_posted = 0 THEN RETURN; END IF;
    SELECT id INTO v_dummy FROM bill WHERE id = p_blue_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '蓝字账单 % 不存在', p_blue_id; END IF;
    UPDATE bill
       SET red_reserved_amount = red_reserved_amount + p_delta_reserved,
           red_posted_amount   = red_posted_amount   + p_delta_posted
     WHERE id = p_blue_id;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_bill_red_sync_insert() RETURNS trigger AS $$
DECLARE
    v_res  numeric(18,2);
    v_post numeric(18,2);
BEGIN
    v_res  := CASE WHEN NEW.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
                   THEN NEW.amount ELSE 0 END;
    v_post := CASE WHEN NEW.status = 'POSTED' THEN NEW.amount ELSE 0 END;
    PERFORM fn_apply_red_delta(NEW.original_bill_id, v_res, v_post);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_bill_red_sync_update() RETURNS trigger AS $$
DECLARE
    o_res numeric(18,2); n_res numeric(18,2);
    o_pst numeric(18,2); n_pst numeric(18,2);
BEGIN
    IF NEW.original_bill_id IS DISTINCT FROM OLD.original_bill_id THEN
        RAISE EXCEPTION '红字引用原单不可变更';
    END IF;
    o_res := CASE WHEN OLD.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
                  THEN OLD.amount ELSE 0 END;
    n_res := CASE WHEN NEW.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
                  THEN NEW.amount ELSE 0 END;
    o_pst := CASE WHEN OLD.status = 'POSTED' THEN OLD.amount ELSE 0 END;
    n_pst := CASE WHEN NEW.status = 'POSTED' THEN NEW.amount ELSE 0 END;
    PERFORM fn_apply_red_delta(NEW.original_bill_id, n_res - o_res, n_pst - o_pst);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_bill_state_log() RETURNS trigger AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO audit_event
            (tenant_id, entity_type, entity_id, action, from_status, to_status, payload)
        VALUES
            (NEW.tenant_id, 'BILL', NEW.id, 'STATUS_CHANGE',
             OLD.status::text, NEW.status::text,
             jsonb_build_object('entry_type', NEW.entry_type::text,
                                'amount', NEW.amount));
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- 提交时统一校验：头行汇总、税额累计、行级红冲累计
CREATE OR REPLACE FUNCTION fn_bill_deferred_check() RETURNS trigger AS $$
DECLARE
    v_status d_bill_status;
    v_amount numeric(18,2);
    v_tax    numeric(18,2);
    v_sum_a  numeric(18,2);
    v_sum_t  numeric(18,2);
BEGIN
    SELECT status, amount, tax_amount INTO v_status, v_amount, v_tax
      FROM bill WHERE id = NEW.id;
    IF NOT FOUND THEN RETURN NULL; END IF;

    IF v_status IN ('CONFIRMED','POSTED') THEN
        SELECT COALESCE(SUM(amount),0), COALESCE(SUM(tax_amount),0)
          INTO v_sum_a, v_sum_t FROM bill_line WHERE bill_id = NEW.id;
        IF v_sum_a <> v_amount OR v_sum_t <> v_tax THEN
            RAISE EXCEPTION 'HEAD_LINE_MISMATCH: 账单 % 头金额 % / 明细汇总 % 不一致',
                NEW.id, v_amount, v_sum_a;
        END IF;
    END IF;

    IF NEW.entry_type = 'RED' AND NEW.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED') THEN
        IF EXISTS (
            SELECT 1 FROM bill r
            JOIN bill b ON b.id = r.original_bill_id
           WHERE r.original_bill_id = NEW.original_bill_id
             AND r.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
           GROUP BY b.tax_amount HAVING SUM(r.tax_amount) > b.tax_amount
        ) THEN
            RAISE EXCEPTION '红字税额累计超过蓝字税额';
        END IF;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- bill_line：跨租户/引用校验 + 提交时行级累计
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_line_before() RETURNS trigger AS $$
DECLARE
    v_tenant    bigint;
    v_entry     d_entry_type;
    v_status    d_bill_status;
    v_orig_bill bigint;
    v_l_tenant  bigint;
    v_l_bill    bigint;
    v_b_entry   d_entry_type;
BEGIN
    SELECT tenant_id, entry_type, status, original_bill_id
      INTO v_tenant, v_entry, v_status, v_orig_bill
      FROM bill WHERE id = NEW.bill_id;
    IF NOT FOUND THEN RAISE EXCEPTION '明细所属账单 % 不存在', NEW.bill_id; END IF;
    IF v_tenant <> NEW.tenant_id THEN
        RAISE EXCEPTION 'CROSS_TENANT: 明细与账单头租户不一致';
    END IF;
    IF TG_OP = 'UPDATE' AND v_status = 'POSTED' THEN
        RAISE EXCEPTION 'POSTED_IMMUTABLE: 已过账单明细不可修改';
    END IF;

    IF v_entry = 'RED' THEN
        IF NEW.original_line_id IS NULL THEN
            RAISE EXCEPTION '红字明细必须引用蓝字明细 original_line_id';
        END IF;
        SELECT l.tenant_id, l.bill_id, b.entry_type
          INTO v_l_tenant, v_l_bill, v_b_entry
          FROM bill_line l JOIN bill b ON b.id = l.bill_id
         WHERE l.id = NEW.original_line_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION '引用的蓝字明细 % 不存在', NEW.original_line_id;
        END IF;
        IF v_l_tenant <> NEW.tenant_id THEN
            RAISE EXCEPTION 'CROSS_TENANT: 红字明细引用了其他租户的蓝字明细';
        END IF;
        IF v_l_bill <> v_orig_bill OR v_b_entry <> 'BLUE' THEN
            RAISE EXCEPTION '红字明细必须引用本红字原单下的蓝字明细';
        END IF;
    ELSE
        IF NEW.original_line_id IS NOT NULL THEN
            RAISE EXCEPTION '蓝字明细不得引用 original_line_id';
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_line_before_delete() RETURNS trigger AS $$
DECLARE v_status d_bill_status;
BEGIN
    SELECT status INTO v_status FROM bill WHERE id = OLD.bill_id;
    IF v_status = 'POSTED' THEN
        RAISE EXCEPTION 'POSTED_IMMUTABLE: 已过账单明细不可删除';
    END IF;
    RETURN OLD;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_line_deferred_check() RETURNS trigger AS $$
DECLARE
    v_bill_id bigint;
    v_status  d_bill_status;
    v_amount  numeric(18,2);
    v_tax     numeric(18,2);
    v_sum_a   numeric(18,2);
    v_sum_t   numeric(18,2);
BEGIN
    IF TG_OP = 'DELETE' THEN v_bill_id := OLD.bill_id; ELSE v_bill_id := NEW.bill_id; END IF;

    SELECT status, amount, tax_amount INTO v_status, v_amount, v_tax
      FROM bill WHERE id = v_bill_id;
    IF NOT FOUND THEN RETURN NULL; END IF;

    IF v_status IN ('CONFIRMED','POSTED') THEN
        SELECT COALESCE(SUM(amount),0), COALESCE(SUM(tax_amount),0)
          INTO v_sum_a, v_sum_t FROM bill_line WHERE bill_id = v_bill_id;
        IF v_sum_a <> v_amount OR v_sum_t <> v_tax THEN
            RAISE EXCEPTION 'HEAD_LINE_MISMATCH: 账单 % 明细汇总不等于账单头', v_bill_id;
        END IF;
    END IF;

    -- 行级红冲累计（跨所有未终结红字单）
    IF EXISTS (
        SELECT 1
          FROM (SELECT DISTINCT rl.original_line_id AS bl_id
                  FROM bill_line rl
                 WHERE rl.bill_id = v_bill_id AND rl.original_line_id IS NOT NULL) x
          JOIN bill_line bl ON bl.id = x.bl_id
          CROSS JOIN LATERAL (
                SELECT COALESCE(SUM(rl2.amount),0) AS red_total
                  FROM bill_line rl2
                  JOIN bill rb2 ON rb2.id = rl2.bill_id
                 WHERE rl2.original_line_id = x.bl_id
                   AND rb2.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
          ) t
         WHERE t.red_total > bl.amount
    ) THEN
        RAISE EXCEPTION '行级红冲累计超过蓝字明细金额';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- 核销分配：唯一写入 bill.settled_amount 的入口
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_wa_after() RETURNS trigger AS $$
DECLARE
    v_sign     numeric(18,2);
    v_entry    d_entry_type;
    v_status   d_bill_status;
    v_cur_bill d_currency;
    v_cur_rec  d_currency;
    v_dummy    bigint;
BEGIN
    SELECT entry_type, status, currency INTO v_entry, v_status, v_cur_bill
      FROM bill WHERE id = NEW.bill_id;
    IF NOT FOUND THEN RAISE EXCEPTION '核销目标账单 % 不存在', NEW.bill_id; END IF;
    IF v_entry <> 'BLUE' THEN
        RAISE EXCEPTION '核销目标只能是蓝字账单';
    END IF;
    IF v_status <> 'POSTED' THEN
        RAISE EXCEPTION '核销目标账单必须已 POSTED';
    END IF;
    SELECT currency INTO v_cur_rec FROM writeoff_record WHERE id = NEW.writeoff_record_id;
    IF v_cur_rec <> v_cur_bill THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: 核销单 % 与目标账单币种不一致', NEW.writeoff_record_id;
    END IF;

    v_sign := CASE WHEN NEW.direction = 'APPLY' THEN 1 ELSE -1 END;
    SELECT id INTO v_dummy FROM bill WHERE id = NEW.bill_id FOR UPDATE;
    UPDATE bill
       SET settled_amount = settled_amount + v_sign * NEW.allocated_amount
     WHERE id = NEW.bill_id;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_fact_immutable() RETURNS trigger AS $$
BEGIN
    RAISE EXCEPTION 'APPEND_ONLY: 账务事实行禁止 UPDATE/DELETE，请追加冲正记录';
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_wo_deferred_check() RETURNS trigger AS $$
DECLARE
    v_src  d_writeoff_source;
    v_amt  numeric(18,2);
    v_sum  numeric(18,2);
    v_dir  d_alloc_direction;
BEGIN
    SELECT source_type, amount INTO v_src, v_amt FROM writeoff_record WHERE id = NEW.id;
    v_dir := CASE WHEN v_src = 'REVERSAL' THEN 'REVERSAL'::d_alloc_direction
                  ELSE 'APPLY'::d_alloc_direction END;
    SELECT COALESCE(SUM(allocated_amount),0) INTO v_sum
      FROM writeoff_allocation
     WHERE writeoff_record_id = NEW.id AND direction = v_dir;
    IF v_sum <> v_amt THEN
        RAISE EXCEPTION 'OFFSET_SUM_MISMATCH: 核销单 % 金额 % 与分配汇总 % 不一致',
            NEW.id, v_amt, v_sum;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_wo_before() RETURNS trigger AS $$
DECLARE v_period varchar(7);
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'POSTED' THEN
            RAISE EXCEPTION '核销事实单初始状态必须为 POSTED';
        END IF;
    ELSE
        IF NEW.status IS DISTINCT FROM OLD.status
           AND NOT EXISTS (
                SELECT 1 FROM state_transition
                 WHERE entity_type = 'WRITEOFF_RECORD'
                   AND from_status = OLD.status::text AND to_status = NEW.status::text
           ) THEN
            RAISE EXCEPTION 'ILLEGAL_TRANSITION: WRITEOFF_RECORD % -> %', OLD.status, NEW.status;
        END IF;
    END IF;
    v_period := to_char(NEW.biz_date, 'YYYY-MM');
    IF EXISTS (SELECT 1 FROM period_close
                WHERE tenant_id = NEW.tenant_id AND period = v_period AND status = 'CLOSED') THEN
        RAISE EXCEPTION 'PERIOD_CLOSED: 会计期间 % 已封账', v_period;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- 充抵单：状态机、来源校验、分配汇总
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_offset_before() RETURNS trigger AS $$
DECLARE
    v_cur    d_currency;
    v_party  bigint;
    v_status varchar(16);
    v_period varchar(7);
BEGIN
    -- 撤销（REVERSED）只回冲余额，不要求来源账户仍处于 ACTIVE
    IF TG_OP = 'INSERT' OR NEW.status IN ('DRAFT','PENDING_APPROVAL','POSTED') THEN
        SELECT currency, party_id, status INTO v_cur, v_party, v_status
          FROM source_account WHERE id = NEW.source_account_id AND tenant_id = NEW.tenant_id;
        IF NOT FOUND THEN RAISE EXCEPTION '来源账户 % 不存在', NEW.source_account_id; END IF;
        IF v_cur <> NEW.currency THEN
            RAISE EXCEPTION 'CURRENCY_MISMATCH: 充抵单与来源账户币种不一致';
        END IF;
        IF v_party <> NEW.party_id THEN
            RAISE EXCEPTION 'PARTY_MISMATCH: 来源账户与充抵单主体不一致';
        END IF;
        IF v_status <> 'ACTIVE' THEN
            RAISE EXCEPTION '来源账户不可用（%）', v_status;
        END IF;
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'DRAFT' THEN
            RAISE EXCEPTION '充抵单初始状态必须为 DRAFT';
        END IF;
    ELSE
        IF NEW.status IS DISTINCT FROM OLD.status
           AND NOT EXISTS (
                SELECT 1 FROM state_transition
                 WHERE entity_type = 'OFFSET_REQUEST'
                   AND from_status = OLD.status::text AND to_status = NEW.status::text
           ) THEN
            RAISE EXCEPTION 'ILLEGAL_TRANSITION: OFFSET_REQUEST % -> %', OLD.status, NEW.status;
        END IF;
    END IF;

    IF NEW.status = 'PENDING_APPROVAL' AND NEW.approved_at IS NULL THEN
        NEW.approved_at := now();
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.status = 'POSTED' AND OLD.status <> 'POSTED' THEN
            NEW.posted_at := COALESCE(NEW.posted_at, now());
            v_period := to_char(NEW.biz_date, 'YYYY-MM');
            IF EXISTS (SELECT 1 FROM period_close
                        WHERE tenant_id = NEW.tenant_id AND period = v_period AND status = 'CLOSED') THEN
                RAISE EXCEPTION 'PERIOD_CLOSED: 会计期间 % 已封账', v_period;
            END IF;
        END IF;
        IF NEW.status = 'CANCELLED' AND OLD.status <> 'CANCELLED' THEN
            NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_offset_state_log() RETURNS trigger AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO audit_event
            (tenant_id, entity_type, entity_id, action, from_status, to_status, payload)
        VALUES (NEW.tenant_id, 'OFFSET_REQUEST', NEW.id, 'STATUS_CHANGE',
                OLD.status::text, NEW.status::text,
                jsonb_build_object('amount', NEW.offset_amount));
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_offset_deferred_check() RETURNS trigger AS $$
DECLARE v_sum numeric(18,2);
BEGIN
    IF NEW.status = 'POSTED' THEN
        SELECT COALESCE(SUM(allocated_amount),0) INTO v_sum
          FROM offset_request_item WHERE offset_request_id = NEW.id;
        IF v_sum <> NEW.offset_amount THEN
            RAISE EXCEPTION 'OFFSET_SUM_MISMATCH: 充抵单 % 金额 % 与草稿分配汇总 % 不一致',
                NEW.id, NEW.offset_amount, v_sum;
        END IF;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_offset_item_guard() RETURNS trigger AS $$
DECLARE
    v_req_id bigint;
    v_status d_offset_status;
BEGIN
    IF TG_OP = 'DELETE' THEN v_req_id := OLD.offset_request_id;
    ELSE                    v_req_id := NEW.offset_request_id; END IF;
    SELECT status INTO v_status FROM offset_request WHERE id = v_req_id;
    IF v_status IN ('POSTED','REVERSED','CANCELLED') THEN
        RAISE EXCEPTION '已过账/终结的充抵单草稿分配行不可变更';
    END IF;
    IF TG_OP = 'INSERT' AND v_status <> 'DRAFT' THEN
        RAISE EXCEPTION '只能在 DRAFT 阶段新增充抵分配行';
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 收款单已核销额投影：同一收款单不可被反复核销
CREATE OR REPLACE FUNCTION fn_wo_receipt_sync() RETURNS trigger AS $$
DECLARE
    v_receipt bigint;
    v_delta   numeric(18,2);
BEGIN
    IF NEW.source_type = 'PAYMENT' THEN
        v_receipt := NEW.payment_receipt_id;
        v_delta   := NEW.amount;
    ELSIF NEW.source_type = 'REVERSAL' THEN
        SELECT wr.payment_receipt_id, -NEW.amount INTO v_receipt, v_delta
          FROM writeoff_record wr WHERE wr.id = NEW.reversal_of_id;
    ELSE
        RETURN NULL;
    END IF;
    IF v_receipt IS NOT NULL THEN
        UPDATE payment_receipt SET settled_amount = settled_amount + v_delta
         WHERE id = v_receipt;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- 触发器装配
-- ---------------------------------------------------------------------------
-- 币种精度守卫（Q5）：所有含 currency + amount 的业务表
CREATE TRIGGER trg_scale_bill
    BEFORE INSERT OR UPDATE ON bill FOR EACH ROW EXECUTE FUNCTION fn_money_scale_guard();
CREATE TRIGGER trg_scale_line
    BEFORE INSERT OR UPDATE ON bill_line FOR EACH ROW EXECUTE FUNCTION fn_money_scale_guard();
CREATE TRIGGER trg_scale_receipt
    BEFORE INSERT OR UPDATE ON payment_receipt FOR EACH ROW EXECUTE FUNCTION fn_money_scale_guard();
CREATE TRIGGER trg_scale_wo
    BEFORE INSERT OR UPDATE ON writeoff_record FOR EACH ROW EXECUTE FUNCTION fn_money_scale_guard();
CREATE TRIGGER trg_scale_offset
    BEFORE INSERT OR UPDATE ON offset_request FOR EACH ROW EXECUTE FUNCTION fn_money_scale_guard();

CREATE TRIGGER trg_bill_before
    BEFORE INSERT OR UPDATE ON bill FOR EACH ROW EXECUTE FUNCTION fn_bill_before();
CREATE TRIGGER trg_bill_no_delete
    BEFORE DELETE ON bill FOR EACH ROW EXECUTE FUNCTION fn_fact_immutable();
CREATE TRIGGER trg_bill_red_ins
    AFTER INSERT ON bill FOR EACH ROW
    WHEN (NEW.entry_type = 'RED') EXECUTE FUNCTION fn_bill_red_sync_insert();
CREATE TRIGGER trg_bill_red_upd
    AFTER UPDATE ON bill FOR EACH ROW
    WHEN (NEW.entry_type = 'RED' OR OLD.entry_type = 'RED')
    EXECUTE FUNCTION fn_bill_red_sync_update();
CREATE TRIGGER trg_bill_log
    AFTER UPDATE OF status ON bill FOR EACH ROW EXECUTE FUNCTION fn_bill_state_log();
CREATE CONSTRAINT TRIGGER ctg_bill_posted
    AFTER INSERT OR UPDATE ON bill DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_bill_deferred_check();

CREATE TRIGGER trg_line_before
    BEFORE INSERT OR UPDATE ON bill_line FOR EACH ROW EXECUTE FUNCTION fn_line_before();
CREATE TRIGGER trg_line_no_delete
    BEFORE DELETE ON bill_line FOR EACH ROW EXECUTE FUNCTION fn_line_before_delete();
CREATE CONSTRAINT TRIGGER ctg_line_check
    AFTER INSERT OR UPDATE OR DELETE ON bill_line DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_line_deferred_check();

CREATE TRIGGER trg_wa_after
    AFTER INSERT ON writeoff_allocation FOR EACH ROW EXECUTE FUNCTION fn_wa_after();
CREATE TRIGGER trg_wa_immutable
    BEFORE UPDATE OR DELETE ON writeoff_allocation
    FOR EACH ROW EXECUTE FUNCTION fn_fact_immutable();
CREATE TRIGGER trg_wo_before
    BEFORE INSERT OR UPDATE ON writeoff_record FOR EACH ROW EXECUTE FUNCTION fn_wo_before();
CREATE TRIGGER trg_wo_receipt
    AFTER INSERT ON writeoff_record FOR EACH ROW EXECUTE FUNCTION fn_wo_receipt_sync();
CREATE CONSTRAINT TRIGGER ctg_wo_sum
    AFTER INSERT ON writeoff_record DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_wo_deferred_check();

CREATE TRIGGER trg_offset_before
    BEFORE INSERT OR UPDATE ON offset_request FOR EACH ROW EXECUTE FUNCTION fn_offset_before();
CREATE TRIGGER trg_offset_log
    AFTER UPDATE OF status ON offset_request FOR EACH ROW EXECUTE FUNCTION fn_offset_state_log();
CREATE CONSTRAINT TRIGGER ctg_offset_sum
    AFTER INSERT OR UPDATE ON offset_request DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_offset_deferred_check();
CREATE TRIGGER trg_offset_item_guard
    BEFORE INSERT OR UPDATE OR DELETE ON offset_request_item
    FOR EACH ROW EXECUTE FUNCTION fn_offset_item_guard();

CREATE TRIGGER trg_acctx_immutable
    BEFORE UPDATE OR DELETE ON account_transaction
    FOR EACH ROW EXECUTE FUNCTION fn_fact_immutable();
CREATE TRIGGER trg_audit_immutable
    BEFORE UPDATE OR DELETE ON audit_event
    FOR EACH ROW EXECUTE FUNCTION fn_fact_immutable();

-- ---------------------------------------------------------------------------
-- 定时任务与对账
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION expire_red_bills() RETURNS integer AS $$
DECLARE v_count integer;
BEGIN
    UPDATE bill SET status = 'EXPIRED'
     WHERE status = 'PENDING_CONFIRM' AND confirm_deadline < now();
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

-- 总账视图：signed_amount 是逐行代数值，草稿/作废/过期行也有值。
-- 任何净额统计都必须走这个视图，避免把未过账红字算进账。
CREATE VIEW bill_ledger AS
SELECT id, tenant_id, bill_no, entry_type, direction, amount, signed_amount,
       currency, biz_date, posted_at, original_bill_id, root_bill_id, party_id
FROM bill WHERE status = 'POSTED';

-- 投影漂移自检：定时任务若查到任何行，说明事实与缓存不一致
CREATE VIEW bill_projection_check AS
SELECT b.id, b.tenant_id,
       b.settled_amount,
       COALESCE(w.s, 0) AS settled_expected,
       b.red_reserved_amount,
       COALESCE(r.res, 0) AS reserved_expected,
       b.red_posted_amount,
       COALESCE(r.pst, 0) AS posted_expected,
       b.settle_status,
       fn_calc_settle_status(b.amount, b.red_reserved_amount, b.settled_amount) AS status_expected
FROM bill b
LEFT JOIN LATERAL (
    SELECT SUM(CASE WHEN wa.direction = 'APPLY' THEN wa.allocated_amount
                    ELSE -wa.allocated_amount END) AS s
    FROM writeoff_allocation wa WHERE wa.bill_id = b.id AND wa.tenant_id = b.tenant_id
) w ON true
LEFT JOIN LATERAL (
    SELECT SUM(CASE WHEN r2.status IN ('DRAFT','PENDING_CONFIRM','CONFIRMED','POSTED')
                    THEN r2.amount ELSE 0 END) AS res,
           SUM(CASE WHEN r2.status = 'POSTED' THEN r2.amount ELSE 0 END) AS pst
    FROM bill r2 WHERE r2.original_bill_id = b.id AND r2.entry_type = 'RED'
) r ON true
WHERE b.entry_type = 'BLUE'
  AND (   b.settled_amount      IS DISTINCT FROM COALESCE(w.s, 0)
       OR b.red_reserved_amount IS DISTINCT FROM COALESCE(r.res, 0)
       OR b.red_posted_amount   IS DISTINCT FROM COALESCE(r.pst, 0)
       OR b.settle_status       IS DISTINCT FROM
          fn_calc_settle_status(b.amount, b.red_reserved_amount, b.settled_amount));
