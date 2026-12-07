-- ============================================================================
-- 05_ledger_acceptance.sql  会计凭证层 + 主流范式验收
-- 加载顺序：01 -> 02 -> 03 -> 04 -> 05
-- 复用 03 定义的 t_assert() / t_expect_error()
-- ============================================================================
\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------------
-- 1. 上线补账：把 03 遗留的已过账业务单据补成会计凭证
-- ---------------------------------------------------------------------------
SELECT gl_backfill_all(1) AS backfilled_objects;

DO $$
BEGIN
    PERFORM t_assert((SELECT COUNT(*) FROM gl_voucher WHERE tenant_id = 1) >= 7,
                     '补账应生成至少 7 张凭证（4 账单 + 3 核销单）');
    PERFORM t_assert(NOT EXISTS (
        SELECT 1 FROM gl_voucher v
         WHERE (SELECT COALESCE(SUM(CASE WHEN side = 'DEBIT' THEN amount
                                       ELSE -amount END), 0)
                  FROM gl_entry WHERE voucher_id = v.id) <> 0
    ), '每张凭证必须借贷平衡');
    PERFORM t_assert((SELECT SUM(debit_total) FROM gl_trial_balance WHERE tenant_id = 1)
                   = (SELECT SUM(credit_total) FROM gl_trial_balance WHERE tenant_id = 1),
                     '试算平衡：全部科目借方合计 = 贷方合计');
    PERFORM t_assert((SELECT difference FROM gl_subledger_check WHERE tenant_id = 1) = 0,
                     '主流对账：应收统驭科目余额 = 子账未清项合计');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry
                       WHERE amount_minor <> money_to_minor(amount, currency)) = 0,
                     '最小货币单位换算必须无损');

    -- 红字不是负数，而是「借贷对调的反向凭证」
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry e
                        JOIN gl_voucher v ON v.id = e.voucher_id
                       WHERE v.voucher_type = 'CREDIT_NOTE'
                         AND e.side = 'CREDIT' AND e.account_code = '1122'
                         AND e.amount = 20) = 1,
                     '红字凭证应以贷应收 20 表达冲减，而不是负数金额');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry WHERE amount < 0) = 0,
                     '所有分录金额恒正');

    -- Q4 价外税三字段
    PERFORM t_assert((SELECT net_amount FROM bill WHERE id = 1001) = 90,
                     '1001：不含税金额 = 100 - 10 = 90');
    PERFORM t_assert((SELECT gross_amount FROM bill_tax_breakdown WHERE id = 1001) = 100,
                     '价税合计应等于 bill.amount');
    PERFORM t_assert((SELECT effective_tax_rate FROM bill_tax_breakdown WHERE id = 1001)
                     = 11.1111,
                     '有效税率按不含税金额计算');
END $$;

-- ---------------------------------------------------------------------------
-- 2. 借贷不平被数据库延迟约束拒绝
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_expect_error($q$
        INSERT INTO gl_voucher
            (tenant_id, voucher_no, voucher_type, source_entity, source_id,
             rule_key, biz_date, period, currency, status, created_by)
        VALUES (1, 'VJ-BAD', 'JOURNAL', 'MANUAL', 9000, 'BLUE_RECEIVABLE',
                DATE '2026-12-06', '2026-12', 'CNY', 'POSTED', 1);
        INSERT INTO gl_entry
            (tenant_id, voucher_id, line_no, side, account_code, amount,
             amount_minor, currency, bill_id)
        VALUES (1, (SELECT id FROM gl_voucher WHERE voucher_no = 'VJ-BAD'),
                1, 'DEBIT', '1122', 10, 1000, 'CNY', 1001);
        INSERT INTO gl_entry
            (tenant_id, voucher_id, line_no, side, account_code, amount,
             amount_minor, currency)
        VALUES (1, (SELECT id FROM gl_voucher WHERE voucher_no = 'VJ-BAD'),
                2, 'CREDIT', '1002', 9, 900, 'CNY');
        SET CONSTRAINTS ALL IMMEDIATE;
    $q$, 'GL_UNBALANCED');
END $$;

-- ---------------------------------------------------------------------------
-- 3. Q5 币种最小单位 / Q8 行级舍入与尾差
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_assert(money_to_minor(10, 'CNY'::d_currency) = 1000,
                     'CNY 两位小数：10 元 = 1000 分');
    PERFORM t_assert(money_to_minor(10, 'JPY'::d_currency) = 10,
                     'JPY 零小数：10 元 = 10');
    PERFORM t_assert(money_to_minor(1.234, 'KWD'::d_currency) = 1234,
                     'KWD 三位小数的换算');
    PERFORM t_assert(fn_round_lines(ARRAY[0.0645, 0.7265]::numeric[], 'CNY'::d_currency)
                     = ARRAY[0.06, 0.73]::numeric[],
                     'Stripe 口径：按行先舍入税额再汇总');
    PERFORM t_assert(fn_round_lines(ARRAY[0.333, 0.333, 0.333]::numeric[], 'CNY'::d_currency)
                     = ARRAY[0.33, 0.33, 0.34]::numeric[],
                     '尾差归最后一行，保证 Σ行 = 总额');
    PERFORM t_assert((SELECT sum(x) FROM unnest(
                        fn_round_lines(ARRAY[0.333,0.333,0.333]::numeric[],
                                       'CNY'::d_currency)) x) = 1.00,
                     '舍入后合计必须回到 1.00');

    -- JPY 不允许 0.01 元
    PERFORM t_expect_error($q$
        INSERT INTO bill (tenant_id, bill_no, entry_type, bill_type, biz_type, direction,
                          amount, tax_amount, currency, biz_date, created_by, status)
        VALUES (1, 'BAD-JPY', 'BLUE', 'RECEIVABLE', 'CONSUME', 'IN',
                100.50, 0, 'JPY', DATE '2026-12-06', 1, 'DRAFT')
    $q$, 'MONEY_SCALE');
END $$;

-- ---------------------------------------------------------------------------
-- 4. 期间封账：已结账期间不得再过账（含凭证层）
-- ---------------------------------------------------------------------------
INSERT INTO period_close (tenant_id, period, status) VALUES (1, '2026-11', 'CLOSED');

DO $$
BEGIN
    PERFORM t_expect_error($q$
        INSERT INTO gl_voucher
            (tenant_id, voucher_no, voucher_type, source_entity, source_id,
             rule_key, biz_date, period, currency, status, created_by)
        VALUES (1, 'VJ-CLOSED', 'JOURNAL', 'MANUAL', 9002, 'BLUE_RECEIVABLE',
                DATE '2026-11-15', '2026-11', 'CNY', 'POSTED', 1)
    $q$, 'PERIOD_CLOSED');
END $$;

-- ---------------------------------------------------------------------------
-- 5. Q2 主流程：FBRA 反清账 -> FB08 红冲 -> F-32 重新清账
--    已清账账单不允许静默红冲，也不自动回冲
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1002) = 'SETTLED',
                     '1002 基线：已被收款单全额清账');
    PERFORM t_expect_error($q$
        SELECT create_red_bill(1, 1002, 'RETURN', 20, 2, 'R-Q2-DIRECT',
                               false, DATE '2026-12-06', 1, NULL, NULL)
    $q$, 'RED_EXCEEDS_OPEN');
END $$;

SELECT reset_clearing(1, 4003, 1, DATE '2026-12-06',
                      'K-RESET-Q2', repeat('r', 64)) AS reset_writeoff_id;

DO $$
BEGIN
    PERFORM t_assert((SELECT settled_amount FROM bill WHERE id = 1002) = 0,
                     '反清账后已核销额回退为 0（事实行以 REVERSAL 追加）');
    PERFORM t_assert(bill_open_amount(1, 1002) = 50, '反清账后可用余额恢复 50');
    PERFORM t_assert((SELECT status::text FROM writeoff_record WHERE id = 4003) = 'REVERSED',
                     '原清账凭证状态置 REVERSED');
    PERFORM t_assert((SELECT settled_amount FROM payment_receipt WHERE id = 5001) = 0,
                     '收款单已核销额同步回冲');
    PERFORM t_assert((SELECT COUNT(*) FROM writeoff_allocation
                       WHERE writeoff_record_id = 4003) = 1,
                     '原清账分配事实行不被删除或修改');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_voucher
                       WHERE source_entity = 'WRITEOFF_RECORD'
                         AND voucher_type = 'REVERSAL') >= 1,
                     '反清账应生成反向清账凭证');
END $$;

SELECT create_red_bill(1, 1002, 'RETURN', 20, 2, 'R-Q2',
                       false, DATE '2026-12-06', 1,
                       'K-RED-Q2', repeat('x', 64)) AS q2_red_bill_id;

SELECT apply_payment_writeoff(1, 5001, 1002, 30, 'W-Q2-RECLEAR',
                              DATE '2026-12-06', 1,
                              'K-RECLEAR', repeat('y', 64)) AS reclear_writeoff_id;

DO $$
BEGIN
    PERFORM t_assert((SELECT settle_status::text FROM bill WHERE id = 1002) = 'SETTLED',
                     '重新清账 30 后应结清（50 - 红冲20 - 核销30 = 0）');
    PERFORM t_assert(bill_open_amount(1, 1002) = 0, '余额归零');
    PERFORM t_assert((SELECT settled_amount FROM payment_receipt WHERE id = 5001) = 30,
                     '收款单累计核销 30');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_voucher
                       WHERE source_entity = 'BILL' AND voucher_type = 'CREDIT_NOTE') = 2,
                     '红字应生成贷项凭证');
    PERFORM t_assert((SELECT difference FROM gl_subledger_check WHERE tenant_id = 1) = 0,
                     'Q2 全流程后子账仍等于总账');
END $$;

-- ---------------------------------------------------------------------------
-- 6. 主流冲销（SAP FB08）：反向凭证、原因必填、账史不可改
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO gl_voucher
    (tenant_id, voucher_no, voucher_type, source_entity, source_id,
     rule_key, biz_date, period, currency, status, created_by)
VALUES (1, 'VJ-TEST', 'JOURNAL', 'MANUAL', 9001, 'BLUE_RECEIVABLE',
        DATE '2026-12-06', '2026-12', 'CNY', 'POSTED', 1);
INSERT INTO gl_entry
    (tenant_id, voucher_id, line_no, side, account_code, amount,
     amount_minor, currency)
VALUES (1, (SELECT id FROM gl_voucher WHERE voucher_no = 'VJ-TEST'),
        1, 'DEBIT', '1002', 10, 1000, 'CNY'),
       (1, (SELECT id FROM gl_voucher WHERE voucher_no = 'VJ-TEST'),
        2, 'CREDIT', '2202', 10, 1000, 'CNY');
COMMIT;

SELECT gl_reverse_voucher(1, (SELECT id FROM gl_voucher WHERE voucher_no = 'VJ-TEST'),
                          '科目记错', DATE '2026-12-06', 1) AS reversal_voucher_id;

DO $$
DECLARE v_orig bigint; v_rev bigint;
BEGIN
    SELECT id INTO v_orig FROM gl_voucher WHERE voucher_no = 'VJ-TEST';
    SELECT id INTO v_rev  FROM gl_voucher WHERE voucher_no = 'VR-VJ-TEST';

    PERFORM t_assert((SELECT status::text FROM gl_voucher WHERE id = v_orig) = 'REVERSED',
                     '原凭证置 REVERSED，分录一行不动');
    PERFORM t_assert((SELECT reversal_of_id FROM gl_voucher WHERE id = v_rev) = v_orig,
                     '冲销凭证必须引用原凭证');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry WHERE voucher_id = v_orig) = 2,
                     '原凭证分录保持完整');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry e
                        WHERE e.voucher_id = v_rev AND e.side = 'CREDIT'
                          AND e.account_code = '1002' AND e.amount = 10) = 1,
                     '冲销凭证借贷对调');
    PERFORM t_assert((SELECT COALESCE(SUM(CASE WHEN side = 'DEBIT' THEN amount
                                             ELSE -amount END), 0)
                        FROM gl_entry WHERE voucher_id IN (v_orig, v_rev)) = 0,
                     '原凭证 + 冲销凭证净额为 0');
    PERFORM t_assert((SELECT difference FROM gl_subledger_check WHERE tenant_id = 1) = 0,
                     '冲销不影响子总账对账');

    PERFORM t_expect_error(
        format('UPDATE gl_voucher SET memo = %L WHERE id = %s', 'x', v_orig),
        'POSTED_IMMUTABLE');
    PERFORM t_expect_error(
        format('DELETE FROM gl_voucher WHERE id = %s', v_orig),
        'APPEND_ONLY');
    PERFORM t_expect_error(
        format('UPDATE gl_entry SET amount = 99 WHERE voucher_id = %s', v_orig),
        'APPEND_ONLY');
    PERFORM t_expect_error(
        format('SELECT gl_reverse_voucher(1, %s, %L, DATE %L, 1)',
               v_orig, '再次冲销', '2026-12-06'),
        'GL_ALREADY_REVERSED');
    PERFORM t_expect_error(
        format('SELECT gl_reverse_voucher(1, %s, %L, DATE %L, 1)',
               v_rev, '冲销链', '2026-12-06'),
        'GL_REVERSAL_CHAIN');
    PERFORM t_expect_error(
        format('SELECT gl_reverse_voucher(1, %s, %L, DATE %L, 1)',
               (SELECT id FROM gl_voucher WHERE voucher_no = 'VB-B001-BLUE'),
               '', '2026-12-06'),
        'GL_REASON_REQUIRED');
END $$;

-- ---------------------------------------------------------------------------
-- 7. Q6 确认期配置化 / 幂等 / Q7 服务端 API
-- ---------------------------------------------------------------------------
INSERT INTO biz_rule (tenant_id, rule_key, rule_value, description)
VALUES (1, 'RED_CONFIRM_HOURS', '{"hours": 24}', '租户级覆盖全局 72h');

SELECT create_red_bill(1, 1003, 'ALLOWANCE', 10, 1, 'R-CONFIG',
                       true, DATE '2026-12-06', 1,
                       'K-RED-CONFIG', repeat('c', 64)) AS config_red_id;

DO $$
DECLARE v_first bigint; v_second bigint;
BEGIN
    SELECT id INTO v_first FROM bill WHERE bill_no = 'R-CONFIG';
    PERFORM t_assert((SELECT status::text FROM bill WHERE id = v_first) = 'PENDING_CONFIRM',
                     '需对方确认的红字进入 PENDING_CONFIRM');
    PERFORM t_assert((SELECT confirm_deadline FROM bill WHERE id = v_first)
                       BETWEEN now() + interval '23 hours' AND now() + interval '25 hours',
                     '确认期应取租户级 24h 配置，而非硬编码 72h');
    PERFORM t_assert((SELECT red_reserved_amount FROM bill WHERE id = 1003) = 10,
                     '待确认红字在创建阶段即预留额度');

    v_second := create_red_bill(1, 1003, 'ALLOWANCE', 10, 1, 'R-CONFIG',
                                true, DATE '2026-12-06', 1,
                                'K-RED-CONFIG', repeat('c', 64));
    PERFORM t_assert(v_first = v_second, '同一幂等键重复提交应返回原记录');
    PERFORM t_assert((SELECT red_reserved_amount FROM bill WHERE id = 1003) = 10,
                     '幂等重提不得重复占用额度');

    PERFORM t_expect_error($q$
        SELECT create_red_bill(1, 1003, 'ALLOWANCE', 99, 9, 'R-CONFIG',
                               true, DATE '2026-12-06', 1,
                               'K-RED-CONFIG', repeat('d', 64))
    $q$, 'IDEMPOTENCY_CONFLICT');
END $$;

-- ---------------------------------------------------------------------------
-- 8. 权限模型：应用层不得直接写账，只能调用 posting API
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_expect_error($q$
        SET ROLE bill_app;
        INSERT INTO gl_voucher
            (tenant_id, voucher_no, voucher_type, source_entity, source_id,
             rule_key, biz_date, period, currency, status, created_by)
        VALUES (1, 'VJ-FORBIDDEN', 'JOURNAL', 'MANUAL', 9003, 'BLUE_RECEIVABLE',
                DATE '2026-12-06', '2026-12', 'CNY', 'POSTED', 1);
    $q$, 'permission denied');
END $$;

DO $$
DECLARE v_count int;
BEGIN
    EXECUTE 'SET ROLE bill_app';
    v_count := gl_backfill_all(1);
    EXECUTE 'RESET ROLE';
    PERFORM t_assert(v_count >= 7, '应用角色可以通过 SECURITY DEFINER 过账 API');
END $$;

-- ---------------------------------------------------------------------------
-- 9. 最终全局对账
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    PERFORM t_assert((SELECT COUNT(*) FROM bill_projection_check) = 0,
                     '投影与事实零漂移');
    PERFORM t_assert((SELECT SUM(debit_total) FROM gl_trial_balance WHERE tenant_id = 1)
                   = (SELECT SUM(credit_total) FROM gl_trial_balance WHERE tenant_id = 1),
                     '最终试算平衡');
    PERFORM t_assert((SELECT difference FROM gl_subledger_check WHERE tenant_id = 1) = 0,
                     '最终：应收总账 = 子账未清项');
    PERFORM t_assert((SELECT COUNT(*) FROM bill
                       WHERE amount < settled_amount + red_reserved_amount) = 0,
                     '最终：余额不变式未被破坏');
    PERFORM t_assert((SELECT COUNT(*) FROM gl_entry WHERE amount < 0) = 0,
                     '最终：无负金额分录');
END $$;

SELECT * FROM gl_subledger_check WHERE tenant_id = 1;
SELECT account_code, name, debit_total, credit_total, balance
  FROM gl_trial_balance WHERE tenant_id = 1 ORDER BY account_code;
SELECT voucher_type, COUNT(*) AS vouchers
  FROM gl_voucher WHERE tenant_id = 1 GROUP BY voucher_type ORDER BY voucher_type;
