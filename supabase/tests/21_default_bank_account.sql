BEGIN;

SELECT plan(8);

-- Setup Tenant A (Owner + Staff) and Tenant B
DO $$
DECLARE
  v_owner_auth uuid := 'aaaaaaaa-0070-0001-0001-000000000001';
  v_staff_auth uuid := 'aaaaaaaa-0070-0001-0001-000000000002';
  v_b_auth     uuid := 'bbbbbbbb-0070-0001-0001-000000000001';
  v_biz_a      uuid;
  v_biz_b      uuid;
  v_bank_1     uuid;
  v_bank_2     uuid;
  v_bank_3     uuid;
  v_bank_b     uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES
    (v_owner_auth, 'owner70@simplify.local'),
    (v_staff_auth, 'staff70@simplify.local'),
    (v_b_auth, 'other70@simplify.local')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.businesses (name, owner_name, mobile)
  VALUES ('Default Bank Biz A', 'Owner A', '9800007001')
  RETURNING id INTO v_biz_a;

  INSERT INTO public.members (business_id, auth_user_id, name, mobile, role, can_login)
  VALUES
    (v_biz_a, v_owner_auth, 'Owner A', '9800007001', 'OWNER', true),
    (v_biz_a, v_staff_auth, 'Staff A', '9800007002', 'STAFF', true);

  INSERT INTO public.businesses (name, owner_name, mobile)
  VALUES ('Tenant B', 'Owner B', '9800007099')
  RETURNING id INTO v_biz_b;

  INSERT INTO public.members (business_id, auth_user_id, name, mobile, role, can_login)
  VALUES (v_biz_b, v_b_auth, 'Owner B', '9800007099', 'OWNER', true);

  -- Create Tenant B bank
  INSERT INTO public.bank_accounts (business_id, bank_name, account_name, opening_balance)
  VALUES (v_biz_b, 'ICICI Bank', 'B Account', 0)
  RETURNING id INTO v_bank_b;

  -- Test 1: Adding 1st bank to Tenant A auto-sets businesses.default_bank_account_id
  INSERT INTO public.bank_accounts (business_id, bank_name, account_name, opening_balance)
  VALUES (v_biz_a, 'HDFC Bank', 'Primary A/c', 1000)
  RETURNING id INTO v_bank_1;

  PERFORM set_config('app.test_biz_a', v_biz_a::text, true);
  PERFORM set_config('app.test_bank_1', v_bank_1::text, true);
  PERFORM set_config('app.test_bank_b', v_bank_b::text, true);
  PERFORM set_config('app.test_owner_auth', v_owner_auth::text, true);
  PERFORM set_config('app.test_staff_auth', v_staff_auth::text, true);

  -- Test 2: Adding 2nd bank keeps Bank 1 as default until Owner explicitly changes it
  INSERT INTO public.bank_accounts (business_id, bank_name, account_name, opening_balance)
  VALUES (v_biz_a, 'State Bank of India', 'Secondary A/c', 500)
  RETURNING id INTO v_bank_2;
  PERFORM set_config('app.test_bank_2', v_bank_2::text, true);

  -- Add 3rd bank as well for multi-delete verification later
  INSERT INTO public.bank_accounts (business_id, bank_name, account_name, opening_balance)
  VALUES (v_biz_a, 'Axis Bank', 'Third A/c', 200)
  RETURNING id INTO v_bank_3;
  PERFORM set_config('app.test_bank_3', v_bank_3::text, true);
END $$;

SELECT is(
  (SELECT default_bank_account_id FROM public.businesses WHERE id = current_setting('app.test_biz_a')::uuid),
  current_setting('app.test_bank_1')::uuid,
  '1. Adding a single bank automatically sets it as businesses.default_bank_account_id and retains it on adding more'
);

-- Authenticate as Owner A
SELECT set_config('request.jwt.claim.sub', current_setting('app.test_owner_auth'), true);
SELECT set_config('request.jwt.claim.role', 'authenticated', true);
SET LOCAL ROLE authenticated;

-- 2. Owner switches default bank to Bank 2 via update_business
SELECT is(
  (public.update_business(jsonb_build_object('default_bank_account_id', current_setting('app.test_bank_2')))->>'default_bank_account_id')::uuid,
  current_setting('app.test_bank_2')::uuid,
  '2. Owner can save a chosen Default Bank when multiple banks exist'
);

-- 3. Owner cannot assign a foreign tenant bank as default
DO $$
DECLARE
  v_err text := '';
BEGIN
  PERFORM public.update_business(jsonb_build_object('default_bank_account_id', current_setting('app.test_bank_b')));
EXCEPTION WHEN OTHERS THEN
  v_err := SQLERRM;
END $$;
DO $$
DECLARE
  v_err text := '';
BEGIN
  BEGIN
    PERFORM public.update_business(jsonb_build_object('default_bank_account_id', current_setting('app.test_bank_b')));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM ok(v_err = 'BANK_ACCOUNT_NOT_FOUND', '3. Cross-tenant bank_account_id in update_business is rejected (got: ' || COALESCE(v_err, '') || ')');
END $$;

-- 4. Staff cannot call update_business
SELECT set_config('request.jwt.claim.sub', current_setting('app.test_staff_auth'), true);
DO $$
DECLARE
  v_err text := '';
BEGIN
  BEGIN
    PERFORM public.update_business(jsonb_build_object('default_bank_account_id', current_setting('app.test_bank_1')));
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  PERFORM ok(v_err = 'UNAUTHORIZED', '4. STAFF role cannot change business default bank setting (got: ' || COALESCE(v_err, '') || ')');
END $$;

-- Switch back to Owner A
SELECT set_config('request.jwt.claim.sub', current_setting('app.test_owner_auth'), true);

-- 5. Soft-deleting Bank 2 when 2 other banks remain clears default_bank_account_id to NULL
SELECT public.soft_delete('bank_accounts', current_setting('app.test_bank_2')::uuid);
SELECT is(
  (SELECT default_bank_account_id FROM public.businesses WHERE id = current_setting('app.test_biz_a')::uuid),
  NULL::uuid,
  '5. Soft-deleting the saved default bank while 2+ active banks remain clears default_bank_account_id'
);

-- 6. Soft-deleting Bank 3 leaves only Bank 1 -> auto-defaults back to Bank 1!
SELECT public.soft_delete('bank_accounts', current_setting('app.test_bank_3')::uuid);
SELECT is(
  (SELECT default_bank_account_id FROM public.businesses WHERE id = current_setting('app.test_biz_a')::uuid),
  current_setting('app.test_bank_1')::uuid,
  '6. Leaving only 1 active bank automatically assigns it as default_bank_account_id'
);

-- 7. Clearing default_bank_account_id while only 1 active bank exists keeps that single bank as default
SELECT is(
  (public.update_business(jsonb_build_object('default_bank_account_id', NULL))->>'default_bank_account_id')::uuid,
  current_setting('app.test_bank_1')::uuid,
  '7. Single remaining active bank remains default even if null is passed'
);

-- 8. Soft-deleting the last remaining bank clears default_bank_account_id to NULL
SELECT public.soft_delete('bank_accounts', current_setting('app.test_bank_1')::uuid);
SELECT is(
  (SELECT default_bank_account_id FROM public.businesses WHERE id = current_setting('app.test_biz_a')::uuid),
  NULL::uuid,
  '8. Deleting the last bank clears default_bank_account_id to NULL'
);

SELECT * FROM finish();

ROLLBACK;
