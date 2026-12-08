-- ============================================================================
-- Test Suite: 19_vendor_bills_ap.sql
-- Comprehensive pgTAP test suite for:
--   1. Full Vendor Profiles (type, whatsapp, email, address, city, duplicate check)
--   2. Vendor Bills (Save Unpaid, Save & Pay Immediately, Edit, Cancel -> Advance)
--   3. Single / Partial / Bulk Multi-Bill Vendor Payments (1 payment row, N allocs)
--   4. Vendor Advances (Create Advance, Apply Advance to Bills, Double-Apply Guard)
--   5. Delete Vendor Payment Reversal & Vendor Soft-Delete Safeguard
--   6. Legacy DIRECT_PAYMENT Backward Compatibility
--   7. Accounting Separation: P&L Expense Recognition vs Cash/Bank Movement
--   8. Idempotency, Multi-Tenant RLS Isolation & Direct Tamper Protection
-- ============================================================================

BEGIN;
SELECT plan(25);

DO $$
DECLARE
  v_biz jsonb;
  v_biz2 jsonb;
  v_owner1 text := '11111111-aaaa-2222-bbbb-333333330001';
  v_owner2 text := '11111111-aaaa-2222-bbbb-333333330002';
  v_staff_res jsonb;
  v_staff_auth uuid := '11111111-aaaa-2222-bbbb-333333330003';

  v_vendor_kamal uuid;
  v_vendor_dup uuid;
  v_bank_id uuid;

  v_bill_unpaid jsonb;
  v_bill_imm jsonb;
  v_bill_1 jsonb;
  v_bill_2 jsonb;
  v_bill_3 jsonb;
  v_bill_adv_target jsonb;

  v_bulk_pay jsonb;
  v_adv_pay jsonb;
  v_cancel_res jsonb;
  v_apply_res jsonb;
  v_ledger jsonb;
  v_cb jsonb;
  v_pnl jsonb;
  v_dash jsonb;
  v_dup_check jsonb;
  v_retry1 jsonb;
  v_retry2 jsonb;
  v_deleted_list jsonb;
  v_unused_vendor uuid;
  v_fy_bill jsonb;
  v_over_vendor uuid;
  v_over_bill jsonb;
  v_over_pay jsonb;
  v_direct_pay_id uuid;
  v_ledger_oct_p1 jsonb;
  v_ledger_oct_p2 jsonb;

  v_err text;
  v_cash_out numeric;
  v_bank_out numeric;
BEGIN
  -- Setup Business 1 & Bank Account
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

  v_biz := public.register_business('AP Test Print Shop', 'Owner One', '9876500001');

  INSERT INTO public.bank_accounts (bank_name, account_name, opening_balance)
  VALUES ('HDFC Bank', 'Main Current', 50000.00)
  RETURNING id INTO v_bank_id;

  -- Setup Regular Vendor with full profile fields
  INSERT INTO public.vendors (name, type, mobile, whatsapp, email, address, city, notes)
  VALUES ('Kamal Vcard', 'REGULAR', '9876543210', '9876543210', 'kamal@vcard.in', '12 Print Lane', 'Surat', 'Visiting cards & flex')
  RETURNING id INTO v_vendor_kamal;

  -- 1. Duplicate vendor mobile detection
  v_dup_check := public.check_vendor_mobile('+91 98765 43210', NULL);
  PERFORM is(jsonb_array_length(v_dup_check), 1, '1. check_vendor_mobile normalizes +91 and detects duplicate vendor mobile');

  -- 2. Workflow A: Save Bill Without Payment -> ₹600 Expense in P&L, ₹600 Payable, ₹0 Cash/Bank movement
  v_bill_unpaid := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_kamal,
    'vendor_invoice_no', 'KV-101',
    'bill_date', '2026-10-10',
    'due_date', '2026-10-20',
    'description', 'Visiting Cards 1000 pcs',
    'amount', 600.00,
    'idempotency_key', 'vb-idem-001'
  ));

  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');

  SELECT COALESCE((b->>'total_out')::numeric, 0) INTO v_bank_out
  FROM jsonb_array_elements(v_cb->'bank_accounts') b
  WHERE (b->>'id')::uuid = v_bank_id;

  PERFORM ok(
    (v_bill_unpaid->'bill'->>'paid_amount')::numeric = 0 AND
    (v_pnl->>'outgoing')::numeric = 600.00 AND
    (v_pnl->>'vendor_payable')::numeric = 600.00 AND
    COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0) = 0 AND
    v_bank_out = 0,
    '2. Save Bill Without Payment recognizes ₹600 P&L expense & ₹600 Payable with ₹0 Cash/Bank deduction'
  );

  -- 3. Idempotency retry on create_vendor_bill returns exact same bill without creating duplicate
  v_retry2 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_kamal,
    'bill_date', '2026-10-10',
    'description', 'Visiting Cards 1000 pcs',
    'amount', 600.00,
    'idempotency_key', 'vb-idem-001'
  ));
  PERFORM is(v_retry2->'bill'->>'id', v_bill_unpaid->'bill'->>'id', '3. Idempotency key returns identical bill on network retry');

  -- 4. Workflow B: Edit unpaid bill succeeds, then Save & Pay Immediately creates atomic bill + payment without double P&L expense
  PERFORM public.update_vendor_bill(jsonb_build_object(
    'id', (v_bill_unpaid->'bill'->>'id')::uuid,
    'description', 'Visiting Cards Matte 1000 pcs',
    'amount', 650.00
  ));

  v_bill_imm := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_kamal,
    'vendor_invoice_no', 'KV-102',
    'bill_date', '2026-10-11',
    'description', 'Flex Banner Immediate Pay',
    'amount', 500.00,
    'pay_now', jsonb_build_object(
      'amount', 500.00,
      'payment_date', '2026-10-11',
      'mode', 'BANK',
      'bank_account_id', v_bank_id,
      'reference', 'UTR-IMM-1'
    )
  ));

  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');
  SELECT COALESCE((b->>'total_out')::numeric, 0) INTO v_bank_out
  FROM jsonb_array_elements(v_cb->'bank_accounts') b
  WHERE (b->>'id')::uuid = v_bank_id;

  PERFORM ok(
    (v_bill_imm->'bill'->>'paid_amount')::numeric = 500.00 AND
    (v_pnl->>'outgoing')::numeric = 1150.00 AND
    (v_pnl->>'vendor_payable')::numeric = 650.00 AND
    v_bank_out = 500.00,
    '4. Edit Unpaid Bill + Save & Pay Immediately: P&L = ₹1,150 (no double count), Payable = ₹650, Bank Out = ₹500'
  );

  -- 5. Paid vendor bill cannot drop below already-paid amount, while safe edits work
  v_err := NULL;
  BEGIN
    PERFORM public.update_vendor_bill(jsonb_build_object(
      'id', (v_bill_imm->'bill'->>'id')::uuid,
      'amount', 400.00
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'VENDOR_BILL_AMOUNT_BELOW_PAID', '5. Paid vendor bill rejects amount below already-paid ₹500');

  -- 6. Cancel paid bill releases payment allocation to unused Vendor Advance and removes bill from P&L
  v_cancel_res := public.cancel_vendor_bill((v_bill_imm->'bill'->>'id')::uuid, 'Wrong vendor entry');
  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));

  PERFORM ok(
    (v_cancel_res->'bill'->>'status') = 'CANCELLED' AND
    (v_cancel_res->>'released_advance_amount')::numeric = 500.00 AND
    (v_pnl->>'vendor_advance')::numeric = 500.00 AND
    (v_pnl->>'outgoing')::numeric = 650.00,
    '6. Cancelling paid bill releases ₹500 to Vendor Advance and drops cancelled bill from P&L Outgoing'
  );

  -- 7. Monthly Bulk Payment Scenario (Kamal Vcard example: Bill1 ₹600, Bill2 ₹1,400, Bill3 ₹1,000; pay ₹1,500)
  -- Create a fresh vendor for crisp numbers
  INSERT INTO public.vendors (name, type, mobile)
  VALUES ('Bulk Paper House', 'REGULAR', '9898989898')
  RETURNING id INTO v_vendor_dup;

  v_bill_1 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_dup, 'bill_date', '2026-10-01', 'description', 'Bill 1', 'amount', 600.00
  ));
  v_bill_2 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_dup, 'bill_date', '2026-10-05', 'description', 'Bill 2', 'amount', 1400.00
  ));
  v_bill_3 := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_dup, 'bill_date', '2026-10-10', 'description', 'Bill 3', 'amount', 1000.00
  ));

  v_bulk_pay := public.record_vendor_payment(jsonb_build_object(
    'vendor_id', v_vendor_dup,
    'payment_date', '2026-10-25',
    'amount', 1500.00,
    'mode', 'CASH',
    'reference', 'CASH-MTH-END',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_bill_1->'bill'->>'id')::uuid, 'amount', 600.00),
      jsonb_build_object('vendor_bill_id', (v_bill_2->'bill'->>'id')::uuid, 'amount', 900.00)
    )
  ));

  v_ledger := public.vendor_ledger(v_vendor_dup, '2026-10-01', '2026-10-31');
  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');
  v_cash_out := COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0);

  PERFORM ok(
    (SELECT COUNT(*) FROM public.payments WHERE vendor_id = v_vendor_dup AND deleted_at IS NULL) = 1 AND
    (v_ledger->>'total_billed')::numeric = 3000.00 AND
    (v_ledger->>'total_payable')::numeric = 1500.00 AND
    v_cash_out = 1500.00,
    '7. Monthly Bulk Payment: 1 Cash payment row settles Bill1 (₹600) + Bill2 (₹900 partial), Payable = ₹1,500, Cash Out = ₹1,500'
  );

  -- 8. Verify P&L Outgoing reflects ₹3,000 billed (NOT ₹3,000 + ₹1,500 = ₹4,500!)
  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  PERFORM is((v_pnl->>'outgoing')::numeric, 3650.00,
    '8. P&L Outgoing totals ₹650 (Kamal) + ₹3,000 (Bulk Paper) = ₹3,650 with ZERO double counting of the ₹1,500 bill payment');

  -- 9. Duplicate bill_id inside allocations rejected
  v_err := NULL;
  BEGIN
    PERFORM public.record_vendor_payment(jsonb_build_object(
      'vendor_id', v_vendor_dup,
      'amount', 200.00,
      'mode', 'CASH',
      'allocations', jsonb_build_array(
        jsonb_build_object('vendor_bill_id', (v_bill_3->'bill'->>'id')::uuid, 'amount', 100.00),
        jsonb_build_object('vendor_bill_id', (v_bill_3->'bill'->>'id')::uuid, 'amount', 100.00)
      )
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'DUPLICATE_BILL_ALLOCATION', '9. Duplicate bill allocation inside same payment rejected');

  -- 10. ALLOCATION_INCOMPLETE enforced if unallocated left while bills remain due
  v_err := NULL;
  BEGIN
    PERFORM public.record_vendor_payment(jsonb_build_object(
      'vendor_id', v_vendor_dup,
      'amount', 600.00,
      'mode', 'CASH',
      'allocations', jsonb_build_array(
        jsonb_build_object('vendor_bill_id', (v_bill_2->'bill'->>'id')::uuid, 'amount', 200.00)
      )
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'ALLOCATION_INCOMPLETE', '10. Payment with unallocated excess while bills remain unpaid raises ALLOCATION_INCOMPLETE');

  -- 11. Vendor Advance: Pay ₹400 advance -> Bank Out +₹400, P&L unchanged, Advance = ₹400
  v_adv_pay := public.record_vendor_payment(jsonb_build_object(
    'vendor_id', v_vendor_dup,
    'payment_date', '2026-10-26',
    'amount', 400.00,
    'mode', 'BANK',
    'bank_account_id', v_bank_id,
    'is_advance', true,
    'notes', 'Festival advance'
  ));
  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  v_ledger := public.vendor_ledger(v_vendor_dup, '2026-10-01', '2026-10-31');

  PERFORM ok(
    (v_adv_pay->>'payment_kind') = 'ADVANCE' AND
    (v_adv_pay->>'unallocated_amount')::numeric = 400.00 AND
    (v_ledger->>'advance_balance')::numeric = 400.00 AND
    (v_ledger->>'total_payable')::numeric = 1500.00 AND
    (v_pnl->>'outgoing')::numeric = 3650.00,
    '11. Vendor Advance kept separate from Payable and excluded from P&L expense'
  );

  -- 12. Apply Vendor Advance to Bill 3 (₹400) -> Payable drops ₹1,500 -> ₹1,100, Advance ₹400 -> ₹0, P&L & Cash/Bank unchanged
  v_apply_res := public.apply_vendor_advance(jsonb_build_object(
    'vendor_id', v_vendor_dup,
    'applied_date', '2026-10-27',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_bill_3->'bill'->>'id')::uuid, 'amount', 400.00)
    )
  ));
  v_ledger := public.vendor_ledger(v_vendor_dup, '2026-10-01', '2026-10-31');

  PERFORM ok(
    (v_apply_res->>'applied_amount')::numeric = 400.00 AND
    (v_ledger->>'advance_balance')::numeric = 0 AND
    (v_ledger->>'total_payable')::numeric = 1100.00 AND
    (v_ledger->>'closing_balance')::numeric = 1100.00,
    '12. apply_vendor_advance settles Bill 3 by ₹400, clears advance, and updates running closing payable to ₹1,100'
  );

  -- 13. Prevent applying the same advance twice
  v_err := NULL;
  BEGIN
    PERFORM public.apply_vendor_advance(jsonb_build_object(
      'vendor_id', v_vendor_dup,
      'allocations', jsonb_build_array(
        jsonb_build_object('vendor_bill_id', (v_bill_3->'bill'->>'id')::uuid, 'amount', 100.00)
      )
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'INSUFFICIENT_ADVANCE', '13. Second apply_vendor_advance fails with INSUFFICIENT_ADVANCE (never applied twice)');

  -- 14. Deleting a bill payment reverses allocations & reopens Bill1 & Bill2
  PERFORM public.soft_delete('payments', (v_bulk_pay->>'id')::uuid);
  v_ledger := public.vendor_ledger(v_vendor_dup, '2026-10-01', '2026-10-31');
  PERFORM is((v_ledger->>'total_payable')::numeric, 2600.00,
    '14. Deleting ₹1,500 bulk payment reverses allocations cleanly and restores Payable to ₹2,600 (₹3,000 - ₹400 advance)');

  -- 15. Soft-deleting a vendor with active bills is blocked (VENDOR_HAS_BILLS)
  v_err := NULL;
  BEGIN
    PERFORM public.soft_delete('vendors', v_vendor_dup);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'VENDOR_HAS_BILLS', '15. Vendor with vendor bills cannot be soft-deleted (VENDOR_HAS_BILLS)');

  -- 16. Legacy DIRECT_PAYMENT compatibility: counts in BOTH P&L Outgoing AND Cash/Bank
  INSERT INTO public.payments (vendor_id, payment_date, description, amount, mode)
  VALUES (v_vendor_kamal, '2026-10-28', 'Legacy Direct Courier Cash', 150.00, 'CASH');

  v_pnl := public.report('pnl', jsonb_build_object('from', '2026-10-01', 'to', '2026-10-31'));
  v_cb := public.cash_bank_summary('2026-10-01', '2026-10-31');
  v_cash_out := COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0);

  PERFORM ok(
    (v_pnl->>'outgoing')::numeric = 3800.00 AND
    v_cash_out = 150.00,
    '16. Legacy DIRECT_PAYMENT counts in BOTH P&L Outgoing (₹3,650 + ₹150 = ₹3,800) AND Cash Out (₹150)'
  );

  -- 17. Tenant Isolation: Owner 2 cannot view, bill, or pay Business 1 vendors
  PERFORM set_config('request.jwt.claim.sub', v_owner2, true);
  v_biz2 := public.register_business('Other Shop Biz', 'Owner Two', '9876500002');

  v_err := NULL;
  BEGIN
    PERFORM public.create_vendor_bill(jsonb_build_object(
      'vendor_id', v_vendor_kamal, 'description', 'Cross tenant hack', 'amount', 100.00
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'VENDOR_NOT_FOUND', '17. Cross-tenant create_vendor_bill blocked with VENDOR_NOT_FOUND');

  -- 18. Staff role cannot create vendor bills (RBAC §5)
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);
  INSERT INTO public.members (business_id, auth_user_id, name, mobile, role, can_login, active)
  VALUES (
    COALESCE((v_biz->'business'->>'id')::uuid, (v_biz->>'id')::uuid, (SELECT id FROM public.businesses WHERE name = 'AP Test Print Shop' LIMIT 1)),
    v_staff_auth, 'Helper Staff', '9876500099', 'STAFF', true, true
  );

  PERFORM set_config('request.jwt.claim.sub', v_staff_auth::text, true);
  v_err := NULL;
  BEGIN
    PERFORM public.create_vendor_bill(jsonb_build_object(
      'vendor_id', v_vendor_kamal, 'description', 'Staff bill test', 'amount', 100.00
    ));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'FORBIDDEN', '18. STAFF role cannot create vendor bills (FORBIDDEN)');

  -- ==========================================================================
  -- EXTENDED CALCULATION, EDIT, DELETE & RESTORE VERIFICATION (Tests 19-24)
  -- ==========================================================================
  PERFORM set_config('request.jwt.claim.sub', v_owner1, true);

  -- 19. Editing unpaid bill date across FY automatically updates fy_label
  v_fy_bill := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_vendor_kamal,
    'bill_date', '2026-03-25',
    'description', 'FY Boundary Item',
    'amount', 300.00
  ));
  PERFORM public.update_vendor_bill(jsonb_build_object(
    'id', (v_fy_bill->'bill'->>'id')::uuid,
    'bill_date', '2026-04-05',
    'amount', 325.50
  ));
  PERFORM is(
    (SELECT fy_label || ':' || amount::text FROM public.vendor_bills WHERE id = (v_fy_bill->'bill'->>'id')::uuid),
    '2026-27:325.50',
    '19. Editing unpaid bill across FY updates fy_label (2025-26 -> 2026-27) and amount accurately'
  );

  -- 20. Overpayment when all due bills settled stores exact remainder in Advance + period opening/closing continuity
  INSERT INTO public.vendors (name, type, mobile, city)
  VALUES ('Overpay Supplier', 'REGULAR', '9777777777', 'Ahmedabad')
  RETURNING id INTO v_over_vendor;

  v_over_bill := public.create_vendor_bill(jsonb_build_object(
    'vendor_id', v_over_vendor, 'bill_date', '2026-10-05', 'description', 'Print Paper', 'amount', 1200.00
  ));
  v_over_pay := public.record_vendor_payment(jsonb_build_object(
    'vendor_id', v_over_vendor,
    'payment_date', '2026-10-20',
    'amount', 1500.00,
    'mode', 'UPI',
    'allocations', jsonb_build_array(
      jsonb_build_object('vendor_bill_id', (v_over_bill->'bill'->>'id')::uuid, 'amount', 1200.00)
    )
  ));

  v_ledger_oct_p1 := public.vendor_ledger(v_over_vendor, '2026-10-01', '2026-10-15');
  v_ledger_oct_p2 := public.vendor_ledger(v_over_vendor, '2026-10-16', '2026-10-31');

  PERFORM ok(
    (v_over_pay->>'unallocated_amount')::numeric = 300.00 AND
    (v_ledger_oct_p1->>'closing_balance')::numeric = 1200.00 AND
    (v_ledger_oct_p2->>'opening_balance')::numeric = 1200.00 AND
    (v_ledger_oct_p2->>'closing_balance')::numeric = 0.00 AND
    (v_ledger_oct_p2->>'advance_balance')::numeric = 300.00,
    '20. Overpayment stores ₹300 excess in Advance and vendor_ledger opening/closing balances reconcile across split periods'
  );

  -- 21. Deleting a partially/fully applied ADVANCE payment reverses bill allocation & reopens bill balance
  PERFORM public.soft_delete('payments', (v_adv_pay->>'id')::uuid);
  v_ledger := public.vendor_ledger(v_vendor_dup, '2026-10-01', '2026-10-31');
  PERFORM ok(
    (v_ledger->>'advance_balance')::numeric = 0.00 AND
    (v_ledger->>'total_payable')::numeric = 3000.00,
    '21. Deleting an applied ADVANCE payment reverses bill allocation and reopens Bill 3 back to full ₹3,000 payable'
  );

  -- 22. list_recently_deleted excludes AP payments, restore_record blocks AP payments, allows DIRECT_PAYMENT
  v_deleted_list := public.list_recently_deleted();
  PERFORM ok(
    NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_deleted_list) elem
      WHERE (elem->>'id')::uuid = (v_adv_pay->>'id')::uuid
    ),
    '22a. list_recently_deleted excludes deleted AP payments (ADVANCE / BILL_PAYMENT)'
  );

  v_err := NULL;
  BEGIN
    PERFORM public.restore_record('payments', (v_adv_pay->>'id')::uuid);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM is(v_err, 'CANNOT_RESTORE_AP_PAYMENT', '22b. restore_record blocks restoring AP payment so phantom payments cannot occur');

  SELECT id INTO v_direct_pay_id FROM public.payments
  WHERE vendor_id = v_vendor_kamal AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL LIMIT 1;
  PERFORM public.soft_delete('payments', v_direct_pay_id);
  PERFORM public.restore_record('payments', v_direct_pay_id);
  PERFORM ok(
    EXISTS (SELECT 1 FROM public.payments WHERE id = v_direct_pay_id AND deleted_at IS NULL),
    '22c. Legacy DIRECT_PAYMENT can still be soft-deleted and restored cleanly'
  );

  -- 23. Unused vendor soft-delete + restore + edit reflection
  INSERT INTO public.vendors (name, type, mobile, whatsapp, city)
  VALUES ('Temp Walkin Vendor', 'WALK_IN', '9666666666', '9666666666', 'Vadodara')
  RETURNING id INTO v_unused_vendor;

  PERFORM public.soft_delete('vendors', v_unused_vendor);
  PERFORM public.restore_record('vendors', v_unused_vendor);
  UPDATE public.vendors
  SET name = 'Permanent Regular Vendor', type = 'REGULAR', city = 'Rajkot'
  WHERE id = v_unused_vendor;

  PERFORM is(
    (SELECT name || ':' || type || ':' || city FROM public.vendors WHERE id = v_unused_vendor AND deleted_at IS NULL),
    'Permanent Regular Vendor:REGULAR:Rajkot',
    '23. Unused vendor soft-delete, restore, and profile update (WALK_IN -> REGULAR) succeed cleanly'
  );
END $$;

SELECT * FROM finish();
ROLLBACK;
