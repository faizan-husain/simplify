-- ============================================================================
-- Migration 70: Owner Default Bank Account Setting + Single-Bank Auto-Default
-- ============================================================================

-- 1. Add default_bank_account_id column to public.businesses
ALTER TABLE public.businesses
  ADD COLUMN IF NOT EXISTS default_bank_account_id uuid NULL
  REFERENCES public.bank_accounts(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_businesses_default_bank
  ON public.businesses (default_bank_account_id)
  WHERE default_bank_account_id IS NOT NULL;

-- 2. Trigger helper: keep single active bank auto-defaulted, and clear stale
--    default references when a bank is deactivated or soft-deleted.
CREATE OR REPLACE FUNCTION public.sync_business_default_bank()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_active_count int;
  v_only_bank_id uuid;
  v_current_default uuid;
  v_current_valid boolean := false;
BEGIN
  v_biz_id := COALESCE(NEW.business_id, OLD.business_id);
  IF v_biz_id IS NULL THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  SELECT COUNT(*)::int, MIN(id::text)::uuid
  INTO v_active_count, v_only_bank_id
  FROM public.bank_accounts
  WHERE business_id = v_biz_id
    AND active = true
    AND deleted_at IS NULL;

  SELECT default_bank_account_id
  INTO v_current_default
  FROM public.businesses
  WHERE id = v_biz_id;

  IF v_active_count = 1 THEN
    IF v_current_default IS DISTINCT FROM v_only_bank_id THEN
      UPDATE public.businesses
      SET default_bank_account_id = v_only_bank_id
      WHERE id = v_biz_id;
    END IF;
  ELSIF v_active_count = 0 THEN
    IF v_current_default IS NOT NULL THEN
      UPDATE public.businesses
      SET default_bank_account_id = NULL
      WHERE id = v_biz_id;
    END IF;
  ELSE
    IF v_current_default IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1
        FROM public.bank_accounts
        WHERE id = v_current_default
          AND business_id = v_biz_id
          AND active = true
          AND deleted_at IS NULL
      ) INTO v_current_valid;

      IF NOT v_current_valid THEN
        UPDATE public.businesses
        SET default_bank_account_id = NULL
        WHERE id = v_biz_id;
      END IF;
    END IF;
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_bank_accounts_sync_default ON public.bank_accounts;
CREATE TRIGGER trg_bank_accounts_sync_default
AFTER INSERT OR UPDATE OF active, deleted_at OR DELETE ON public.bank_accounts
FOR EACH ROW EXECUTE FUNCTION public.sync_business_default_bank();

-- 3. Backfill: any business with exactly 1 active bank gets it as default
UPDATE public.businesses b
SET default_bank_account_id = sub.only_bank_id
FROM (
  SELECT business_id, MIN(id::text)::uuid AS only_bank_id
  FROM public.bank_accounts
  WHERE active = true
    AND deleted_at IS NULL
  GROUP BY business_id
  HAVING COUNT(*) = 1
) sub
WHERE b.id = sub.business_id
  AND b.deleted_at IS NULL
  AND b.default_bank_account_id IS NULL;

-- 4. Upgrade update_business(payload jsonb) to support default_bank_account_id
CREATE OR REPLACE FUNCTION public.update_business(payload jsonb)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_member_id uuid;
  v_updated public.businesses%ROWTYPE;
  v_has_default_bank boolean := false;
  v_raw_bank text;
  v_default_bank_id uuid;
  v_active_count int;
  v_only_bank_id uuid;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_member_id := (SELECT app.current_member_id());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  v_has_default_bank := payload ? 'default_bank_account_id';
  IF v_has_default_bank THEN
    v_raw_bank := NULLIF(TRIM(COALESCE(payload->>'default_bank_account_id', '')), '');

    SELECT COUNT(*)::int, MIN(id::text)::uuid
    INTO v_active_count, v_only_bank_id
    FROM public.bank_accounts
    WHERE business_id = v_biz_id
      AND active = true
      AND deleted_at IS NULL;

    IF v_raw_bank IS NULL THEN
      IF v_active_count = 1 THEN
        v_default_bank_id := v_only_bank_id;
      ELSE
        v_default_bank_id := NULL;
      END IF;
    ELSE
      BEGIN
        v_default_bank_id := v_raw_bank::uuid;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'BANK_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0001';
      END;

      PERFORM 1
      FROM public.bank_accounts
      WHERE id = v_default_bank_id
        AND business_id = v_biz_id
        AND active = true
        AND deleted_at IS NULL;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'BANK_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  UPDATE public.businesses
  SET
    name = COALESCE(payload->>'name', name),
    owner_name = COALESCE(payload->>'owner_name', owner_name),
    mobile = COALESCE(payload->>'mobile', mobile),
    whatsapp = COALESCE(payload->>'whatsapp', whatsapp),
    email = COALESCE(payload->>'email', email),
    address = COALESCE(payload->>'address', address),
    logo_path = COALESCE(payload->>'logo_path', logo_path),
    business_type = COALESCE(payload->>'business_type', business_type),
    upi_id = COALESCE(payload->>'upi_id', upi_id),
    invoice_prefix = COALESCE(payload->>'invoice_prefix', invoice_prefix),
    invoice_start_number = COALESCE((payload->>'invoice_start_number')::int, invoice_start_number),
    numbering_mode = COALESCE(payload->>'numbering_mode', numbering_mode),
    default_terms_days = COALESCE((payload->>'default_terms_days')::int, default_terms_days),
    default_notes = COALESCE(payload->>'default_notes', default_notes),
    footer_text = COALESCE(payload->>'footer_text', footer_text),
    thermal_width = COALESCE((payload->>'thermal_width')::int, thermal_width),
    receipt_header = COALESCE(payload->>'receipt_header', receipt_header),
    receipt_footer = COALESCE(payload->>'receipt_footer', receipt_footer),
    job_management_enabled = COALESCE((payload->>'job_management_enabled')::boolean, job_management_enabled),
    yellow_days = COALESCE((payload->>'yellow_days')::int, yellow_days),
    red_days = COALESCE((payload->>'red_days')::int, red_days),
    timezone = COALESCE(payload->>'timezone', timezone),
    default_bank_account_id = CASE
      WHEN v_has_default_bank THEN v_default_bank_id
      ELSE default_bank_account_id
    END
  WHERE id = v_biz_id
  RETURNING * INTO v_updated;

  -- Also keep the owner member's name in sync with owner_name
  IF payload ? 'owner_name' AND COALESCE(payload->>'owner_name', '') <> '' THEN
    UPDATE public.members
    SET name = payload->>'owner_name'
    WHERE id = v_member_id;
  END IF;

  RETURN to_jsonb(v_updated);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.update_business(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_business(jsonb) TO authenticated;

-- 5. Fix soft_delete('bank_accounts', ...) reference checks (money_transfers uses
--    from_bank_account_id/to_bank_account_id, and bank staff payouts link via expenses)
CREATE OR REPLACE FUNCTION public.soft_delete(
  p_table text,
  p_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_allowed boolean := false;
  v_has_records boolean;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_table NOT IN (
    'customers', 'services', 'job_type_steps', 'vendors', 'payments',
    'expense_categories', 'expenses', 'loans', 'receipts', 'money_transfers', 'bank_accounts', 'whatsapp_templates'
  ) THEN
    RAISE EXCEPTION 'INVALID_TABLE' USING ERRCODE = 'P0001';
  END IF;

  IF v_role = 'OWNER' THEN
    v_allowed := true;
  ELSIF v_role = 'ACCOUNTANT' THEN
    IF p_table IN ('customers', 'vendors', 'payments', 'expenses', 'loans', 'money_transfers') THEN
      v_allowed := true;
    END IF;
  END IF;

  IF NOT v_allowed THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_table = 'customers' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.invoices WHERE customer_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'CUSTOMER_HAS_INVOICES' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'vendors' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.vendor_bills WHERE vendor_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'VENDOR_HAS_BILLS' USING ERRCODE = 'P0001';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.payments WHERE vendor_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'VENDOR_HAS_PAYMENTS' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'payments' THEN
    PERFORM public.delete_vendor_payment(p_id);
    RETURN jsonb_build_object('success', true);
  END IF;

  IF p_table = 'bank_accounts' THEN
    SELECT (
      EXISTS (SELECT 1 FROM public.receipts WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.payments WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.expenses WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.loan_repayments WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.money_transfers WHERE (from_bank_account_id = p_id OR to_bank_account_id = p_id) AND business_id = v_biz_id AND deleted_at IS NULL)
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'BANK_HAS_TRANSACTIONS' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'expense_categories' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.expense_categories WHERE id = p_id AND system = true
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'SYSTEM_CATEGORY_CANNOT_BE_DELETED' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'expenses' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.expenses
      WHERE id = p_id AND business_id = v_biz_id AND (loan_repayment_id IS NOT NULL OR staff_id IS NOT NULL)
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'SYSTEM_EXPENSE_READ_ONLY' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  EXECUTE format(
    'UPDATE public.%I SET deleted_at = now(), deleted_by = %L WHERE id = %L AND business_id = %L AND deleted_at IS NULL',
    p_table, v_member_id, p_id, v_biz_id
  );

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.soft_delete(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.soft_delete(text, uuid) TO authenticated;
