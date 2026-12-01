-- ============================================================================
-- Test Suite: 18_period_aware_outstanding_reports.sql
-- Verifies FY-scoped Total Due / Outstanding in report('pnl') & report('outstanding'):
--   1. Selecting previous FY (2025-26) shows ONLY dues up to 2026-03-31 (excludes 2026-27).
--   2. Selecting current FY (2026-27) includes prior FY remaining opening dues + 2026-27 dues.
-- ============================================================================

BEGIN;
SELECT plan(6);

DO $$
DECLARE
  v_biz jsonb;
  v_owner_auth text := 'aaaa1111-bbbb-2222-cccc-3333dddd4444';
  v_cust_a uuid;
  v_cust_b uuid;
  v_inv_25 jsonb;
  v_inv_26 jsonb;
  v_pnl_25 jsonb;
  v_pnl_26 jsonb;
  v_due_25 jsonb;
  v_due_26 jsonb;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_owner_auth, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_biz := public.register_business('Cross FY Dues Biz', 'Owner Dues', '9876543991');

  INSERT INTO public.customers (name, mobile, type)
  VALUES ('Old FY Customer', '9876500101', 'REGULAR')
  RETURNING id INTO v_cust_a;

  INSERT INTO public.customers (name, mobile, type)
  VALUES ('Current FY Customer', '9876500102', 'REGULAR')
  RETURNING id INTO v_cust_b;

  -- 1. FY 2025-26 bill (2025-11-10): Total ₹5,000, Paid ₹2,000 -> Due ₹3,000 as of 2026-03-31
  v_inv_25 := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_a,
    'invoice_date', '2025-11-10',
    'due_date', '2025-11-20',
    'paid', jsonb_build_object('amount', 2000, 'mode', 'CASH'),
    'items', jsonb_build_array(
      jsonb_build_object('description', 'FY25 Work', 'quantity', 1, 'rate', 5000)
    )
  ));

  -- 2. Partial payment in FY 2026-27 (2026-06-15) against FY 2025-26 bill: ₹1,000
  --    Leaves ₹2,000 remaining from prior FY in 2026-27, while 2025-26 closing due remains ₹3,000!
  PERFORM public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_a,
    'receipt_date', '2026-06-15',
    'amount', 1000,
    'mode', 'CASH',
    'allocations', jsonb_build_array(
      jsonb_build_object('invoice_id', (v_inv_25->>'id')::uuid, 'amount', 1000)
    )
  ));

  -- 3. FY 2026-27 bill (2026-10-05): Total ₹6,000, Paid ₹1,000 -> Due ₹5,000
  v_inv_26 := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_b,
    'invoice_date', '2026-10-05',
    'due_date', '2026-10-15',
    'paid', jsonb_build_object('amount', 1000, 'mode', 'CASH'),
    'items', jsonb_build_array(
      jsonb_build_object('description', 'FY26 Work', 'quantity', 1, 'rate', 6000)
    )
  ));

  v_pnl_25 := public.report('pnl', jsonb_build_object('fy_label', '2025-26'));
  v_pnl_26 := public.report('pnl', jsonb_build_object('fy_label', '2026-27'));
  v_due_25 := public.report('outstanding', jsonb_build_object('fy_label', '2025-26'));
  v_due_26 := public.report('outstanding', jsonb_build_object('fy_label', '2026-27'));

  PERFORM is((v_pnl_25->>'total_outstanding')::numeric, 3000.00,
    '1. P&L FY 2025-26 shows ONLY FY 2025-26 due (₹3,000), excluding FY 2026-27 dues and future payments');

  PERFORM ok(
    (v_pnl_26->>'opening_outstanding')::numeric = 3000.00 AND
    (v_pnl_26->>'prior_remaining_outstanding')::numeric = 2000.00 AND
    (v_pnl_26->>'period_outstanding')::numeric = 5000.00 AND
    (v_pnl_26->>'total_outstanding')::numeric = 7000.00,
    '2. P&L FY 2026-27 includes prior remaining due (₹2,000) + current FY due (₹5,000) = ₹7,000 total'
  );

  PERFORM is((v_due_25->>'total_outstanding')::numeric, 3000.00,
    '3. Outstanding report FY 2025-26 shows ₹3,000 (as of 31 Mar 2026)');

  PERFORM ok(
    (v_due_26->>'total_outstanding')::numeric = 7000.00 AND
    (v_due_26->>'prior_remaining_outstanding')::numeric = 2000.00 AND
    (v_due_26->>'period_outstanding')::numeric = 5000.00,
    '4. Outstanding report FY 2026-27 totals ₹7,000 (₹2,000 prior opening + ₹5,000 current FY)'
  );

  PERFORM is((v_due_25->>'customer_count')::int, 1,
    '5. FY 2025-26 Outstanding lists only FY 2025-26 debtor');

  PERFORM is((v_due_26->>'customer_count')::int, 2,
    '6. FY 2026-27 Outstanding lists both carried-forward prior FY debtor and current FY debtor');
END $$;

SELECT * FROM finish();
ROLLBACK;
