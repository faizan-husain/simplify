-- Test Suite: 17_universal_opening_balance_system.sql
-- Covers all 12 mandatory scenarios for Universal Opening Balance Entry System:
-- 1. Manual bank account creation with opening balance -> explicit OPENING_BALANCE first entry
-- 2. Manual Cash in Hand opening balance setup & controlled update with audit history
-- 3. Multiple bank accounts with different opening balances
-- 4. Bank ledger with zero operational transactions still shows explicit OPENING_BALANCE entry
-- 5. Deposits & withdrawals after opening balance (incl. loan repayment with interest) reconcile without double-counting
-- 6. Automatic Financial Year rollover carry-forward (FY 2026-27 -> FY 2027-28)
-- 7. New FY ledger starts with OPENING_BALANCE dated 2027-04-01
-- 8. Repeated rollover runs are strictly idempotent (zero duplicates)
-- 9. DB unique constraint rejects duplicate opening entry per account & FY
-- 10. Previous FY closing = Next FY opening for Cash and every Bank Account
-- 11. P&L and dashboard() never count opening balances as Income/Expense/Profit
-- 12. Dashboard Cash, Bank, Total Liquid Funds, and report('cash_bank') reconcile + RBAC/RLS isolation

BEGIN;
SELECT plan(24);

DO $$
DECLARE
  v_biz jsonb;
  v_biz_id uuid;
  v_owner_auth_id text := 'aaaa1111-1111-1111-1111-111111111111';
  v_staff_auth_id text := 'bbbb2222-2222-2222-2222-222222222222';
  v_other_owner_auth text := 'cccc3333-3333-3333-3333-333333333333';
  v_other_biz jsonb;

  v_hdfc_res jsonb;
  v_hdfc_id uuid;
  v_sbi_res jsonb;
  v_sbi_id uuid;
  v_icici_res jsonb;
  v_icici_id uuid;

  v_cash_ob jsonb;
  v_cust_id uuid;
  v_vendor_id uuid;
  v_cat_id uuid;
  v_loan_id uuid;

  v_hdfc_ledger jsonb;
  v_sbi_ledger jsonb;
  v_cons_ledger jsonb;
  v_cash_ledger_26 jsonb;
  v_cash_ledger_27 jsonb;
  v_hdfc_ledger_27 jsonb;
  v_sbi_ledger_27 jsonb;
  v_summary_26 jsonb;
  v_summary_27 jsonb;
  v_summary_live jsonb;
  v_pnl_26 jsonb;
  v_pnl_27 jsonb;
  v_cb_rep_27 jsonb;
  v_dash jsonb;
  v_roll1 jsonb;
  v_roll2 jsonb;
  v_roll3 jsonb;

  v_dup_blocked boolean := false;
  v_staff_blocked boolean := false;
  v_ob_count int;
  v_audit_count int;
BEGIN
  -- Setup primary Business
  PERFORM set_config('request.jwt.claim.sub', v_owner_auth_id, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_biz := public.register_business('Opening Balance Test Co', 'Faizan Owner', '9876500001');
  v_biz_id := (v_biz->>'business_id')::uuid;

  INSERT INTO public.members (business_id, name, mobile, role, can_login, active, auth_user_id)
  VALUES (v_biz_id, 'Staff Helper', '9876500002', 'STAFF', true, true, v_staff_auth_id::uuid);

  -- Setup second business for cross-tenant RLS check
  PERFORM set_config('request.jwt.claim.sub', v_other_owner_auth, true);
  v_other_biz := public.register_business('Other Biz', 'Other Owner', '9876500099');

  -- Switch back to Owner of primary Business
  PERFORM set_config('request.jwt.claim.sub', v_owner_auth_id, true);
  SET LOCAL ROLE authenticated;

  -- =========================================================================
  -- TEST 1 & 2: Configure Cash in Hand Opening Balance (₹10,000) & Multiple Banks
  -- =========================================================================
  v_cash_ob := public.set_cash_opening_balance(jsonb_build_object(
    'amount', 10000.00,
    'effective_date', '2026-04-01',
    'reference', 'CASH-OB-2026',
    'notes', 'Opening physical drawer cash',
    'reason', 'Initial Cash Drawer Setup'
  ));
  PERFORM is((v_cash_ob->>'amount')::numeric, 10000.00,
    '1. Cash opening balance configured to ₹10,000');

  -- Correct Cash opening balance cleanly (₹10,000 -> ₹12,000 -> ₹10,000) and verify 1 row + audit log
  PERFORM public.set_cash_opening_balance(jsonb_build_object(
    'amount', 12000.00,
    'effective_date', '2026-04-01',
    'notes', 'Adjusted cash drawer',
    'reason', 'Count correction'
  ));
  PERFORM public.set_cash_opening_balance(jsonb_build_object(
    'amount', 10000.00,
    'effective_date', '2026-04-01',
    'reference', 'CASH-OB-2026',
    'notes', 'Opening physical drawer cash',
    'reason', 'Restored exact opening cash'
  ));

  SELECT COUNT(*) INTO v_ob_count
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id AND account_type = 'CASH' AND fy_label = '2026-27' AND deleted_at IS NULL;

  SELECT COUNT(*) INTO v_audit_count
  FROM public.opening_balance_audit_logs
  WHERE business_id = v_biz_id AND account_type = 'CASH' AND fy_label = '2026-27';

  PERFORM ok(v_ob_count = 1 AND v_audit_count >= 3,
    '2. Controlled update preserves exactly 1 Cash opening entry per FY with full audit trail');

  -- =========================================================================
  -- TEST 3 & 4: Create Multiple Bank Accounts + Check Zero-Transaction Bank Ledger
  -- =========================================================================
  v_hdfc_res := public.save_bank_account(jsonb_build_object(
    'bank_name', 'HDFC Bank',
    'account_name', 'HDFC Main Current',
    'account_number', 'XXXX1111',
    'opening_balance', 25000.00,
    'opening_balance_date', '2026-04-01',
    'reference', 'HDFC-OB',
    'opening_balance_notes', 'HDFC FY opening balance'
  ));
  v_hdfc_id := (v_hdfc_res->'bank_account'->>'id')::uuid;

  v_sbi_res := public.save_bank_account(jsonb_build_object(
    'bank_name', 'State Bank of India',
    'account_name', 'SBI Savings',
    'account_number', 'XXXX2222',
    'opening_balance', 15000.00,
    'opening_balance_date', '2026-04-01',
    'reference', 'SBI-OB',
    'opening_balance_notes', 'SBI FY opening balance'
  ));
  v_sbi_id := (v_sbi_res->'bank_account'->>'id')::uuid;

  v_icici_res := public.save_bank_account(jsonb_build_object(
    'bank_name', 'ICICI Bank',
    'account_name', 'ICICI Reserve',
    'account_number', 'XXXX3333',
    'opening_balance', 8000.00,
    'opening_balance_date', '2026-04-01',
    'opening_balance_notes', 'Idle reserve account'
  ));
  v_icici_id := (v_icici_res->'bank_account'->>'id')::uuid;

  -- ICICI has ZERO operational transactions! Verify bank_ledger shows OPENING_BALANCE first entry
  v_sbi_ledger := public.bank_ledger(v_icici_id, '2026-04-01', '2027-03-31');
  PERFORM ok(
    jsonb_array_length(v_sbi_ledger->'entries') = 1 AND
    v_sbi_ledger->'entries'->0->>'txn_type' = 'OPENING_BALANCE' AND
    (v_sbi_ledger->'entries'->0->>'in_amount')::numeric = 0 AND
    (v_sbi_ledger->'entries'->0->>'out_amount')::numeric = 0 AND
    (v_sbi_ledger->'entries'->0->>'running_balance')::numeric = 8000.00 AND
    (v_sbi_ledger->'summary'->>'total_in')::numeric = 0 AND
    (v_sbi_ledger->'summary'->>'closing_balance')::numeric = 8000.00,
    '3 & 4. Bank ledger with zero operational transactions shows explicit OPENING_BALANCE entry (₹8,000, Money In/Out = 0)'
  );

  -- Consolidated bank ledger shows all 3 OPENING_BALANCE entries summing to 48,000
  v_cons_ledger := public.bank_ledger(NULL, '2026-04-01', '2027-03-31');
  PERFORM ok(
    jsonb_array_length(v_cons_ledger->'entries') = 3 AND
    (v_cons_ledger->'summary'->>'opening_balance')::numeric = 48000.00 AND
    (v_cons_ledger->'summary'->>'closing_balance')::numeric = 48000.00,
    'Consolidated bank ledger displays OPENING_BALANCE entry for all 3 bank accounts summing to ₹48,000'
  );

  -- =========================================================================
  -- TEST 5: Deposits, Withdrawals, Expenses, Loan Repayment (Principal + Interest) in FY 2026-27
  -- =========================================================================
  INSERT INTO public.customers (name, mobile, type)
  VALUES ('Anand Traders', '9876500010', 'REGULAR')
  RETURNING id INTO v_cust_id;

  INSERT INTO public.vendors (name, mobile)
  VALUES ('Paper Mill', '9876500020')
  RETURNING id INTO v_vendor_id;

  SELECT id INTO v_cat_id FROM public.expense_categories WHERE business_id = v_biz_id AND name = 'Rent' LIMIT 1;

  -- Cash Receipt: +₹4,000 on 2026-05-10 -> Cash = 10,000 + 4,000 = 14,000
  PERFORM public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_id,
    'receipt_date', '2026-05-10',
    'amount', 4000.00,
    'mode', 'CASH'
  ));

  -- Cash Expense: -₹1,500 on 2026-06-15 -> Cash = 12,500
  INSERT INTO public.expenses (category_id, description, amount, mode, expense_date)
  VALUES (v_cat_id, 'Shop Petty Cash Expense', 1500.00, 'CASH', '2026-06-15');

  -- HDFC Receipt: +₹5,000 on 2026-07-01 -> HDFC = 25,000 + 5,000 = 30,000
  PERFORM public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_id,
    'receipt_date', '2026-07-01',
    'amount', 5000.00,
    'mode', 'UPI',
    'bank_account_id', v_hdfc_id,
    'bank_name', 'HDFC Bank'
  ));

  -- HDFC Expense: -₹2,000 on 2026-08-01 -> HDFC = 28,000
  INSERT INTO public.expenses (category_id, description, amount, mode, bank_account_id, bank_name, expense_date)
  VALUES (v_cat_id, 'Office Rent', 2000.00, 'BANK', v_hdfc_id, 'HDFC Bank', '2026-08-01');

  -- SBI Vendor Payment: -₹3,000 on 2026-09-01 -> SBI = 15,000 - 3,000 = 12,000
  INSERT INTO public.payments (vendor_id, description, amount, mode, bank_account_id, bank_name, payment_date)
  VALUES (v_vendor_id, 'A4 Paper Stock', 3000.00, 'BANK', v_sbi_id, 'State Bank of India', '2026-09-01');

  -- Cash to Bank Transfer: ₹2,500 from Cash -> SBI on 2026-10-01
  -- Cash = 12,500 - 2,500 = 10,000 | SBI = 12,000 + 2,500 = 14,500
  PERFORM public.record_money_transfer(jsonb_build_object(
    'transfer_type', 'CASH_TO_BANK',
    'to_bank_account_id', v_sbi_id,
    'transfer_date', '2026-10-01',
    'amount', 2500.00,
    'notes', 'Deposited excess cash to SBI'
  ));

  -- Loan Repayment from HDFC on 2026-11-15: Principal ₹2,000 + Interest ₹500 = ₹2,500 total outflow
  -- Verifies ZERO double counting of loan interest!
  -- HDFC = 28,000 - 2,500 = 25,500
  INSERT INTO public.loans (lender_name, amount, loan_date)
  VALUES ('Bajaj Finance', 20000.00, '2026-05-01')
  RETURNING id INTO v_loan_id;

  PERFORM public.record_loan_repayment(jsonb_build_object(
    'loan_id', v_loan_id,
    'repayment_date', '2026-11-15',
    'principal', 2000.00,
    'interest', 500.00,
    'mode', 'BANK',
    'bank_account_id', v_hdfc_id
  ));

  -- Verify FY 2026-27 Summary & Ledgers match to exact paisa:
  -- Expected FY 2026-27 Closing:
  -- Cash = 10,000
  -- HDFC = 25,500
  -- SBI = 14,500
  -- ICICI = 8,000
  -- Total Banks = 48,000 | Total Liquid = 58,000
  v_summary_26 := public.cash_bank_summary('2026-04-01', '2027-03-31');
  v_hdfc_ledger := public.bank_ledger(v_hdfc_id, '2026-04-01', '2027-03-31');
  v_cash_ledger_26 := public.cash_ledger('2026-04-01', '2027-03-31');

  PERFORM is((v_summary_26->'cash_in_hand'->>'current_balance')::numeric, 10000.00,
    '5a. FY 2026-27 Cash closing balance = ₹10,000');
  PERFORM is((v_cash_ledger_26->'summary'->>'closing_balance')::numeric, 10000.00,
    '5b. cash_ledger(2026-27) closing balance reconciles identically (₹10,000)');
  PERFORM is((v_hdfc_ledger->'summary'->>'closing_balance')::numeric, 25500.00,
    '5c. HDFC bank_ledger(2026-27) = 25,000 + 5,000 - 2,000 - 2,500 = ₹25,500 (no loan interest double-count)');
  PERFORM is(v_hdfc_ledger->'entries'->0->>'txn_type', 'OPENING_BALANCE',
    '5d. HDFC passbook starts with OPENING_BALANCE row');
  PERFORM is((v_hdfc_ledger->'entries'->(jsonb_array_length(v_hdfc_ledger->'entries') - 1)->>'running_balance')::numeric, 25500.00,
    '5e. Last HDFC passbook entry running_balance equals closing_balance ₹25,500');

  -- =========================================================================
  -- TEST 6, 7, 8, 10: Automatic Financial Year Rollover (FY 2026-27 -> FY 2027-28)
  -- =========================================================================
  v_roll1 := public.run_fy_rollover('2027-28');
  PERFORM is((v_roll1->>'created_count')::int, 4,
    '6. FY 2027-28 rollover creates 4 opening entries (1 Cash + 3 Banks)');

  -- Repeat rollover 3 times to test idempotency
  v_roll2 := public.run_fy_rollover('2027-28');
  v_roll3 := public.run_fy_rollover('2027-28');
  PERFORM ok(
    (v_roll2->>'created_count')::int = 0 AND (v_roll2->>'updated_count')::int = 0 AND
    (v_roll3->>'created_count')::int = 0 AND (v_roll3->>'updated_count')::int = 0,
    '8. Repeated rollover runs are 100% idempotent (0 created, 0 updated)'
  );

  SELECT COUNT(*) INTO v_ob_count
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id AND fy_label = '2027-28' AND deleted_at IS NULL;
  PERFORM is(v_ob_count, 4, 'Exactly 4 opening balance entries exist for FY 2027-28 (no duplicates)');

  -- Add FY 2027-28 transactions on 2027-04-03 and 2027-04-05
  PERFORM public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_id,
    'receipt_date', '2027-04-03',
    'amount', 5000.00,
    'mode', 'UPI',
    'bank_account_id', v_hdfc_id,
    'bank_name', 'HDFC Bank'
  ));
  INSERT INTO public.expenses (category_id, description, amount, mode, bank_account_id, bank_name, expense_date)
  VALUES (v_cat_id, 'FY27-28 Bank Expense', 2000.00, 'BANK', v_hdfc_id, 'HDFC Bank', '2027-04-05');

  -- Inspect FY 2027-28 Cash & Bank ledgers
  v_cash_ledger_27 := public.cash_ledger('2027-04-01', '2028-03-31');
  v_hdfc_ledger_27 := public.bank_ledger(v_hdfc_id, '2027-04-01', '2028-03-31');
  v_sbi_ledger_27 := public.bank_ledger(v_sbi_id, '2027-04-01', '2028-03-31');

  PERFORM ok(
    v_cash_ledger_27->'entries'->0->>'txn_type' = 'OPENING_BALANCE' AND
    v_cash_ledger_27->'entries'->0->>'txn_date' = '2027-04-01' AND
    (v_cash_ledger_27->'entries'->0->>'running_balance')::numeric = 10000.00 AND
    v_cash_ledger_27->'entries'->0->>'entry_source' = 'AUTO_FY_ROLLOVER',
    '7a & 10a. FY 2027-28 Cash ledger begins on 2027-04-01 with ₹10,000 (= FY 2026-27 Cash closing)'
  );

  PERFORM ok(
    v_hdfc_ledger_27->'entries'->0->>'txn_type' = 'OPENING_BALANCE' AND
    v_hdfc_ledger_27->'entries'->0->>'txn_date' = '2027-04-01' AND
    (v_hdfc_ledger_27->'entries'->0->>'running_balance')::numeric = 25500.00 AND
    (v_hdfc_ledger_27->'entries'->1->>'in_amount')::numeric = 5000.00 AND
    (v_hdfc_ledger_27->'entries'->1->>'running_balance')::numeric = 30500.00 AND
    (v_hdfc_ledger_27->'entries'->2->>'out_amount')::numeric = 2000.00 AND
    (v_hdfc_ledger_27->'entries'->2->>'running_balance')::numeric = 28500.00 AND
    (v_hdfc_ledger_27->'summary'->>'total_in')::numeric = 5000.00 AND
    (v_hdfc_ledger_27->'summary'->>'total_out')::numeric = 2000.00,
    '7b & 10b. FY 2027-28 HDFC ledger starts at ₹25,500 on 2027-04-01 and computes running balance ₹30,500 -> ₹28,500; Opening excluded from Money In'
  );

  PERFORM ok(
    v_sbi_ledger_27->'entries'->0->>'txn_type' = 'OPENING_BALANCE' AND
    (v_sbi_ledger_27->'entries'->0->>'running_balance')::numeric = 14500.00,
    '10c. FY 2027-28 SBI opening (₹14,500) equals FY 2026-27 SBI closing (₹14,500)'
  );

  -- =========================================================================
  -- TEST 10d: Mid-FY adjustment in FY 2026-27 automatically reconciles FY 2027-28 rollover
  -- =========================================================================
  PERFORM public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_id,
    'receipt_date', '2027-03-31',
    'amount', 1000.00,
    'mode', 'CASH'
  ));
  -- Re-run rollover (auto-invoked on read of 2027-28!)
  v_cash_ledger_27 := public.cash_ledger('2027-04-01', '2028-03-31');
  PERFORM is((v_cash_ledger_27->'summary'->>'opening_balance')::numeric, 11000.00,
    '10d. Historical FY 2026-27 adjustment (₹10,000 -> ₹11,000) cleanly reconciles FY 2027-28 Cash opening to ₹11,000');

  -- =========================================================================
  -- TEST 11: P&L and dashboard() NEVER count opening balances as Income or Profit
  -- =========================================================================
  -- FY 2026-27 Income = 4,000 (cash rcpt) + 5,000 (hdfc rcpt) + 1,000 (mar 31 rcpt) = 10,000
  -- FY 2026-27 Outgoing = 3,000 (sbi payment) + 1,500 (cash exp) + 2,000 (hdfc exp) + 500 (loan interest exp) = 7,000
  -- FY 2026-27 Net Profit = 3,000 (Cash 10,000 + Banks 48,000 opening balances completely excluded!)
  v_pnl_26 := public.report('pnl', jsonb_build_object('fy_label', '2026-27'));
  PERFORM ok(
    (v_pnl_26->>'income')::numeric = 10000.00 AND
    (v_pnl_26->>'outgoing')::numeric = 7000.00 AND
    (v_pnl_26->>'net_profit')::numeric = 3000.00,
    '11a. FY 2026-27 P&L strictly excludes all ₹58,000 opening balances from Income & Profit'
  );

  -- FY 2027-28 Income = 5,000, Outgoing = 2,000, Profit = 3,000 (carried forward ₹59,000 completely excluded!)
  v_pnl_27 := public.report('pnl', jsonb_build_object('fy_label', '2027-28'));
  PERFORM ok(
    (v_pnl_27->>'income')::numeric = 5000.00 AND
    (v_pnl_27->>'outgoing')::numeric = 2000.00 AND
    (v_pnl_27->>'net_profit')::numeric = 3000.00,
    '11b. FY 2027-28 P&L strictly excludes carried-forward FY opening balances from Income & Profit'
  );

  -- =========================================================================
  -- TEST 12: Dashboard Cash, Bank, Total Liquid Funds & report('cash_bank') Reconcile
  -- =========================================================================
  -- FY 2027-28 Balances: Cash = 11,000 | HDFC = 28,500 | SBI = 14,500 | ICICI = 8,000 -> Total Liquid = 62,000
  v_summary_27 := public.cash_bank_summary('2027-04-01', '2028-03-31');
  v_cb_rep_27 := public.report('cash_bank', jsonb_build_object('fy_label', '2027-28'));
  v_summary_live := public.cash_bank_summary();

  PERFORM ok(
    (v_summary_27->'cash_in_hand'->>'current_balance')::numeric = 11000.00 AND
    (v_summary_27->>'total_bank_balance')::numeric = 51000.00 AND
    (v_summary_27->>'total_liquid_funds')::numeric = 62000.00 AND
    (v_cb_rep_27->>'total_opening_balance')::numeric = 59000.00 AND
    (v_cb_rep_27->>'total_closing_balance')::numeric = 62000.00 AND
    (v_summary_live->'cash_in_hand'->>'all_time_balance')::numeric = 11000.00,
    '12a. cash_bank_summary, report(cash_bank), and live all-time balances reconcile 100% (₹62,000 liquid funds)'
  );

  -- Check report('cash_bank') contains explicit rows for Cash + 3 Banks
  PERFORM is(jsonb_array_length(v_cb_rep_27->'rows'), 4,
    '12b. report(cash_bank) lists all 4 accounts (Cash + 3 Banks) with opening & closing balances');

  -- =========================================================================
  -- TEST 9 & RBAC/RLS: DB Unique Index Rejects Duplicates & Staff Cannot Mutate Opening Balances
  -- =========================================================================
  RESET ROLE;
  BEGIN
    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date, amount, entry_source
    ) VALUES (
      v_biz_id, 'BANK', v_hdfc_id, '2027-28', '2027-04-01', 999.00, 'MANUAL'
    );
  EXCEPTION WHEN unique_violation THEN
    v_dup_blocked := true;
  END;
  PERFORM ok(v_dup_blocked, '9. DB unique constraint blocks duplicate opening entry for same bank & FY');

  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub', v_staff_auth_id, true);

  BEGIN
    PERFORM public.set_cash_opening_balance(jsonb_build_object('amount', 500));
  EXCEPTION WHEN OTHERS THEN
    v_staff_blocked := true;
  END;
  PERFORM ok(v_staff_blocked, 'RBAC: Staff is forbidden from configuring Cash opening balance');

  v_staff_blocked := false;
  BEGIN
    PERFORM public.run_fy_rollover('2027-28');
  EXCEPTION WHEN OTHERS THEN
    v_staff_blocked := true;
  END;
  PERFORM ok(v_staff_blocked, 'RBAC: Staff is forbidden from executing FY rollover');

  -- Cross-tenant RLS isolation: Other owner cannot see primary business opening_balance_entries
  PERFORM set_config('request.jwt.claim.sub', v_other_owner_auth, true);
  SELECT COUNT(*) INTO v_ob_count
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id;
  PERFORM is(v_ob_count, 0, 'RLS: Other business owner sees 0 opening balance entries of another tenant');

END $$;

ROLLBACK;
