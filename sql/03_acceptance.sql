-- ============================================================================
-- 验收断言：在 01_schema.sql + 02_guards.sql 之后执行
-- 运行：psql -v ON_ERROR_STOP=1 -f 03_acceptance.sql
-- 所有预期失败都用嵌套子事务捕获，不会污染基线数据
-- ============================================================================
\set ON_ERROR_STOP on

CREATE OR REPLACE FUNCTION t_expect_error(p_sql text, p_marker text)
RETURNS void AS $fn$
BEGIN
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN others THEN
        IF strpos(SQLERRM, p_marker) > 0 THEN RETURN; END IF;
        RAISE EXCEPTION 'TEST_FAIL 期望错误 [%]，实际 [%]', p_marker, SQLERRM;
    END;
    RAISE EXCEPTION 'TEST_FAIL 期望报错但语句成功: %', p_sql;
END;
$fn$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION t_assert(p_cond boolean, p_msg text)
RETURNS void AS $fn$
BEGIN
    IF p_cond IS NOT TRUE THEN RAISE EXCEPTION 'TEST_FAIL %', p_msg; END IF;
END;
$fn$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- 基线数据（显式 ID 便于断言）
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO party (id, tenant_id, name) VALUES (1, 1, '甲方'), (2, 2, '乙方');
INSERT INTO source_account (id, tenant_id, party_id, account_type, currency, available_amount)
VALUES (1, 1, 1, 'PREPAID', 'CNY', 200), (2, 2, 2, 'PREPAID', 'CNY', 100);
INSERT INTO payment_receipt (id, tenant_id, receipt_no, party_id, amount, currency, biz_date)
VALUES (5001, 1, 'P001', 1, 200, 'CNY', DATE '2026-12-06');

INSERT INTO bill (id, tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                  amount, tax_amount, currency, biz_date, party_id, created_by, status)
VALUES (1001, 1, 'B001', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
        100, 10, 'CNY', DATE '2026-12-06', 1, 1, 'DRAFT'),
       (1002, 1, 'B002', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
        50,   5, 'CNY', DATE '2026-12-06', 1, 1, 'DRAFT'),
       (1003, 1, 'B003', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
        100, 10, 'CNY', DATE '2026-12-06', 1, 1, 'DRAFT');
INSERT INTO bill_line (id, tenant_id, bill_id, line_no, amount, tax_amount)
VALUES (2001, 1, 1001, 1, 100, 10),
       (2002, 1, 1002, 1, 50,   5),
       (2003, 1, 1003, 1, 100, 10);
UPDATE bill SET status = 'CONFIRMED' WHERE id IN (1001, 1002, 1003);
UPDATE bill SET status = 'POSTED'    WHERE id IN (1001, 1002, 1003);
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT signed_amount FROM bill WHERE id = 1001) = 100,
                     '蓝字 signed_amount 应为 +100');
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1001) = 'UNSETTLED',
                     '新建蓝字应为 UNSETTLED');
    PERFORM t_assert(bill_open_amount(1, 1001) = 100, '初始可冲/可核销余额应为 100');
END $$;

-- ---------------------------------------------------------------------------
-- T1 / T2 / T3：基础约束
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, reason_type, status)
        VALUES (1, 'BAD1', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                -5, 0, 'CNY', DATE '2026-12-06', 1, 1001, 'RETURN', 'DRAFT')
    $q$, 'd_money');

    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by, status)
        VALUES (1, 'BAD2', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                5, 0, 'CNY', DATE '2026-12-06', 1, 'DRAFT')
    $q$, '红字引用的蓝字账单');

    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, status)
        VALUES (1, 'BAD3', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
                5, 0, 'CNY', DATE '2026-12-06', 1, 1001, 'DRAFT')
    $q$, 'ck_bill_blue_ref');
END $$;

-- ---------------------------------------------------------------------------
-- P0-2 / T17：红字方向强制反转，signed_amount 不出现双重取反
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO bill (id, tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                  amount, tax_amount, currency, biz_date, party_id, created_by,
                  original_bill_id, reason_type, status)
VALUES (1101, 1, 'R001', 'RED', 'RECEIVABLE', 'REVERSAL', 'IN',   -- 故意传错方向
        20, 2, 'CNY', DATE '2026-12-06', 1, 1, 1001, 'RETURN', 'DRAFT');
INSERT INTO bill_line (id, tenant_id, bill_id, line_no, original_line_id, amount, tax_amount)
VALUES (2101, 1, 1101, 1, 2001, 20, 2);
UPDATE bill SET status = 'CONFIRMED' WHERE id = 1101;
UPDATE bill SET status = 'POSTED'    WHERE id = 1101;
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT direction::text FROM bill WHERE id = 1101) = 'OUT',
                     '红字方向应被强制为 OUT');
    PERFORM t_assert((SELECT signed_amount FROM bill WHERE id = 1101) = -20,
                     '红字 signed_amount 应为 -20（禁止双重取反）');
    PERFORM t_assert((SELECT red_reserved_amount FROM bill WHERE id = 1001) = 20,
                     '蓝字应预留 20 红冲额度');
    PERFORM t_assert(bill_open_amount(1, 1001) = 80,
                     'P0-1：红冲后可核销余额必须为 80，而不是 100');
    PERFORM t_assert((SELECT SUM(signed_amount) FROM bill
                       WHERE id IN (1001, 1101) AND status = 'POSTED') = 80,
                     'T13：账务净额应为 80');
END $$;

-- ---------------------------------------------------------------------------
-- T14：红冲 20 + 充抵 80 后必须 SETTLED（旧口径会永远停在 PARTIAL）
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO offset_request (id, tenant_id, offset_no, source_account_id, party_id,
                            currency, offset_amount, biz_date, status, created_by)
VALUES (3001, 1, 'O001', 1, 1, 'CNY', 80, DATE '2026-12-06', 'DRAFT', 1);
INSERT INTO offset_request_item (tenant_id, offset_request_id, bill_id, allocated_amount)
VALUES (1, 3001, 1001, 80);
UPDATE offset_request SET status = 'PENDING_APPROVAL' WHERE id = 3001;
UPDATE offset_request SET status = 'POSTED'            WHERE id = 3001;
INSERT INTO writeoff_record (id, tenant_id, writeoff_no, source_type, offset_request_id,
                             amount, currency, biz_date, status, created_by)
VALUES (4001, 1, 'W001', 'OFFSET', 3001, 80, 'CNY', DATE '2026-12-06', 'POSTED', 1);
INSERT INTO writeoff_allocation (tenant_id, writeoff_record_id, bill_id,
                                 direction, allocated_amount, created_by)
VALUES (1, 4001, 1001, 'APPLY', 80, 1);
-- 来源账户扣减 + 追加式出账流水（服务层职责，此处显式模拟）
UPDATE source_account SET available_amount = available_amount - 80 WHERE id = 1;
INSERT INTO account_transaction (tenant_id, account_id, direction, amount,
                                 balance_after, ref_type, ref_id, created_by)
VALUES (1, 1, 'DEBIT', 80, 120, 'OFFSET', 3001, 1);
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT settled_amount FROM bill WHERE id = 1001) = 80,
                     'settled_amount 应为 80');
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1001) = 'SETTLED',
                     'T14：红冲 20 + 核销 80 后必须 SETTLED');
    PERFORM t_assert(bill_open_amount(1, 1001) = 0, '余额应归零');
    PERFORM t_assert((SELECT COUNT(*) FROM bill_projection_check) = 0,
                     '投影与事实不应漂移');
    PERFORM t_assert((SELECT COUNT(*) FROM offset_allocation
                       WHERE offset_request_id = 3001 AND status = 'ACTIVE') = 1,
                     '兼容视图 offset_allocation 应仍可读');
END $$;

-- T15：同一蓝字再核销 1 元必须被余额不变式挡住
DO $$
BEGIN
    PERFORM t_expect_error($q$
        INSERT INTO writeoff_record (id, tenant_id, writeoff_no, source_type,
                                     payment_receipt_id, amount, currency,
                                     biz_date, status, created_by)
        VALUES (4002, 1, 'W002', 'PAYMENT', 5001, 1, 'CNY',
                DATE '2026-12-06', 'POSTED', 1);
        INSERT INTO writeoff_allocation (tenant_id, writeoff_record_id, bill_id,
                                         direction, allocated_amount, created_by)
        VALUES (1, 4002, 1001, 'APPLY', 1, 1);
    $q$, 'ck_bill_open');
END $$;

-- ---------------------------------------------------------------------------
-- T16：已全额核销的账单不允许再红冲（须先撤销分配或走退款）
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO writeoff_record (id, tenant_id, writeoff_no, source_type, payment_receipt_id,
                             amount, currency, biz_date, status, created_by)
VALUES (4003, 1, 'W003', 'PAYMENT', 5001, 50, 'CNY', DATE '2026-12-06', 'POSTED', 1);
INSERT INTO writeoff_allocation (tenant_id, writeoff_record_id, bill_id,
                                 direction, allocated_amount, created_by)
VALUES (1, 4003, 1002, 'APPLY', 50, 1);
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1002) = 'SETTLED',
                     '1002 应已结清');
    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, reason_type, status)
        VALUES (1, 'R-BAD', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                20, 2, 'CNY', DATE '2026-12-06', 1, 1002, 'RETURN', 'DRAFT')
    $q$, 'ck_bill_open');
END $$;

-- ---------------------------------------------------------------------------
-- T18 / T6：PENDING_CONFIRM 也占用额度；过期后释放
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO bill (id, tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                  amount, tax_amount, currency, biz_date, created_by,
                  original_bill_id, reason_type, status)
VALUES (1102, 1, 'R002', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
        80, 8, 'CNY', DATE '2026-12-06', 1, 1003, 'RETURN', 'DRAFT');
INSERT INTO bill_line (id, tenant_id, bill_id, line_no, original_line_id, amount, tax_amount)
VALUES (2102, 1, 1102, 1, 2003, 80, 8);
UPDATE bill SET status = 'PENDING_CONFIRM' WHERE id = 1102;
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT red_reserved_amount FROM bill WHERE id = 1003) = 80,
                     'P0-4：待确认红字必须预留额度');
    PERFORM t_assert((SELECT confirm_deadline FROM bill WHERE id = 1102) IS NOT NULL,
                     'PENDING_CONFIRM 必须有确认截止时间');
    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, reason_type, status)
        VALUES (1, 'R-BAD2', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                80, 8, 'CNY', DATE '2026-12-06', 1, 1003, 'ALLOWANCE', 'DRAFT')
    $q$, 'ck_bill_open');
END $$;

UPDATE bill SET confirm_deadline = now() - interval '1 hour' WHERE id = 1102;
SELECT expire_red_bills() AS expired_count;
DO $$
BEGIN
    PERFORM t_assert((SELECT status::text FROM bill WHERE id = 1102) = 'EXPIRED',
                     '超时红字应自动 EXPIRED');
    PERFORM t_assert((SELECT red_reserved_amount FROM bill WHERE id = 1003) = 0,
                     '过期应释放预留额度');
    PERFORM t_assert(bill_open_amount(1, 1003) = 100, '释放后余额应恢复 100');
END $$;

-- ---------------------------------------------------------------------------
-- T19 / T20 / T21 / T22：幂等、租户隔离、引用链、只追加、状态机
-- ---------------------------------------------------------------------------
SELECT * FROM claim_idempotency(1, 'RED_CREATE', 'K1', repeat('a', 64), 1, '{}'::jsonb);
SELECT complete_idempotency(1, 'RED_CREATE', 'K1', 'BILL', 999);

DO $$
BEGIN
    -- T19 同键不同请求体
    PERFORM t_expect_error($q$
        SELECT * FROM claim_idempotency(1, 'RED_CREATE', 'K1', repeat('b', 64), 1, '{}'::jsonb)
    $q$, 'IDEMPOTENCY_CONFLICT');

    -- T20 跨租户引用 / 红字引用红字 / 币种不一致
    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, reason_type, status)
        VALUES (2, 'X1', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                10, 0, 'CNY', DATE '2026-12-06', 1, 1001, 'RETURN', 'DRAFT')
    $q$, 'CROSS_TENANT');

    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by,
                          original_bill_id, reason_type, status)
        VALUES (1, 'X2', 'RED', 'RECEIVABLE', 'REVERSAL', 'OUT',
                10, 0, 'CNY', DATE '2026-12-06', 1, 1101, 'RETURN', 'DRAFT')
    $q$, 'NESTED_RED');

    PERFORM t_expect_error($q$
        INSERT INTO writeoff_record (id, tenant_id, writeoff_no, source_type,
                                     payment_receipt_id, amount, currency,
                                     biz_date, status, created_by)
        VALUES (4004, 1, 'W004', 'PAYMENT', 5001, 1, 'USD',
                DATE '2026-12-06', 'POSTED', 1);
        INSERT INTO writeoff_allocation (tenant_id, writeoff_record_id, bill_id,
                                         direction, allocated_amount, created_by)
        VALUES (1, 4004, 1003, 'APPLY', 1, 1);
    $q$, 'CURRENCY_MISMATCH');

    -- T21 账务事实行不可变更
    PERFORM t_expect_error($q$
        UPDATE writeoff_allocation SET allocated_amount = 1 WHERE writeoff_record_id = 4001
    $q$, 'APPEND_ONLY');

    -- T22 已 POSTED 红字不可直接置 CANCELLED
    PERFORM t_expect_error($q$
        UPDATE bill SET status = 'CANCELLED' WHERE id = 1101
    $q$, 'ILLEGAL_TRANSITION');

    PERFORM t_expect_error($q$
        UPDATE bill SET amount = 999 WHERE id = 1001
    $q$, 'POSTED_IMMUTABLE');
END $$;

-- ---------------------------------------------------------------------------
-- T12：头行汇总不一致（延迟约束，显式置为 IMMEDIATE 触发）
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_expect_error($q$
        INSERT INTO bill (id, tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by, status)
        VALUES (1201, 1, 'BAD4', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
                100, 10, 'CNY', DATE '2026-12-06', 1, 'DRAFT');
        INSERT INTO bill_line (id, tenant_id, bill_id, line_no, amount, tax_amount)
        VALUES (2201, 1, 1201, 1, 50, 5);
        UPDATE bill SET status = 'CONFIRMED' WHERE id = 1201;
        SET CONSTRAINTS ALL IMMEDIATE;
    $q$, 'HEAD_LINE_MISMATCH');
END $$;

-- ---------------------------------------------------------------------------
-- T11：POSTED 充抵单撤销 —— 只追加冲正，不改写任何事实行
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO writeoff_record (id, tenant_id, writeoff_no, source_type, reversal_of_id,
                             amount, currency, biz_date, status, created_by)
VALUES (4005, 1, 'W005', 'REVERSAL', 4001, 80, 'CNY', DATE '2026-12-06', 'POSTED', 1);
INSERT INTO writeoff_allocation (tenant_id, writeoff_record_id, bill_id,
                                 direction, allocated_amount, created_by)
VALUES (1, 4005, 1001, 'REVERSAL', 80, 1);
UPDATE writeoff_record SET status = 'REVERSED' WHERE id = 4001;
UPDATE offset_request  SET status = 'REVERSED' WHERE id = 3001;
UPDATE source_account SET available_amount = available_amount + 80 WHERE id = 1;
INSERT INTO account_transaction (tenant_id, account_id, direction, amount,
                                 balance_after, ref_type, ref_id, created_by)
VALUES (1, 1, 'CREDIT', 80, 200, 'WRITEOFF_REVERSAL', 4005, 1);
COMMIT;

DO $$
BEGIN
    PERFORM t_assert((SELECT settled_amount FROM bill WHERE id = 1001) = 0,
                     'T11：撤销后 settled_amount 应回退为 0');
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1001) = 'UNSETTLED',
                     'T11：撤销后状态应重算');
    PERFORM t_assert(bill_open_amount(1, 1001) = 80, 'T11：余额应恢复为 80');
    PERFORM t_assert((SELECT COUNT(*) FROM writeoff_allocation WHERE writeoff_record_id = 4001) = 1,
                     'T11：原 APPLY 事实行不得被删除或修改');
    PERFORM t_assert((SELECT COUNT(*) FROM offset_allocation
                       WHERE offset_request_id = 3001 AND status = 'CANCELLED') = 1,
                     'T11：兼容视图应能看到冲正行');
    PERFORM t_assert((SELECT available_amount FROM source_account WHERE id = 1) = 200,
                     'T11：来源余额应回冲');
    PERFORM t_assert((SELECT COUNT(*) FROM account_transaction WHERE tenant_id = 1) = 2,
                     '资金流水只追加，共两条');
END $$;

-- ---------------------------------------------------------------------------
-- 全局对账
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_assert((SELECT COUNT(*) FROM bill_projection_check) = 0,
                     '最终对账：投影与事实必须一致');
    PERFORM t_assert((SELECT COUNT(*) FROM bill WHERE amount < settled_amount
                                                  + red_reserved_amount) = 0,
                     '最终对账：余额不变式不得被破坏');
    PERFORM t_assert((SELECT COUNT(*) FROM audit_event WHERE entity_type = 'BILL') >= 6,
                     '状态流转必须有审计日志');
    PERFORM t_assert((SELECT settled_amount FROM payment_receipt WHERE id = 5001) = 50,
                     '收款单已核销额应为 50');
    PERFORM t_assert((SELECT SUM(signed_amount) FROM bill_ledger WHERE tenant_id = 1) = 230,
                     '总账净额 = 100+50+100 蓝字 - 20 已过账红字 = 230（过期红字不计入）');
END $$;
