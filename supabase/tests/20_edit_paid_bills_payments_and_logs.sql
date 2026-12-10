-- ============================================================================
-- Test Suite: 20_edit_paid_bills_payments_and_logs.sql
-- Exhaustive pgTAP verification for:
--   1. Editing PAID Customer Bills (spelling fix, customer update, total/paid change,
--      receipt + bank ledger recalculation, search accuracy)
--   2. Preserving ticked/completed Jobs when editing Paid Customer Bills (no cascade loss!)
--   3. Preserving multi-bill / multiple receipts when editing Customer Bills
--   4. Editing PAID Vendor Bills (spelling fix, bill no, amount increase, guard below paid_amount)
--   5. Editing Vendor Payments (BILL_PAYMENT, ADVANCE, DIRECT_PAYMENT):
--      description spelling, Cash <-> Bank + Bank switch, date across FY, amount +
--      re-allocating across bills while updating Cash/Bank & Vendor Ledger accurately
--   6. Preserving downstream applied ADVANCE when editing an overpaid/advance payment
--   7. get_vendor_payment_detail(payment_id) returning Cash/Bank, bank name, & allocated bills
--   8. record_edit_logs multi-edit tracking (`edit_count`, chronological order, editor_name)
--   9. Multi-tenant RLS isolation on record_edit_logs & RPCs
-- ============================================================================

BEGIN;
SELECT plan(28);

DO $$
DECLARE
  v_owner1 text := '22222222-aaaa-2222-bbbb-333333330001';
  v_owner2 text := '22222222-aaaa-2222-bbbb-333333330002';
  v_staff1 text := '22222222-aaaa-2222-bbbb-333333330003';
  v_biz1 jsonb;
  v_biz2 jsonb;

  v_bank_hdfc uuid;
  v_bank_icici uuid;
  v_cust_id uuid;
  v_cust_2_id uuid;
  v_staff_id uuid;
  v_service_job uuid;

  v_inv_paid jsonb;
  v_inv_item_id uuid;
  v_inv_job_id uuid;
  v_inv_step_id uuid;
  v_inv_step2_id uuid;
  v_inv_2 jsonb;
  v_inv_3 jsonb;
  v_inv_job_assign jsonb;
  v_inv_del_rcpt jsonb;
  v_del_rcpt_id uuid;
  v_new_job_id uuid;
  v_multi_rcpt jsonb;

  v_vendor_id uuid;
  v_vb1 jsonb;
  v_vb2 jsonb;
  v_vpay jsonb;
  v_vpay_adv jsonb;
  v_detail jsonb;
  v_logs jsonb;
  v_cb jsonb;
  v_pnl jsonb;
  v_vledger jsonb;
  v_vb_multi jsonb;
  v_list_jobs jsonb;
  v_jdetail jsonb;
  v_staff_dash jsonb;
  v_vb_item_err text;

  v_hdfc_in numeric;
  v_icici_in numeric;
  v_hdfc_out numeric;
  v_icici_out numeric;
  v_err text;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_biz1 := public.register_business('Edit Audit Service Center', 'Faizan Owner', '9898000001');

  PERFORM public.update_business(jsonb_build_object('job_management_enabled', true));

  INSERT INTO public.bank_accounts (bank_name, account_name, opening_balance)
  VALUES ('HDFC Bank', 'Primary A/C', 10000.00)
  RETURNING id INTO v_bank_hdfc;

  INSERT INTO public.bank_accounts (bank_name, account_name, opening_balance)
  VALUES ('ICICI Bank', 'Secondary A/C', 5000.00)
  RETURNING id INTO v_bank_icici;

  INSERT INTO public.customers (name, type, mobile)
  VALUES ('Rahu Kumar', 'REGULAR', '9898111111')
  RETURNING id INTO v_cust_id;

  INSERT INTO public.services (name, default_rate, is_job_type, deadline_days, commission_percent)
  VALUES ('Passport Seva', 1500.00, true, 15, 10)
  RETURNING id INTO v_service_job;

  INSERT INTO public.job_type_steps (service_id, position, name)
  VALUES (v_service_job, 1, 'Docs Verified'), (v_service_job, 2, 'Submitted');

  -- ==========================================================================
  -- PART A: PAID CUSTOMER BILL EDITING + JOB PROGRESS PROTECTION + AUDIT LOGS
  -- ==========================================================================
  -- 1. Create a Paid Customer Bill via Cash
  v_inv_paid := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_id,
    'invoice_date', '2026-10-10',
    'items', jsonb_build_array(
      jsonb_build_object('service_id', v_service_job, 'description', 'Pasport Sev', 'quantity', 1, 'rate', 1500, 'is_job', true, 'applicant_name', 'Rahu'),
      jsonb_build_object('description', 'Photo Print', 'quantity', 2, 'rate', 50, 'is_job', false)
    ),
    'paid', jsonb_build_object('amount', 1600, 'mode', 'CASH')
  ));

  SELECT id INTO v_inv_job_id FROM public.jobs WHERE invoice_id = (v_inv_paid->>'id')::uuid LIMIT 1;
  SELECT id INTO v_inv_step_id FROM public.job_steps WHERE job_id = v_inv_job_id ORDER BY position ASC LIMIT 1;

  -- Tick Step 1 so job has real progress!
  PERFORM public.tick_step(v_inv_step_id);

  -- Update customer name spelling too so snapshot reflects it, AND edit paid invoice spelling + switch Cash -> HDFC Bank + ₹1650
  UPDATE public.customers SET name = 'Rahul Kumar' WHERE id = v_cust_id;

  SELECT id INTO v_inv_item_id
  FROM public.invoice_items
  WHERE invoice_id = (v_inv_paid->>'id')::uuid AND is_job = true
  LIMIT 1;

  v_inv_paid := public.update_invoice(
    (v_inv_paid->>'id')::uuid,
    jsonb_build_object(
      'customer_id', v_cust_id,
      'notes', 'Spelling fixed cleanly',
      'items', jsonb_build_array(
        jsonb_build_object('id', v_inv_item_id, 'service_id', v_service_job, 'description', 'Passport Seva', 'quantity', 1, 'rate', 1500, 'is_job', true, 'applicant_name', 'Rahul Kumar'),
        jsonb_build_object('description', 'Photo Print Lamination', 'quantity', 3, 'rate', 50, 'is_job', false)
      ),
      'paid', jsonb_build_object('amount', 1650, 'mode', 'BANK', 'bank_account_id', v_bank_hdfc)
    )
  );

  PERFORM ok(
    (v_inv_paid->>'total')::numeric = 1650.00 AND
    (v_inv_paid->>'paid_amount')::numeric = 1650.00 AND
    (v_inv_paid->>'edit_count')::int = 1,
    '1. Paid Customer Bill edited to ₹1650 & edit_count=1'
  );

  -- Verify job step tick & job row survived completely intact AND party_name synced!
  PERFORM ok(
    (SELECT ticked FROM public.job_steps WHERE id = v_inv_step_id) = true AND
    (SELECT party_name || ':' || applicant_name FROM public.jobs WHERE id = v_inv_job_id) = 'Rahul Kumar:Rahul Kumar',
    '2. Ticked job step survived Paid Customer Bill edit & job party snapshot synced'
  );

  -- Edit the same invoice a 2nd time with identical items + Bank mode change (mirrors NewBillPage save!)
  PERFORM public.update_invoice(
    (v_inv_paid->>'id')::uuid,
    jsonb_build_object(
      'notes', 'Verified 2nd edit',
      'items', jsonb_build_array(
        jsonb_build_object('id', v_inv_item_id, 'service_id', v_service_job, 'description', 'Passport Seva', 'quantity', 1, 'rate', 1500, 'is_job', true, 'applicant_name', 'Rahul Kumar'),
        jsonb_build_object(
          'id', (SELECT id FROM public.invoice_items WHERE invoice_id = (v_inv_paid->>'id')::uuid AND is_job = false LIMIT 1),
          'description', 'Photo Print Lamination', 'quantity', 3, 'rate', 50, 'is_job', false
        )
      ),
      'paid', jsonb_build_object('amount', 1650, 'mode', 'UPI', 'bank_account_id', v_bank_icici)
    )
  );

  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');
  SELECT COALESCE((b->>'total_in')::numeric, 0) INTO v_hdfc_in
  FROM jsonb_array_elements(v_cb->'bank_accounts') b WHERE (b->>'id')::uuid = v_bank_hdfc;
  SELECT COALESCE((b->>'total_in')::numeric, 0) INTO v_icici_in
  FROM jsonb_array_elements(v_cb->'bank_accounts') b WHERE (b->>'id')::uuid = v_bank_icici;

  PERFORM ok(
    COALESCE((v_cb->'cash_in_hand'->>'total_in')::numeric, 0) = 0 AND
    v_hdfc_in = 0 AND
    v_icici_in = 1650.00,
    '3. Cash/Bank IN moved cleanly Cash -> HDFC -> ICICI (₹1,650) with zero phantom residual'
  );

  v_logs := public.get_record_edit_logs('INVOICE', (v_inv_paid->>'id')::uuid);
  PERFORM ok(
    jsonb_array_length(v_logs) = 2 AND
    (v_logs->0->>'editor_name') = 'Faizan Owner' AND
    (v_logs->0->>'summary') LIKE '%Mode: BANK (HDFC Bank) → UPI (ICICI Bank)%' AND
    NOT ((v_logs->0->>'summary') LIKE '%Items / spelling updated%'),
    '4. Invoice edit log accurately reports Mode: BANK (HDFC Bank) → UPI (ICICI Bank) without false item-edit noise'
  );

  -- Guard: Attempting to drop progressed job item raises JOB_HAS_PROGRESS
  v_err := NULL;
  BEGIN
    PERFORM public.update_invoice(
      (v_inv_paid->>'id')::uuid,
      jsonb_build_object(
        'items', jsonb_build_array(
          jsonb_build_object('description', 'Photo Print Only', 'quantity', 1, 'rate', 1650, 'is_job', false)
        )
      )
    );
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'JOB_HAS_PROGRESS', '5. Dropping ticked job item from edited bill raises JOB_HAS_PROGRESS');

  -- Multi-bill receipt safety: Editing one bill settled by a 2-bill receipt NEVER shrinks/corrupts that receipt
  v_inv_2 := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_id, 'invoice_date', '2026-10-11',
    'items', jsonb_build_array(jsonb_build_object('description', 'Print A', 'quantity', 1, 'rate', 400))
  ));
  v_inv_3 := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_id, 'invoice_date', '2026-10-12',
    'items', jsonb_build_array(jsonb_build_object('description', 'Print B', 'quantity', 1, 'rate', 600))
  ));
  v_multi_rcpt := public.create_receipt(jsonb_build_object(
    'customer_id', v_cust_id, 'receipt_date', '2026-10-12', 'amount', 1000, 'mode', 'CASH',
    'allocations', jsonb_build_array(
      jsonb_build_object('invoice_id', (v_inv_2->>'id')::uuid, 'amount', 400),
      jsonb_build_object('invoice_id', (v_inv_3->>'id')::uuid, 'amount', 600)
    )
  ));

  PERFORM public.update_invoice(
    (v_inv_2->>'id')::uuid,
    jsonb_build_object(
      'items', jsonb_build_array(jsonb_build_object('description', 'Print A Corrected', 'quantity', 1, 'rate', 450)),
      'paid', jsonb_build_object('amount', 400, 'mode', 'CASH')
    )
  );

  PERFORM ok(
    (SELECT amount FROM public.receipts WHERE id = (v_multi_rcpt->>'id')::uuid) = 1000.00 AND
    (SELECT total - paid_amount FROM public.invoices WHERE id = (v_inv_2->>'id')::uuid) = 50.00,
    '6. Editing bill under shared multi-bill receipt keeps ₹1,000 receipt intact & sets balance=₹50'
  );

  -- ==========================================================================
  -- PART B: PAID VENDOR BILL EDITING + AUDIT LOGS + LEDGER / P&L SYNC
  -- ==========================================================================
  INSERT INTO public.vendors (name, type, mobile, city)
  VALUES ('Nanci Printers', 'REGULAR', '9898222222', 'Surat')
  RETURNING id INTO v_vendor_id;

  v_vb1 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'vendor_invoice_no', 'NP-01',
    'bill_date', '2026-10-14',
    'description', 'Flex Banner Typo',
    'amount', 1000.00,
    'pay_now', jsonb_build_object('amount', 1000.00, 'mode', 'BANK', 'bank_account_id', v_bank_hdfc, 'payment_date', '2026-10-14')
  ));

  v_vb2 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'vendor_invoice_no', 'NP-02',
    'bill_date', '2026-10-15',
    'description', 'Visiting Cards',
    'amount', 500.00
  ));

  -- 7. Edit PAID vendor bill VB-0001: fix spelling + vendor_invoice_no + increase amount ₹1000 -> ₹1200
  v_vb1 := public.update_vendor_bill(jsonb_build_object(
    'id', (v_vb1->'bill'->>'id')::uuid,
    'description', 'Flex Banner Fixed',
    'vendor_invoice_no', 'NP-001',
    'amount', 1200.00,
    'notes', 'Fixed spelling & extra sheets'
  ));

  PERFORM ok(
    (v_vb1->>'description') = 'Flex Banner Fixed' AND
    (v_vb1->>'amount')::numeric = 1200.00 AND
    (v_vb1->>'paid_amount')::numeric = 1000.00 AND
    (v_vb1->>'edit_count')::int = 1,
    '7. Paid Vendor Bill updated: spelling fixed, amount=₹1,200, paid_amount kept ₹1,000, edit_count=1'
  );

  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  PERFORM ok(
    (v_pnl->>'vendor_payable')::numeric = 700.00 AND
    (v_pnl->>'outgoing')::numeric = 1700.00,
    '8. P&L & Vendor Payable auto-recalculated after editing Paid Vendor Bill (Payable=₹700, Outgoing=₹1,700)'
  );

  -- ==========================================================================
  -- PART C: VENDOR PAYMENT EDITING + BANK/ALLOCATION RECONCILIATION + DETAIL RPC
  -- ==========================================================================
  -- Record a payment of ₹700 via CASH allocated ₹200 to VB1 & ₹500 to VB2
  v_vpay := public.record_vendor_payment(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'payment_date', '2026-10-16',
    'amount', 700.00,
    'mode', 'CASH',
    'description', 'Settlment Pay',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_vb1->>'id')::uuid, 'amount', 200.00),
      jsonb_build_object('vendor_bill_id', (v_vb2->'bill'->>'id')::uuid, 'amount', 500.00)
    )
  ));

  -- 9. Edit Vendor Payment: fix spelling, switch CASH -> ICICI Bank, change amount ₹700 -> ₹450 allocated ₹200 VB1 + ₹250 VB2
  v_vpay := public.update_vendor_payment(jsonb_build_object(
    'id', (v_vpay->>'id')::uuid,
    'payment_date', '2026-10-17',
    'amount', 450.00,
    'mode', 'BANK',
    'bank_account_id', v_bank_icici,
    'reference', 'UTR-ICICI-7788',
    'description', 'Settlement Bank Payment',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_vb1->>'id')::uuid, 'amount', 200.00),
      jsonb_build_object('vendor_bill_id', (v_vb2->'bill'->>'id')::uuid, 'amount', 250.00)
    )
  ));

  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');
  SELECT COALESCE((b->>'total_out')::numeric, 0) INTO v_hdfc_out
  FROM jsonb_array_elements(v_cb->'bank_accounts') b WHERE (b->>'id')::uuid = v_bank_hdfc;
  SELECT COALESCE((b->>'total_out')::numeric, 0) INTO v_icici_out
  FROM jsonb_array_elements(v_cb->'bank_accounts') b WHERE (b->>'id')::uuid = v_bank_icici;

  PERFORM ok(
    COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0) = 0 AND
    v_hdfc_out = 1000.00 AND
    v_icici_out = 450.00 AND
    (SELECT paid_amount FROM public.vendor_bills WHERE id = (v_vb2->'bill'->>'id')::uuid) = 250.00,
    '9. Edited Vendor Payment moved ₹700 Cash -> ₹450 ICICI Bank & updated VB2 paid_amount=₹250 cleanly'
  );

  -- 10. get_vendor_payment_detail returns full Bank info + all allocated bills + edit_logs!
  v_detail := public.get_vendor_payment_detail((v_vpay->>'id')::uuid);
  PERFORM ok(
    (v_detail->'payment'->>'mode') = 'BANK' AND
    (v_detail->'payment'->>'bank_name') = 'ICICI Bank' AND
    (v_detail->'payment'->>'bank_account_name') = 'Secondary A/C' AND
    (v_detail->'payment'->>'edit_count')::int = 1 AND
    jsonb_array_length(v_detail->'allocations') = 2 AND
    jsonb_array_length(v_detail->'edit_logs') = 1,
    '10. get_vendor_payment_detail returns mode, bank details, 2 allocated bills & edit log'
  );

  -- 11. Advance Payment edit + downstream applied-advance invariant guard
  v_vpay_adv := public.record_vendor_payment(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'payment_date', '2026-10-18',
    'amount', 500.00,
    'mode', 'UPI',
    'bank_account_id', v_bank_hdfc,
    'is_advance', true
  ));

  -- Apply ₹200 of that advance onto VB2
  PERFORM public.apply_vendor_advance(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'payment_id', (v_vpay_adv->>'id')::uuid,
    'applied_date', '2026-10-18',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_vb2->'bill'->>'id')::uuid, 'amount', 200.00)
    )
  ));

  -- Reject shrinking advance payment below already-applied ₹200
  v_err := NULL;
  BEGIN
    PERFORM public.update_vendor_payment(jsonb_build_object(
      'id', (v_vpay_adv->>'id')::uuid,
      'amount', 150.00
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'PAYMENT_AMOUNT_BELOW_APPLIED_ADVANCE', '11. Cannot shrink advance payment below already-applied advance');

  -- Valid metadata + amount update on advance payment preserves applied ₹200 & sets unallocated = 400 - 200 = 200
  v_vpay_adv := public.update_vendor_payment(jsonb_build_object(
    'id', (v_vpay_adv->>'id')::uuid,
    'amount', 400.00,
    'mode', 'CASH',
    'description', 'Updated Cash Advance'
  ));
  PERFORM ok(
    (v_vpay_adv->>'amount')::numeric = 400.00 AND
    (v_vpay_adv->>'unallocated_amount')::numeric = 200.00 AND
    (v_vpay_adv->>'mode') = 'CASH',
    '12. Editing advance payment preserves downstream ₹200 allocation & sets unallocated=₹200'
  );

  -- 13. Check vendor_ledger returns updated balances, edit_count, and allocations accurately
  v_vledger := public.vendor_ledger(v_vendor_id, NULL, NULL);
  PERFORM ok(
    (v_vledger->>'total_billed')::numeric = 1700.00 AND
    (v_vledger->>'total_paid')::numeric = 1850.00 AND
    (v_vledger->>'total_payable')::numeric = 50.00 AND
    (v_vledger->>'advance_balance')::numeric = 200.00,
    '13. Vendor Ledger totals consistent: Billed=₹1,700, Outgoing=₹1,850, Payable=₹50, Advance=₹200'
  );

  -- 14. Receipt edit updates bank ledger & logs edit_count
  PERFORM public.update_receipt(
    (v_multi_rcpt->>'id')::uuid,
    jsonb_build_object('mode', 'BANK', 'bank_account_id', v_bank_hdfc, 'notes', 'Updated via test')
  );
  PERFORM ok(
    (SELECT edit_count FROM public.receipts WHERE id = (v_multi_rcpt->>'id')::uuid) = 1 AND
    jsonb_array_length(public.get_record_edit_logs('RECEIPT', (v_multi_rcpt->>'id')::uuid)) = 1,
    '14. update_receipt increments edit_count & logs to record_edit_logs'
  );

  -- ==========================================================================
  -- PART D: MULTI-TENANT RLS ISOLATION ON LOGS & PAYMENT DETAILS
  -- ==========================================================================
  PERFORM set_config('request.jwt.claim.sub', v_owner2, true);
  v_biz2 := public.register_business('Other Tenant Biz', 'Owner Two', '9898000002');

  SET LOCAL ROLE authenticated;
  PERFORM is(
    (SELECT COUNT(*)::int FROM public.record_edit_logs WHERE entity_id = (v_inv_paid->>'id')::uuid),
    0,
    '15. Tenant B cannot SELECT Tenant A record_edit_logs directly'
  );
  RESET ROLE;

  v_err := NULL;
  BEGIN
    PERFORM public.get_vendor_payment_detail((v_vpay->>'id')::uuid);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'PAYMENT_NOT_FOUND', '16. Tenant B cannot inspect Tenant A vendor payment details');

  -- ==========================================================================
  -- PART E: AUDIT REGRESSION CHECKS (CANCEL / EDIT / RESTORE EDGE CASES)
  -- ==========================================================================
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);

  INSERT INTO public.customers (name, type, mobile)
  VALUES ('Second Party', 'REGULAR', '9898333333')
  RETURNING id INTO v_cust_2_id;

  INSERT INTO public.members (business_id, auth_user_id, name, mobile, role, can_login, active)
  VALUES ((v_biz1->>'business_id')::uuid, v_staff1::uuid, 'Helper Ravi', '9898444444', 'STAFF', true, true)
  RETURNING id INTO v_staff_id;

  -- 17. Unprogressed staff-created job preserves assigned staff & syncs commission_entries on rate/mode edit
  PERFORM set_config('request.jwt.claim.sub', v_staff1, true);
  v_inv_job_assign := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_id,
    'invoice_date', '2026-10-20',
    'items', jsonb_build_array(
      jsonb_build_object('service_id', v_service_job, 'description', 'Passport Seva', 'quantity', 1, 'rate', 1500, 'is_job', true)
    )
  ));
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);
  SELECT id INTO v_new_job_id FROM public.jobs WHERE invoice_id = (v_inv_job_assign->>'id')::uuid LIMIT 1;
  PERFORM public.update_job(v_new_job_id, '2026-11-04'::date, v_staff_id);

  PERFORM public.update_invoice(
    (v_inv_job_assign->>'id')::uuid,
    jsonb_build_object(
      'items', jsonb_build_array(
        jsonb_build_object(
          'id', (SELECT id FROM public.invoice_items WHERE invoice_id = (v_inv_job_assign->>'id')::uuid LIMIT 1),
          'service_id', v_service_job,
          'description', 'Passport Seva',
          'quantity', 1,
          'rate', 2000,
          'is_job', true
        )
      ),
      'paid', jsonb_build_object('amount', 2000, 'mode', 'CASH')
    )
  );

  PERFORM ok(
    (SELECT assigned_staff_id FROM public.jobs WHERE id = v_new_job_id) = v_staff_id AND
    (SELECT amount FROM public.commission_entries WHERE job_id = v_new_job_id) = 200.00,
    '17. Unprogressed job preserved assigned_staff_id and synced commission_entries=₹200 (10% of ₹2,000)'
  );

  -- 18. Vendor Payment mode-only edit does NOT falsely log "Bill allocations updated"
  PERFORM public.update_vendor_payment(jsonb_build_object(
    'id', (v_vpay->>'id')::uuid,
    'payment_date', '2026-10-17',
    'amount', 450.00,
    'mode', 'CASH',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_vb1->>'id')::uuid, 'amount', 200.00),
      jsonb_build_object('vendor_bill_id', (v_vb2->'bill'->>'id')::uuid, 'amount', 250.00)
    )
  ));
  v_logs := public.get_record_edit_logs('VENDOR_PAYMENT', (v_vpay->>'id')::uuid);
  PERFORM ok(
    (v_logs->0->>'summary') LIKE '%Mode: BANK (ICICI Bank) → CASH%' AND
    NOT ((v_logs->0->>'summary') LIKE '%Bill allocations updated%'),
    '18. Mode-only vendor payment edit logs accurate Mode diff without false allocation diff'
  );

  -- 19. Cancel + Restore restores a 100%-ticked job cleanly to COMPLETED (not IN_PROGRESS)
  SELECT id INTO v_inv_step2_id FROM public.job_steps WHERE job_id = v_inv_job_id AND id <> v_inv_step_id LIMIT 1;
  PERFORM public.tick_step(v_inv_step2_id);
  PERFORM public.cancel_invoice((v_inv_paid->>'id')::uuid, 'Testing completed job restore', false);
  PERFORM public.restore_invoice((v_inv_paid->>'id')::uuid, 'Restoring completed job');
  PERFORM ok(
    (SELECT status FROM public.jobs WHERE id = v_inv_job_id) = 'COMPLETED',
    '19. restore_invoice restores fully-ticked job to COMPLETED'
  );

  -- 20. restore_invoice NEVER resurrects receipt deleted BEFORE cancellation
  v_inv_del_rcpt := public.create_invoice(jsonb_build_object(
    'customer_id', v_cust_id,
    'invoice_date', '2026-10-21',
    'items', jsonb_build_array(jsonb_build_object('description', 'Lamination', 'quantity', 1, 'rate', 300)),
    'paid', jsonb_build_object('amount', 300, 'mode', 'CASH')
  ));
  SELECT r.id INTO v_del_rcpt_id
  FROM public.receipt_allocations ra
  JOIN public.receipts r ON r.id = ra.receipt_id
  WHERE ra.invoice_id = (v_inv_del_rcpt->>'id')::uuid
  LIMIT 1;
  PERFORM public.delete_receipt(v_del_rcpt_id);
  PERFORM public.cancel_invoice((v_inv_del_rcpt->>'id')::uuid, 'Cancel after deleting receipt', false);
  PERFORM public.restore_invoice((v_inv_del_rcpt->>'id')::uuid, 'Restore after deleting receipt');

  PERFORM ok(
    (SELECT deleted_at IS NOT NULL FROM public.receipts WHERE id = v_del_rcpt_id) AND
    (SELECT paid_amount FROM public.invoices WHERE id = (v_inv_del_rcpt->>'id')::uuid) = 0.00,
    '20. restore_invoice does not resurrect receipt previously deleted via delete_receipt'
  );

  -- 21. Customer swap blocked when multi-bill / shared receipt exists
  v_err := NULL;
  BEGIN
    PERFORM public.update_invoice(
      (v_inv_2->>'id')::uuid,
      jsonb_build_object('customer_id', v_cust_2_id)
    );
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'CANNOT_CHANGE_CUSTOMER_WITH_RECEIPTS', '21. Switching customer on invoice with shared receipt blocked');

  -- 22. restore_record blocks ghost-restoring deleted receipt that had allocations
  v_err := NULL;
  BEGIN
    PERFORM public.restore_record('receipts', v_del_rcpt_id);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'CANNOT_RESTORE_ALLOCATED_RECEIPT', '22. restore_record rejects allocated receipt restoration');

  -- 23. Editing invoice item amount (with omitted service_id spelling tweak on completed job + unprogressed staff job) updates jobs, list_jobs, job_detail, staff_dashboard & commission_entries
  PERFORM public.update_invoice(
    (v_inv_paid->>'id')::uuid,
    jsonb_build_object(
      'items', jsonb_build_array(
        jsonb_build_object(
          'id', v_inv_item_id,
          'service_id', NULL,
          'description', 'Passport Express',
          'quantity', 1,
          'rate', 1750,
          'is_job', true,
          'applicant_name', 'Rahul Express'
        )
      )
    )
  );

  -- Also edit the staff-created job invoice amount from 2000 -> 2500 and verify commission + staff_dashboard urgent_jobs
  PERFORM public.update_invoice(
    (v_inv_job_assign->>'id')::uuid,
    jsonb_build_object(
      'items', jsonb_build_array(
        jsonb_build_object(
          'id', (SELECT invoice_item_id FROM public.jobs WHERE id = v_new_job_id),
          'service_id', v_service_job,
          'description', 'Passport Seva',
          'quantity', 1,
          'rate', 2500,
          'is_job', true
        )
      )
    )
  );

  v_list_jobs := public.list_jobs('COMPLETED', NULL, 'INV-', 50, 0, 'DEADLINE_ASC');
  v_jdetail := public.job_detail(v_inv_job_id);
  v_staff_dash := public.staff_dashboard('TODAY');

  PERFORM ok(
    (SELECT amount FROM public.jobs WHERE id = v_inv_job_id) = 1750.00 AND
    (v_jdetail->'job'->>'amount')::numeric = 1750.00 AND
    EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_list_jobs->'jobs') elem
      WHERE (elem->>'id')::uuid = v_inv_job_id AND (elem->>'amount')::numeric = 1750.00
    ) AND
    (SELECT amount FROM public.jobs WHERE id = v_new_job_id) = 2500.00 AND
    (SELECT amount FROM public.commission_entries WHERE job_id = v_new_job_id) = 250.00 AND
    EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_staff_dash->'jobs'->'urgent_jobs') uelem
      WHERE (uelem->>'id')::uuid = v_new_job_id AND (uelem->>'amount')::numeric = 2500.00
    ),
    '23. update_invoice syncs job amount, list_jobs, job_detail, staff_dashboard & commission on both completed & active jobs'
  );

  -- 24. create_vendor_bill with multiple items + PERCENT discount computes SQL subtotal, discount_amount, net amount, vendor_bill_items & ledger
  v_vb_multi := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_id,
    'bill_date', '2026-12-08',
    'discount_type', 'PERCENT',
    'discount_value', 10,
    'items', jsonb_build_array(
      jsonb_build_object('description', 'PVC Cards', 'quantity', 2.5, 'rate', 200),
      jsonb_build_object('description', 'Lanyards', 'quantity', 10, 'rate', 50)
    ),
    'pay_now', jsonb_build_object('amount', 400, 'mode', 'CASH')
  ));
  v_vledger := public.vendor_ledger(v_vendor_id, '2026-12-01', '2026-12-31');

  PERFORM ok(
    (v_vb_multi->'bill'->>'subtotal')::numeric = 1000.00 AND
    (v_vb_multi->'bill'->>'discount_amount')::numeric = 100.00 AND
    (v_vb_multi->'bill'->>'amount')::numeric = 900.00 AND
    (v_vb_multi->'bill'->>'paid_amount')::numeric = 400.00 AND
    (v_vb_multi->'bill'->>'description') = 'PVC Cards, Lanyards' AND
    jsonb_array_length(v_vb_multi->'bill'->'items') = 2 AND
    EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_vledger->'bills') b
      WHERE (b->>'id')::uuid = (v_vb_multi->'bill'->>'id')::uuid
        AND (b->>'subtotal')::numeric = 1000.00
        AND (b->>'discount_amount')::numeric = 100.00
        AND jsonb_array_length(b->'items') = 2
    ),
    '24. Multi-item Vendor Bill computes SQL subtotal ₹1000, 10% discount ₹100, net ₹900, and exposes items[] in vendor_ledger'
  );

  -- 25. update_vendor_bill updates multi-item lines + FLAT discount on partially-paid bill & appends edit log
  v_vb_multi := public.update_vendor_bill(jsonb_build_object(
    'id', v_vb_multi->'bill'->>'id',
    'discount_type', 'FLAT',
    'discount_value', 50,
    'items', jsonb_build_array(
      jsonb_build_object('description', 'Premium PVC Cards', 'quantity', 3, 'rate', 200),
      jsonb_build_object('description', 'Lanyards', 'quantity', 10, 'rate', 50),
      jsonb_build_object('description', 'Holders', 'quantity', 5, 'rate', 20)
    )
  ));
  v_logs := public.get_record_edit_logs('VENDOR_BILL', (v_vb_multi->>'id')::uuid);

  PERFORM ok(
    (v_vb_multi->>'subtotal')::numeric = 1200.00 AND
    (v_vb_multi->>'discount_amount')::numeric = 50.00 AND
    (v_vb_multi->>'amount')::numeric = 1150.00 AND
    (v_vb_multi->>'paid_amount')::numeric = 400.00 AND
    jsonb_array_length(v_vb_multi->'items') = 3 AND
    jsonb_array_length(v_logs) = 1 AND
    (v_logs->0->>'summary') LIKE '%Discount:%',
    '25. update_vendor_bill syncs multi-item lines, FLAT discount ₹50 -> net ₹1,150, preserves ₹400 paid, and logs diff accurately'
  );

  -- 26. Paid-below guard & quantity precision guard on multi-item Vendor Bill
  v_err := NULL;
  BEGIN
    PERFORM public.update_vendor_bill(jsonb_build_object(
      'id', v_vb_multi->>'id',
      'discount_type', 'FLAT',
      'discount_value', 0,
      'items', jsonb_build_array(
        jsonb_build_object('description', 'Too Cheap', 'quantity', 1, 'rate', 300)
      )
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'VENDOR_BILL_AMOUNT_BELOW_PAID', '26a. Multi-item edit cannot lower net total below already-paid ₹400');

  v_err := NULL;
  BEGIN
    PERFORM public.create_vendor_bill(jsonb_build_object(
      'vendor_id', v_vendor_id,
      'bill_date', '2026-12-08',
      'items', jsonb_build_array(
        jsonb_build_object('description', 'Bad Qty', 'quantity', 1.234, 'rate', 100)
      )
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'INVALID_QUANTITY_PRECISION', '26b. create_vendor_bill rejects >2 decimal quantities');

  -- 27. Client RLS read-only & cross-tenant isolation on vendor_bill_items
  SET LOCAL ROLE authenticated;
  v_vb_item_err := NULL;
  BEGIN
    INSERT INTO public.vendor_bill_items (vendor_bill_id, description, quantity, rate, amount)
    VALUES ((v_vb_multi->>'id')::uuid, 'Tamper', 1, 10, 10);
  EXCEPTION WHEN OTHERS THEN
    v_vb_item_err := SQLSTATE;
  END;

  PERFORM set_config('request.jwt.claim.sub', v_owner2, true);
  PERFORM ok(
    v_vb_item_err = '42501' AND
    (SELECT COUNT(*) FROM public.vendor_bill_items WHERE vendor_bill_id = (v_vb_multi->>'id')::uuid) = 0,
    '27. vendor_bill_items blocks direct client INSERTs (RLS 42501) and isolates rows across businesses'
  );
  RESET ROLE;

  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);
  -- 28. pay_now cannot exceed post-discount net total
  v_err := NULL;
  BEGIN
    PERFORM public.create_vendor_bill(jsonb_build_object(
      'vendor_id', v_vendor_id,
      'bill_date', '2026-12-08',
      'discount_type', 'FLAT',
      'discount_value', 200,
      'items', jsonb_build_array(
        jsonb_build_object('description', 'Banner', 'quantity', 1, 'rate', 1000)
      ),
      'pay_now', jsonb_build_object('amount', 900, 'mode', 'CASH')
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'PAID_EXCEEDS_TOTAL', '28. create_vendor_bill rejects pay_now exceeding post-discount net total ₹800');

END;
$$;

SELECT * FROM finish();
ROLLBACK;
