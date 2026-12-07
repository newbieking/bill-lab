-- ============================================================================
-- 06_demo_seed.sql  前端学习工作台的演示库
-- 加载顺序：01_schema.sql -> 02_guards.sql -> 04_ledger.sql -> 06_demo_seed.sql
-- 说明：应用库刻意不加载 03/05 验收脚本（它们会插入固定 ID 的测试单据）。
--       验收仍在独立容器 bill-pg-check 中运行，互不干扰。
--
-- 本文件补齐两件主流系统必备、但教学模型此前只写在文档里的事：
--   1) 应用层的真实登录角色：能制单、能改业务单据状态，不能写账务事实与凭证；
--   2) 充抵 / 充值 / 重置等缺失的 SECURITY DEFINER 过账 API（对应 Q7）。
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. 应用角色：bill_clerk（真实 LOGIN 角色，浏览器经 API 以它连接数据库）
--    与 04_ledger.sql 的 bill_app（NOLOGIN 只读模板）不同，bill_clerk 代表
--    「制单员」：可以创建业务单据，但账务事实行、会计凭证一律只能通过
--    SECURITY DEFINER 过账函数写入。
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bill_clerk') THEN
        EXECUTE 'CREATE ROLE bill_clerk LOGIN PASSWORD ''billclerk''';
    END IF;
END $$;

GRANT USAGE ON SCHEMA public TO bill_clerk;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO bill_clerk;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO bill_clerk;

-- 制单权限：业务单据头/明细可变，账务事实不可变
GRANT INSERT, UPDATE ON
    party, source_account, payment_receipt,
    bill, bill_line,
    offset_request, offset_request_item,
    period_close, audit_event, idempotency_record
    TO bill_clerk;

-- 以下表刻意不授予 INSERT/UPDATE/DELETE：
--   writeoff_record / writeoff_allocation / account_transaction / gl_voucher / gl_entry
-- 只能由过账函数（SECURITY DEFINER）写入。

GRANT EXECUTE ON FUNCTION
    create_red_bill(bigint, bigint, d_reason_type, numeric, numeric, text,
                    boolean, date, bigint, text, text),
    reset_clearing(bigint, bigint, bigint, date, text, text),
    apply_payment_writeoff(bigint, bigint, bigint, numeric, text, date, bigint, text, text),
    gl_reverse_voucher(bigint, bigint, text, date, bigint),
    gl_post_from_bill(bigint, bigint),
    gl_post_from_writeoff(bigint, bigint),
    gl_backfill_all(bigint),
    expire_red_bills()
    TO bill_clerk;

-- ---------------------------------------------------------------------------
-- 2. 服务端过账 API（补充 04_ledger.sql 未覆盖的业务动作）
-- ---------------------------------------------------------------------------

-- 2.1 余额充值：账户余额是投影，资金事实落在只追加的 account_transaction
CREATE OR REPLACE FUNCTION topup_account(
    p_tenant bigint, p_account_id bigint, p_amount numeric,
    p_ref_no text, p_actor bigint
) RETURNS bigint AS $$
DECLARE
    a       record;
    v_new   bigint;
    v_bal   numeric(18,2);
BEGIN
    IF p_amount <= 0 THEN
        RAISE EXCEPTION 'TOPUP_AMOUNT_INVALID: 充值金额必须为正';
    END IF;
    SELECT * INTO a FROM source_account
     WHERE id = p_account_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '来源账户 % 不存在', p_account_id; END IF;
    IF a.status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'ACCOUNT_NOT_ACTIVE: 来源账户不可用';
    END IF;

    v_bal := a.available_amount + p_amount;
    UPDATE source_account SET available_amount = v_bal WHERE id = p_account_id;
    INSERT INTO account_transaction
        (tenant_id, account_id, direction, amount, balance_after,
         ref_type, ref_id, created_by)
    VALUES
        (p_tenant, p_account_id, 'CREDIT', p_amount, v_bal,
         'TOPUP', p_account_id, p_actor)
    RETURNING id INTO v_new;
    RETURN v_new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2.2 充抵过账：一张充抵单 = 业务单据 + 通用核销事实 + 账户出账流水 + 清账凭证
--     来源可用余额、目标未清项、分配汇总、借贷平衡在同一事务内一次性提交。
CREATE OR REPLACE FUNCTION post_offset_request(
    p_tenant bigint, p_account_id bigint, p_bill_id bigint, p_amount numeric,
    p_offset_no text, p_writeoff_no text, p_biz_date date, p_actor bigint,
    p_idem_key text DEFAULT NULL, p_hash text DEFAULT NULL
) RETURNS bigint AS $$
DECLARE
    a        record;
    b        record;
    v_hash   text;
    v_is_new boolean;
    v_exist  bigint;
    v_req    bigint;
    v_wo     bigint;
    v_bal    numeric(18,2);
BEGIN
    v_hash := COALESCE(p_hash, md5('OFFSET:' || p_offset_no));
    SELECT * INTO v_is_new, v_exist
      FROM claim_idempotency(p_tenant, 'OFFSET_POST', p_idem_key, v_hash,
                             p_actor, '{}'::jsonb);
    IF NOT v_is_new THEN RETURN v_exist; END IF;

    SELECT * INTO a FROM source_account
     WHERE id = p_account_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '来源账户 % 不存在', p_account_id; END IF;
    IF a.status <> 'ACTIVE' THEN
        RAISE EXCEPTION 'ACCOUNT_NOT_ACTIVE: 来源账户不可用';
    END IF;
    IF a.available_amount < p_amount THEN
        RAISE EXCEPTION 'OFFSET_EXCEEDS_BALANCE: 来源可用余额 % 不足 %',
            a.available_amount, p_amount;
    END IF;

    SELECT * INTO b FROM bill
     WHERE id = p_bill_id AND tenant_id = p_tenant FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '目标账单 % 不存在', p_bill_id; END IF;
    IF b.entry_type <> 'BLUE' OR b.status <> 'POSTED' THEN
        RAISE EXCEPTION 'OFFSET_TARGET_INVALID: 只能充抵已过账蓝字账单';
    END IF;
    IF b.currency <> a.currency THEN
        RAISE EXCEPTION 'CURRENCY_MISMATCH: 来源账户与目标账单币种不一致';
    END IF;
    IF b.party_id <> a.party_id THEN
        RAISE EXCEPTION 'PARTY_MISMATCH: 跨主体充抵必须走公司间往来与审批（Q3）';
    END IF;
    IF bill_open_amount(p_tenant, p_bill_id) < p_amount THEN
        RAISE EXCEPTION 'OFFSET_EXCEEDS_OPEN: 充抵额超过账单未清余额';
    END IF;

    -- 业务单据：DRAFT -> PENDING_APPROVAL -> POSTED（状态机由触发器守卫）
    INSERT INTO offset_request
        (tenant_id, offset_no, source_account_id, party_id, currency,
         offset_amount, biz_date, status, created_by)
    VALUES
        (p_tenant, p_offset_no, p_account_id, a.party_id, a.currency,
         p_amount, p_biz_date, 'DRAFT', p_actor)
    RETURNING id INTO v_req;
    INSERT INTO offset_request_item
        (tenant_id, offset_request_id, bill_id, allocated_amount)
    VALUES (p_tenant, v_req, p_bill_id, p_amount);
    UPDATE offset_request SET status = 'PENDING_APPROVAL' WHERE id = v_req;
    UPDATE offset_request SET status = 'POSTED'            WHERE id = v_req;

    -- 核销事实：充抵只是 source_type = 'OFFSET'（Q1 单一事实表）
    INSERT INTO writeoff_record
        (tenant_id, writeoff_no, source_type, offset_request_id, amount,
         currency, biz_date, status, created_by)
    VALUES
        (p_tenant, p_writeoff_no, 'OFFSET', v_req, p_amount,
         a.currency, p_biz_date, 'POSTED', p_actor)
    RETURNING id INTO v_wo;
    INSERT INTO writeoff_allocation
        (tenant_id, writeoff_record_id, bill_id, direction,
         allocated_amount, created_by)
    VALUES (p_tenant, v_wo, p_bill_id, 'APPLY', p_amount, p_actor);

    -- 来源余额扣减 + 只追加出账流水
    v_bal := a.available_amount - p_amount;
    UPDATE source_account SET available_amount = v_bal WHERE id = p_account_id;
    INSERT INTO account_transaction
        (tenant_id, account_id, direction, amount, balance_after,
         ref_type, ref_id, created_by)
    VALUES
        (p_tenant, p_account_id, 'DEBIT', p_amount, v_bal,
         'OFFSET', v_req, p_actor);

    -- 清账凭证（源额度与目标账单在同一事务里保持平衡）
    PERFORM gl_post_from_writeoff(p_tenant, v_wo);
    PERFORM complete_idempotency(p_tenant, 'OFFSET_POST', p_idem_key,
                                 'OFFSET_REQUEST', v_req);
    RETURN v_req;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2.3 期间封账 / 解封（教学用：解封是为了能继续跑后续剧本）
CREATE OR REPLACE FUNCTION demo_close_period(
    p_tenant bigint, p_period varchar(7), p_actor bigint
) RETURNS void AS $$
BEGIN
    INSERT INTO period_close (tenant_id, period, status, closed_by)
    VALUES (p_tenant, p_period, 'CLOSED', p_actor)
    ON CONFLICT (tenant_id, period) DO UPDATE
        SET status = 'CLOSED', closed_by = EXCLUDED.closed_by, closed_at = now();
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION demo_reopen_period(
    p_tenant bigint, p_period varchar(7)
) RETURNS void AS $$
BEGIN
    DELETE FROM period_close WHERE tenant_id = p_tenant AND period = p_period;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2.4 红字确认单超时：把截止时间拨到过去，再跑定时任务（72h 规则的配置化演示）
CREATE OR REPLACE FUNCTION demo_force_expire(
    p_tenant bigint, p_bill_id bigint
) RETURNS integer AS $$
BEGIN
    UPDATE bill SET confirm_deadline = now() - interval '1 hour'
     WHERE id = p_bill_id AND tenant_id = p_tenant
       AND status = 'PENDING_CONFIRM';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'NOT_PENDING_CONFIRM: 账单 % 不处于待确认状态', p_bill_id;
    END IF;
    RETURN expire_red_bills();
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2.5 违规实验：故意插入借贷不平的凭证，由 COMMIT 时的延迟约束拦下。
--     由 SECURITY DEFINER 写入，才能把「权限」与「业务约束」两类拒绝分开演示。
CREATE OR REPLACE FUNCTION demo_unbalanced_voucher(p_tenant bigint)
RETURNS void AS $$
DECLARE v_id bigint;
BEGIN
    INSERT INTO gl_voucher
        (tenant_id, voucher_no, voucher_type, source_entity, source_id,
         rule_key, biz_date, currency, status, memo, created_by)
    VALUES
        (p_tenant, 'VJ-UNBALANCED', 'JOURNAL', 'DEMO', 0,
         'BLUE_RECEIVABLE', CURRENT_DATE, 'CNY', 'POSTED',
         '故意借贷不平', 1)
    RETURNING id INTO v_id;
    INSERT INTO gl_entry
        (tenant_id, voucher_id, line_no, side, account_code,
         amount, amount_minor, currency, bill_id)
    VALUES
        (p_tenant, v_id, 1, 'DEBIT',  '1002', 10, 1000, 'CNY', NULL),
        (p_tenant, v_id, 2, 'CREDIT', '6001',  9,  900, 'CNY', NULL);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2.6 幂等冲突实验：同一 key 换请求体，第二次应返回 409 语义
CREATE OR REPLACE FUNCTION demo_idem_conflict(p_tenant bigint, p_key text)
RETURNS void AS $$
DECLARE d1 record; d2 record;
BEGIN
    SELECT * INTO d1 FROM claim_idempotency(p_tenant, 'DEMO', p_key,
                                            repeat('a', 64), 1, '{}'::jsonb);
    SELECT * INTO d2 FROM claim_idempotency(p_tenant, 'DEMO', p_key,
                                            repeat('b', 64), 1, '{}'::jsonb);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

GRANT EXECUTE ON FUNCTION
    topup_account(bigint, bigint, numeric, text, bigint),
    post_offset_request(bigint, bigint, bigint, numeric, text, text, date, bigint, text, text),
    demo_close_period(bigint, varchar, bigint),
    demo_reopen_period(bigint, varchar),
    demo_force_expire(bigint, bigint),
    demo_unbalanced_voucher(bigint),
    demo_idem_conflict(bigint, text)
    TO bill_clerk;

-- ---------------------------------------------------------------------------
-- 3. 演示数据重置：一键回到「新账期刚开始」的状态
--    主数据（币种、科目、过账规则、状态机、业务规则配置）保留不动。
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION demo_reset() RETURNS void AS $$
BEGIN
    TRUNCATE TABLE
        gl_entry, gl_voucher,
        writeoff_allocation, writeoff_record,
        offset_request_item, offset_request,
        account_transaction, payment_receipt, source_account,
        bill_line, bill, party,
        audit_event, idempotency_record, period_close
    RESTART IDENTITY CASCADE;

    INSERT INTO party (id, tenant_id, name)
    VALUES (100, 1, '杭州云启科技有限公司');

    INSERT INTO source_account
        (id, tenant_id, party_id, account_type, currency, available_amount)
    VALUES (100, 1, 100, 'PREPAID', 'CNY', 0);

    -- 显式 ID 之后把序列推到 1000，避免新单号与演示基线混淆
    PERFORM setval(pg_get_serial_sequence('party', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('source_account', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('account_transaction', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('payment_receipt', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('bill', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('bill_line', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('offset_request', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('offset_request_item', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('writeoff_record', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('writeoff_allocation', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('gl_voucher', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('gl_entry', 'id'), 1000, true);
    PERFORM setval(pg_get_serial_sequence('audit_event', 'id'), 1000, true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

GRANT EXECUTE ON FUNCTION demo_reset() TO bill_clerk;

SELECT demo_reset();
