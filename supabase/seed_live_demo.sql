-- ============================================================================
-- SIMPLIFY SaaS — Production / Live Demo Seed Script (Supabase SQL Editor Safe)
-- ============================================================================
-- Purpose:
--   Safely create/refresh ONLY the isolated Demo Tenant ("Global Xerox & Doc
--   Services") and Demo Logins on Live Supabase WITHOUT touching any other
--   real business / tenant data.
--
-- Demo Credentials created/updated:
--   * Owner: owner@simplify.com / password123  (Privacy PIN: 1234)
--   * Staff: staff@simplify.com / password123  (Staff member: Amit Kumar)
--   * Offline Staff: Suresh Verma (no login)
--
-- Safe to run multiple times in Supabase Dashboard -> SQL Editor.
-- ============================================================================

-- Ensure pgcrypto wrappers & handle_new_user() search_path work on Supabase Cloud
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON p.pronamespace = n.oid WHERE n.nspname = 'extensions' AND p.proname = 'gen_salt')
     AND NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON p.pronamespace = n.oid WHERE n.nspname = 'public' AND p.proname = 'gen_salt') THEN
    EXECUTE $w$
      CREATE OR REPLACE FUNCTION public.gen_salt(text) RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $fn$ SELECT extensions.gen_salt($1); $fn$;
      CREATE OR REPLACE FUNCTION public.gen_salt(text, integer) RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $fn$ SELECT extensions.gen_salt($1, $2); $fn$;
      CREATE OR REPLACE FUNCTION public.crypt(text, text) RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $fn$ SELECT extensions.crypt($1, $2); $fn$;
    $w$;
  END IF;

  IF to_regprocedure('public.handle_new_user()') IS NOT NULL THEN
    ALTER FUNCTION public.handle_new_user() SET search_path = public, extensions, pg_temp;
  END IF;
END $$;

DO $$
DECLARE
  v_owner_auth_id uuid := '11111111-1111-1111-1111-111111111111';
  v_staff_auth_id uuid := '22222222-2222-2222-2222-222222222222';
  v_existing_owner_id uuid;
  v_existing_staff_id uuid;
  v_old_biz_ids uuid[];
  v_tbl text;

  v_biz_id uuid := gen_random_uuid();
  v_owner_member_id uuid := gen_random_uuid();
  v_staff1_member_id uuid := gen_random_uuid();
  v_staff2_member_id uuid := gen_random_uuid();

  v_sbi_id uuid := gen_random_uuid();
  v_hdfc_id uuid := gen_random_uuid();

  v_svc_copy uuid := gen_random_uuid();
  v_svc_color uuid := gen_random_uuid();
  v_svc_lam uuid := gen_random_uuid();
  v_svc_passport uuid := gen_random_uuid();
  v_svc_pan uuid := gen_random_uuid();

  v_cust1 uuid := gen_random_uuid();
  v_cust2 uuid := gen_random_uuid();
  v_cust3 uuid := gen_random_uuid();
  v_cust4 uuid := gen_random_uuid();

  v_vendor1 uuid := gen_random_uuid();
  v_vendor2 uuid := gen_random_uuid();

  v_vb1 uuid := gen_random_uuid();
  v_vb2 uuid := gen_random_uuid();
  v_pay1 uuid := gen_random_uuid();

  v_cat_rent uuid := gen_random_uuid();
  v_cat_util uuid := gen_random_uuid();
  v_cat_tea uuid := gen_random_uuid();
  v_cat_salary uuid := gen_random_uuid();
  v_cat_interest uuid := gen_random_uuid();

  v_loan_id uuid := gen_random_uuid();
  v_exp_interest uuid := gen_random_uuid();
  v_exp_salary uuid := gen_random_uuid();

  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_yest date := ((now() AT TIME ZONE 'Asia/Kolkata')::date - 1);
  v_month_earlier date := date_trunc('month', (now() AT TIME ZONE 'Asia/Kolkata')::date)::date;
  v_prev_month date := (date_trunc('month', (now() AT TIME ZONE 'Asia/Kolkata')::date) - interval '15 days')::date;
  v_fy text := public.fy_label((now() AT TIME ZONE 'Asia/Kolkata')::date);

  v_owner_pw text;
  v_staff_pw text;

  v_inv_id uuid;
  v_item_id uuid;
  v_rc_id uuid;
  v_job_id uuid;
BEGIN
  SET LOCAL search_path = public, auth, extensions, pg_temp;
  v_owner_pw := crypt('password123', gen_salt('bf'));
  v_staff_pw := crypt('password123', gen_salt('bf'));

  IF v_month_earlier = v_today OR v_month_earlier = v_yest THEN
    v_month_earlier := GREATEST(date_trunc('month', v_today)::date, v_today - 3);
  END IF;

  -- 1. Find existing demo auth IDs (by email or fixed UUIDs)
  SELECT id INTO v_existing_owner_id
  FROM auth.users
  WHERE lower(email) = 'owner@simplify.com' OR id = v_owner_auth_id
  ORDER BY (lower(email) = 'owner@simplify.com') DESC
  LIMIT 1;
  IF v_existing_owner_id IS NOT NULL THEN
    v_owner_auth_id := v_existing_owner_id;
  END IF;

  SELECT id INTO v_existing_staff_id
  FROM auth.users
  WHERE lower(email) = 'staff@simplify.com' OR id = v_staff_auth_id
  ORDER BY (lower(email) = 'staff@simplify.com') DESC
  LIMIT 1;
  IF v_existing_staff_id IS NOT NULL THEN
    v_staff_auth_id := v_existing_staff_id;
  END IF;

  -- Collect ONLY previously seeded demo businesses (safe for multi-tenant prod!)
  SELECT ARRAY_AGG(DISTINCT b_id) INTO v_old_biz_ids
  FROM (
    SELECT m.business_id AS b_id
    FROM public.members m
    WHERE m.auth_user_id IN (v_owner_auth_id, v_staff_auth_id)
    UNION
    SELECT b.id AS b_id
    FROM public.businesses b
    WHERE b.name = 'Global Xerox & Doc Services'
      AND b.mobile = '9876543210'
  ) sub;

  -- Clean up old demo tenant records in child-to-parent order
  IF v_old_biz_ids IS NOT NULL AND array_length(v_old_biz_ids, 1) > 0 THEN
    FOREACH v_tbl IN ARRAY ARRAY[
      'public.audit_logs',
      'public.record_edit_logs',
      'public.opening_balance_audit_logs',
      'public.opening_balance_entries',
      'public.invoice_activities',
      'public.idempotency_keys',
      'public.vendor_bill_events',
      'public.vendor_payment_allocations',
      'public.vendor_bill_items',
      'public.vendor_bills',
      'public.vendor_doc_counters',
      'public.staff_payouts',
      'public.commission_entries',
      'public.job_step_events',
      'public.job_steps',
      'public.jobs',
      'public.receipt_allocations',
      'public.receipts',
      'public.invoice_items',
      'public.invoices',
      'public.payments',
      'public.loan_repayments',
      'public.loans',
      'public.expenses',
      'public.expense_categories',
      'public.money_transfers',
      'public.job_type_steps',
      'public.services',
      'public.customers',
      'public.vendors',
      'public.whatsapp_templates',
      'public.invoice_counters',
      'public.bank_accounts',
      'public.business_secrets',
      'public.members'
    ]
    LOOP
      IF to_regclass(v_tbl) IS NOT NULL THEN
        IF v_tbl = 'public.businesses' THEN NULL;
        ELSE
          BEGIN
            EXECUTE format('DELETE FROM %s WHERE business_id = ANY($1)', v_tbl) USING v_old_biz_ids;
          EXCEPTION WHEN undefined_column THEN
            NULL;
          END;
        END IF;
      END IF;
    END LOOP;

    -- Null out default_bank_account_id before deleting businesses if present
    IF EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'businesses' AND column_name = 'default_bank_account_id'
    ) THEN
      UPDATE public.businesses SET default_bank_account_id = NULL WHERE id = ANY(v_old_biz_ids);
    END IF;

    DELETE FROM public.businesses WHERE id = ANY(v_old_biz_ids);
  END IF;

  -- 2. Create Fresh Demo Business
  INSERT INTO public.businesses (
    id, name, owner_name, mobile, email, address, upi_id,
    invoice_prefix, numbering_mode, default_terms_days, default_notes,
    footer_text, thermal_width, receipt_header, receipt_footer,
    job_management_enabled, yellow_days, red_days, timezone, plan, opening_cash_balance
  ) VALUES (
    v_biz_id,
    'Global Xerox & Doc Services',
    'Rajesh Sharma',
    '9876543210',
    'rajesh@globalx.in',
    'Shop 4, Market Complex, MG Road, New Delhi',
    'globalxerox@upi',
    'INV-',
    'CONTINUOUS',
    7,
    'Thank you for choosing Global Xerox!',
    'Terms: Service fees non-refundable after job processing begins.',
    80,
    E'GLOBAL XEROX & DOC SERVICES\nFast • Reliable • Professional',
    'Visit Again!',
    true,
    5,
    3,
    'Asia/Kolkata',
    'PRO',
    10000.00
  );

  -- 3. Privacy PIN ('1234')
  INSERT INTO public.business_secrets (business_id, privacy_pin_hash)
  VALUES (v_biz_id, crypt('1234', gen_salt('bf')));

  -- 4. Counters & WhatsApp Templates
  INSERT INTO public.invoice_counters (business_id, fy_label, last_number)
  VALUES (v_biz_id, 'ALL', 20);

  INSERT INTO public.whatsapp_templates (business_id, type, body) VALUES
    (v_biz_id, 'INVOICE', 'Hello {customer_name}, here is your bill #{invoice_no} of {amount} from {business_name}. Balance due: {balance}. Thank you!'),
    (v_biz_id, 'RECEIPT', 'Hello {customer_name}, received payment of {amount} for bill #{invoice_no}. Thank you! - {business_name}'),
    (v_biz_id, 'REMINDER', 'Hello {customer_name}, friendly reminder for bill #{invoice_no} of {amount}. Balance {balance} is due on {due_date}. - {business_name}');

  -- 5. Expense Categories
  INSERT INTO public.expense_categories (id, business_id, name, system) VALUES
    (v_cat_salary, v_biz_id, 'Salary / Commission', true),
    (v_cat_interest, v_biz_id, 'Loan Interest', true),
    (v_cat_rent, v_biz_id, 'Rent', false),
    (v_cat_util, v_biz_id, 'Electricity & Utilities', false),
    (v_cat_tea, v_biz_id, 'Office Tea & Snacks', false);

  -- 6. Bank Accounts (SBI as default)
  INSERT INTO public.bank_accounts (id, business_id, bank_name, account_name, account_number, ifsc, upi_id, opening_balance, active) VALUES
    (v_sbi_id, v_biz_id, 'State Bank of India', 'SBI Main Current A/c', 'XXXX9821', 'SBIN0001234', 'globalx@sbi', 25000.00, true),
    (v_hdfc_id, v_biz_id, 'HDFC Bank', 'HDFC Business A/c', 'XXXX4402', 'HDFC0000567', 'globalx@hdfcbank', 15000.00, true);

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'businesses' AND column_name = 'default_bank_account_id'
  ) THEN
    EXECUTE 'UPDATE public.businesses SET default_bank_account_id = $1 WHERE id = $2' USING v_sbi_id, v_biz_id;
  END IF;

  -- 7. Members FIRST (so handle_new_user trigger on auth.users sees existing members & skips dummy business creation)
  INSERT INTO public.members (id, business_id, auth_user_id, name, mobile, role, can_login, active) VALUES
    (v_owner_member_id, v_biz_id, v_owner_auth_id, 'Rajesh Sharma', '9876543210', 'OWNER', true, true),
    (v_staff1_member_id, v_biz_id, v_staff_auth_id, 'Amit Kumar', '9876543211', 'STAFF', true, true),
    (v_staff2_member_id, v_biz_id, NULL, 'Suresh Verma', '9876543212', 'STAFF', false, true);

  -- 8. GoTrue-Compliant Auth Users + Identities (required for Supabase Cloud login)
  IF EXISTS (SELECT 1 FROM auth.users WHERE id = v_owner_auth_id) THEN
    UPDATE auth.users
    SET email = 'owner@simplify.com',
        encrypted_password = v_owner_pw,
        email_confirmed_at = COALESCE(email_confirmed_at, now()),
        aud = 'authenticated',
        role = 'authenticated',
        raw_app_meta_data = jsonb_build_object('provider', 'email', 'providers', jsonb_build_array('email')),
        raw_user_meta_data = jsonb_build_object('name', 'Rajesh Sharma', 'role', 'OWNER', 'business_id', v_biz_id),
        confirmation_token = COALESCE(confirmation_token, ''),
        recovery_token = COALESCE(recovery_token, ''),
        email_change = COALESCE(email_change, ''),
        email_change_token_new = COALESCE(email_change_token_new, ''),
        updated_at = now()
    WHERE id = v_owner_auth_id;
  ELSE
    INSERT INTO auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change, email_change_token_new
    ) VALUES (
      '00000000-0000-0000-0000-000000000000'::uuid,
      v_owner_auth_id, 'authenticated', 'authenticated', 'owner@simplify.com', v_owner_pw, now(),
      jsonb_build_object('provider', 'email', 'providers', jsonb_build_array('email')),
      jsonb_build_object('name', 'Rajesh Sharma', 'role', 'OWNER', 'business_id', v_biz_id),
      now(), now(), '', '', '', ''
    );
  END IF;

  IF EXISTS (SELECT 1 FROM auth.users WHERE id = v_staff_auth_id) THEN
    UPDATE auth.users
    SET email = 'staff@simplify.com',
        encrypted_password = v_staff_pw,
        email_confirmed_at = COALESCE(email_confirmed_at, now()),
        aud = 'authenticated',
        role = 'authenticated',
        raw_app_meta_data = jsonb_build_object('provider', 'email', 'providers', jsonb_build_array('email')),
        raw_user_meta_data = jsonb_build_object('name', 'Amit Kumar', 'role', 'STAFF', 'business_id', v_biz_id),
        confirmation_token = COALESCE(confirmation_token, ''),
        recovery_token = COALESCE(recovery_token, ''),
        email_change = COALESCE(email_change, ''),
        email_change_token_new = COALESCE(email_change_token_new, ''),
        updated_at = now()
    WHERE id = v_staff_auth_id;
  ELSE
    INSERT INTO auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change, email_change_token_new
    ) VALUES (
      '00000000-0000-0000-0000-000000000000'::uuid,
      v_staff_auth_id, 'authenticated', 'authenticated', 'staff@simplify.com', v_staff_pw, now(),
      jsonb_build_object('provider', 'email', 'providers', jsonb_build_array('email')),
      jsonb_build_object('name', 'Amit Kumar', 'role', 'STAFF', 'business_id', v_biz_id),
      now(), now(), '', '', '', ''
    );
  END IF;

  -- Clean up any auto-provisioned empty business triggered by INSERT INTO auth.users
  WITH auto_members AS (
    DELETE FROM public.members
    WHERE auth_user_id IN (v_owner_auth_id, v_staff_auth_id) AND business_id <> v_biz_id
    RETURNING business_id
  )
  DELETE FROM public.businesses b
  WHERE b.id IN (SELECT business_id FROM auto_members)
    AND b.id <> v_biz_id;

  -- Ensure auth.identities exist for GoTrue password login (Supabase Cloud)
  IF to_regclass('auth.identities') IS NOT NULL THEN
    EXECUTE $id_owner$
      INSERT INTO auth.identities (id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at)
      SELECT gen_random_uuid(), $1, jsonb_build_object('sub', $1::text, 'email', 'owner@simplify.com', 'email_verified', true),
             'email', $1::text, now(), now(), now()
      WHERE NOT EXISTS (SELECT 1 FROM auth.identities WHERE user_id = $1 AND provider = 'email');
    $id_owner$ USING v_owner_auth_id;

    EXECUTE $id_staff$
      INSERT INTO auth.identities (id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at)
      SELECT gen_random_uuid(), $1, jsonb_build_object('sub', $1::text, 'email', 'staff@simplify.com', 'email_verified', true),
             'email', $1::text, now(), now(), now()
      WHERE NOT EXISTS (SELECT 1 FROM auth.identities WHERE user_id = $1 AND provider = 'email');
    $id_staff$ USING v_staff_auth_id;
  END IF;

  -- 9. Services & Job Type Steps
  INSERT INTO public.services (id, business_id, name, default_rate, category, active, is_job_type, deadline_days, commission_percent) VALUES
    (v_svc_copy, v_biz_id, 'Photocopy B/W', 2.00, 'Printing', true, false, NULL, NULL),
    (v_svc_color, v_biz_id, 'Color Printout', 10.00, 'Printing', true, false, NULL, NULL),
    (v_svc_lam, v_biz_id, 'Lamination A4', 30.00, 'Binding', true, false, NULL, NULL),
    (v_svc_pan, v_biz_id, 'PAN Card Application', 250.00, 'Government Services', true, false, NULL, NULL),
    (v_svc_passport, v_biz_id, 'Passport Application', 1500.00, 'Government Services', true, true, 15, 20.00);

  INSERT INTO public.job_type_steps (business_id, service_id, position, name, whatsapp_message) VALUES
    (v_biz_id, v_svc_passport, 1, 'Document Verification', 'Hello {party_name}, your documents for {job_name} ({bill_no}) have been verified. - {business_name}'),
    (v_biz_id, v_svc_passport, 2, 'Police Verification Booked', 'Hello {party_name}, your police verification appointment is scheduled for {job_name}. - {business_name}'),
    (v_biz_id, v_svc_passport, 3, 'Passport Dispatched', 'Hello {party_name}, great news! Your passport has been dispatched. - {business_name}');

  -- 10. Demo Customers
  INSERT INTO public.customers (id, business_id, type, name, mobile, email, address) VALUES
    (v_cust1, v_biz_id, 'REGULAR', 'Rahul Sharma', '9811001001', 'rahul@demo.in', 'Sector 7, Rohini, New Delhi'),
    (v_cust2, v_biz_id, 'REGULAR', 'Anjali Gupta', '9811001002', 'anjali@demo.in', 'MG Road, New Delhi'),
    (v_cust3, v_biz_id, 'REGULAR', 'Vikram Patel', '9811001003', 'vikram@demo.in', 'Connaught Place, New Delhi'),
    (v_cust4, v_biz_id, 'WALK_IN', 'Walk-in Ramesh', '9811001004', NULL, NULL);

  -- 11. Today's Passport Job Invoice (Partial paid via UPI -> Today Income + Active Job + Customer Due)
  v_inv_id := gen_random_uuid();
  v_item_id := gen_random_uuid();
  v_rc_id := gen_random_uuid();
  v_job_id := gen_random_uuid();

  INSERT INTO public.invoices (
    id, business_id, number, fy_label, invoice_date, due_date,
    customer_id, party_name, party_mobile, subtotal, discount_type, discount_value, discount_amount,
    total, paid_amount, status, notes, created_by
  ) VALUES (
    v_inv_id, v_biz_id, 'INV-1001', v_fy, v_today, v_today + 7,
    v_cust1, 'Rahul Sharma', '9811001001', 1500.00, 'NONE', 0, 0,
    1500.00, 1000.00, 'ACTIVE', 'Passport fresh application', v_owner_member_id
  );
  INSERT INTO public.invoice_items (id, business_id, invoice_id, service_id, description, quantity, rate, amount, is_job, applicant_name)
  VALUES (v_item_id, v_biz_id, v_inv_id, v_svc_passport, 'Passport Application', 1, 1500.00, 1500.00, true, 'Rahul Sharma');
  INSERT INTO public.receipts (
    id, business_id, number, fy_label, receipt_date, customer_id, amount, mode, bank_account_id,
    reference, kind, unallocated_amount, notes, created_by
  ) VALUES (
    v_rc_id, v_biz_id, 'RC-1001', v_fy, v_today, v_cust1, 1000.00, 'UPI', v_sbi_id,
    'UPI-DEMO-101', 'INVOICE_PAYMENT', 0, 'Advance paid at counter', v_owner_member_id
  );
  INSERT INTO public.receipt_allocations (business_id, receipt_id, invoice_id, amount)
  VALUES (v_biz_id, v_rc_id, v_inv_id, 1000.00);
  INSERT INTO public.jobs (
    id, business_id, invoice_id, invoice_item_id, service_id, job_type_name,
    party_name, party_mobile, applicant_name, amount, deadline_date,
    assigned_staff_id, commission_percent, status
  ) VALUES (
    v_job_id, v_biz_id, v_inv_id, v_item_id, v_svc_passport, 'Passport Application',
    'Rahul Sharma', '9811001001', 'Rahul Sharma', 1500.00, v_today + 2,
    v_staff1_member_id, 20.00, 'IN_PROGRESS'
  );
  INSERT INTO public.job_steps (business_id, job_id, position, name, whatsapp_message, ticked, ticked_at, ticked_by) VALUES
    (v_biz_id, v_job_id, 1, 'Document Verification', 'Hello {party_name}, your documents for {job_name} ({bill_no}) have been verified. - {business_name}', true, now(), v_staff1_member_id),
    (v_biz_id, v_job_id, 2, 'Police Verification Booked', 'Hello {party_name}, your police verification appointment is scheduled for {job_name}. - {business_name}', false, NULL, NULL),
    (v_biz_id, v_job_id, 3, 'Passport Dispatched', 'Hello {party_name}, great news! Your passport has been dispatched. - {business_name}', false, NULL, NULL);
  INSERT INTO public.commission_entries (business_id, job_id, staff_id, base_amount, percent, amount, status)
  VALUES (v_biz_id, v_job_id, v_staff1_member_id, 1500.00, 20.00, 300.00, 'UPCOMING');

  -- 12. Today's Cash Invoice (Fully Paid)
  v_inv_id := gen_random_uuid();
  v_rc_id := gen_random_uuid();
  INSERT INTO public.invoices (
    id, business_id, number, fy_label, invoice_date, due_date,
    customer_id, party_name, party_mobile, subtotal, discount_type, discount_value, discount_amount,
    total, paid_amount, status, notes, created_by
  ) VALUES (
    v_inv_id, v_biz_id, 'INV-1002', v_fy, v_today, v_today,
    v_cust4, 'Walk-in Ramesh', '9811001004', 500.00, 'NONE', 0, 0,
    500.00, 500.00, 'ACTIVE', 'PAN Card + Lamination', v_staff1_member_id
  );
  INSERT INTO public.invoice_items (business_id, invoice_id, service_id, description, quantity, rate, amount, is_job) VALUES
    (v_biz_id, v_inv_id, v_svc_pan, 'PAN Card Application', 1, 250.00, 250.00, false),
    (v_biz_id, v_inv_id, v_svc_color, 'Color Printout', 25, 10.00, 250.00, false);
  INSERT INTO public.receipts (
    id, business_id, number, fy_label, receipt_date, customer_id, amount, mode,
    kind, unallocated_amount, notes, created_by
  ) VALUES (
    v_rc_id, v_biz_id, 'RC-1002', v_fy, v_today, v_cust4, 500.00, 'CASH',
    'INVOICE_PAYMENT', 0, 'Cash received', v_staff1_member_id
  );
  INSERT INTO public.receipt_allocations (business_id, receipt_id, invoice_id, amount)
  VALUES (v_biz_id, v_rc_id, v_inv_id, 500.00);

  -- 13. Yesterday Overdue Invoice (Unpaid -> shows in Dues + Yesterday/Month filters)
  v_inv_id := gen_random_uuid();
  INSERT INTO public.invoices (
    id, business_id, number, fy_label, invoice_date, due_date,
    customer_id, party_name, party_mobile, subtotal, discount_type, discount_value, discount_amount,
    total, paid_amount, status, notes, created_by
  ) VALUES (
    v_inv_id, v_biz_id, 'INV-1003', v_fy, v_yest, v_yest,
    v_cust2, 'Anjali Gupta', '9811001002', 800.00, 'NONE', 0, 0,
    800.00, 0, 'ACTIVE', 'Bulk printing', v_owner_member_id
  );
  INSERT INTO public.invoice_items (business_id, invoice_id, service_id, description, quantity, rate, amount, is_job)
  VALUES (v_biz_id, v_inv_id, v_svc_color, 'Color Printout', 80, 10.00, 800.00, false);

  -- 14. Completed Job Invoice from Earlier in Month / Last Month (Earned Commission + Historical Income)
  v_inv_id := gen_random_uuid();
  v_item_id := gen_random_uuid();
  v_rc_id := gen_random_uuid();
  v_job_id := gen_random_uuid();

  INSERT INTO public.invoices (
    id, business_id, number, fy_label, invoice_date, due_date,
    customer_id, party_name, party_mobile, subtotal, discount_type, discount_value, discount_amount,
    total, paid_amount, status, notes, created_by
  ) VALUES (
    v_inv_id, v_biz_id, 'INV-1004', public.fy_label(v_prev_month), v_prev_month, v_prev_month + 7,
    v_cust3, 'Vikram Patel', '9811001003', 1500.00, 'NONE', 0, 0,
    1500.00, 1500.00, 'ACTIVE', 'Completed passport job', v_owner_member_id
  );
  INSERT INTO public.invoice_items (id, business_id, invoice_id, service_id, description, quantity, rate, amount, is_job, applicant_name)
  VALUES (v_item_id, v_biz_id, v_inv_id, v_svc_passport, 'Passport Application', 1, 1500.00, 1500.00, true, 'Vikram Patel');
  INSERT INTO public.receipts (
    id, business_id, number, fy_label, receipt_date, customer_id, amount, mode, bank_account_id,
    reference, kind, unallocated_amount, notes, created_by
  ) VALUES (
    v_rc_id, v_biz_id, 'RC-1003', public.fy_label(v_prev_month), v_prev_month, v_cust3, 1500.00, 'BANK', v_hdfc_id,
    'NEFT-7712', 'INVOICE_PAYMENT', 0, 'Full bank transfer', v_owner_member_id
  );
  INSERT INTO public.receipt_allocations (business_id, receipt_id, invoice_id, amount)
  VALUES (v_biz_id, v_rc_id, v_inv_id, 1500.00);
  INSERT INTO public.jobs (
    id, business_id, invoice_id, invoice_item_id, service_id, job_type_name,
    party_name, party_mobile, applicant_name, amount, deadline_date,
    assigned_staff_id, commission_percent, status, completed_at
  ) VALUES (
    v_job_id, v_biz_id, v_inv_id, v_item_id, v_svc_passport, 'Passport Application',
    'Vikram Patel', '9811001003', 'Vikram Patel', 1500.00, v_prev_month + 15,
    v_staff1_member_id, 20.00, 'COMPLETED', v_prev_month::timestamptz
  );
  INSERT INTO public.job_steps (business_id, job_id, position, name, whatsapp_message, ticked, ticked_at, ticked_by) VALUES
    (v_biz_id, v_job_id, 1, 'Document Verification', 'Hello {party_name}, docs verified.', true, v_prev_month::timestamptz, v_staff1_member_id),
    (v_biz_id, v_job_id, 2, 'Police Verification Booked', 'Hello {party_name}, police booked.', true, v_prev_month::timestamptz, v_staff1_member_id),
    (v_biz_id, v_job_id, 3, 'Passport Dispatched', 'Hello {party_name}, dispatched.', true, v_prev_month::timestamptz, v_staff1_member_id);
  INSERT INTO public.commission_entries (business_id, job_id, staff_id, base_amount, percent, amount, status, earned_at)
  VALUES (v_biz_id, v_job_id, v_staff1_member_id, 1500.00, 20.00, 300.00, 'EARNED', v_prev_month::timestamptz);

  -- 15. Vendors, Vendor Bills & Payments
  INSERT INTO public.vendors (id, business_id, name, mobile) VALUES
    (v_vendor1, v_biz_id, 'Paper Wholesale Mart', '9811009901'),
    (v_vendor2, v_biz_id, 'Ink & Toner Depot', '9811009902');

  INSERT INTO public.vendor_bills (id, business_id, vendor_id, number, fy_label, bill_date, due_date, description, amount, paid_amount, status) VALUES
    (v_vb1, v_biz_id, v_vendor1, 'VB-0001', v_fy, v_today, v_today + 7, 'A4 Paper & Lamination Rolls', 3200.00, 1200.00, 'ACTIVE'),
    (v_vb2, v_biz_id, v_vendor2, 'VB-0002', v_fy, v_month_earlier, v_month_earlier + 7, 'Canon Toner Cartridges', 1800.00, 1800.00, 'ACTIVE');

  INSERT INTO public.payments (id, business_id, vendor_id, number, fy_label, payment_date, description, amount, unallocated_amount, payment_kind, mode, bank_account_id, reference)
  VALUES (v_pay1, v_biz_id, v_vendor1, 'VP-0001', v_fy, v_today, 'Part payment against VB-0001', 1200.00, 0, 'BILL_PAYMENT', 'UPI', v_sbi_id, 'UPI-VND-01');

  INSERT INTO public.vendor_payment_allocations (business_id, vendor_id, vendor_bill_id, payment_id, allocation_type, applied_date, amount)
  VALUES (v_biz_id, v_vendor1, v_vb1, v_pay1, 'PAYMENT', v_today, 1200.00);

  -- 16. Expenses
  INSERT INTO public.expenses (business_id, fy_label, expense_date, category_id, description, amount, mode, bank_account_id, payee) VALUES
    (v_biz_id, v_fy, v_today, v_cat_tea, 'Customer & Staff Refreshments', 150.00, 'CASH', NULL, 'Tea Stall'),
    (v_biz_id, v_fy, v_month_earlier, v_cat_rent, 'Shop Monthly Rent', 12000.00, 'BANK', v_sbi_id, 'Landlord'),
    (v_biz_id, v_fy, v_yest, v_cat_util, 'Electricity & Broadband', 1850.00, 'UPI', v_hdfc_id, 'BSES Power');

  -- 17. Capital Ledger (Loan + Repayment with Auto-Interest Expense)
  INSERT INTO public.loans (id, business_id, lender_name, amount, loan_date, interest_rate, notes)
  VALUES (v_loan_id, v_biz_id, 'Sharma Finance Co.', 100000.00, v_prev_month, 12.00, 'Working capital loan');

  INSERT INTO public.expenses (id, business_id, fy_label, expense_date, category_id, description, amount, mode, bank_account_id, payee)
  VALUES (v_exp_interest, v_biz_id, v_fy, v_month_earlier, v_cat_interest, 'Interest on loan from Sharma Finance Co.', 2000.00, 'BANK', v_sbi_id, 'Sharma Finance Co.');

  INSERT INTO public.loan_repayments (business_id, loan_id, repayment_date, principal, interest, mode, bank_account_id, notes)
  VALUES (v_biz_id, v_loan_id, v_month_earlier, 20000.00, 2000.00, 'BANK', v_sbi_id, 'Installment #1');

  -- 18. Staff Payout
  INSERT INTO public.expenses (id, business_id, fy_label, expense_date, category_id, description, amount, mode, bank_account_id, staff_id)
  VALUES (v_exp_salary, v_biz_id, v_fy, v_yest, v_cat_salary, 'Commission Payout to Amit Kumar', 300.00, 'UPI', v_sbi_id, v_staff1_member_id);

  INSERT INTO public.staff_payouts (business_id, staff_id, amount, payout_date, mode, notes, expense_id)
  VALUES (v_biz_id, v_staff1_member_id, 300.00, v_yest, 'UPI', 'Passport job commission payout', v_exp_salary);

  -- 19. Cash <-> Bank Transfer
  INSERT INTO public.money_transfers (business_id, transfer_date, transfer_type, from_bank_account_id, to_bank_account_id, amount, reference, notes)
  VALUES (v_biz_id, v_yest, 'CASH_TO_BANK', NULL, v_sbi_id, 3000.00, 'DEP-01', 'Counter cash deposit to SBI');

  RAISE NOTICE 'SIMPLIFY Live Demo seeded successfully! Owner: owner@simplify.com / password123 (PIN 1234) | Staff: staff@simplify.com / password123';
END $$;
