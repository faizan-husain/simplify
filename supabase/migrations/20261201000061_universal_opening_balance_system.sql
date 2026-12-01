-- Migration 61: Universal Opening Balance Entry System (Manual + Automatic + Financial Year Rollover)
-- Ensures every financial account (Cash in Hand and every Bank Account) ALWAYS has an explicit,
-- non-operational OPENING_BALANCE entry per Financial Year, backed by DB-level uniqueness constraints,
-- audit history, concurrency-safe idempotent FY rollover, and exact accounting reconciliation.

-- ============================================================================
-- 1. Schema Extensions & New Tables
-- ============================================================================

ALTER TABLE public.businesses
  ADD COLUMN IF NOT EXISTS opening_cash_date date,
  ADD COLUMN IF NOT EXISTS opening_cash_notes text;

ALTER TABLE public.bank_accounts
  ADD COLUMN IF NOT EXISTS opening_balance_date date,
  ADD COLUMN IF NOT EXISTS opening_balance_notes text;

CREATE TABLE IF NOT EXISTS public.opening_balance_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT (app.current_business_id()) REFERENCES public.businesses(id) ON DELETE CASCADE,
  account_type text NOT NULL CHECK (account_type IN ('CASH', 'BANK')),
  bank_account_id uuid NULL REFERENCES public.bank_accounts(id) ON DELETE CASCADE,
  fy_label text NOT NULL,
  effective_date date NOT NULL,
  amount numeric(14,2) NOT NULL DEFAULT 0.00,
  entry_source text NOT NULL DEFAULT 'MANUAL' CHECK (entry_source IN ('MANUAL', 'AUTO_FY_ROLLOVER')),
  reference text,
  notes text,
  previous_fy_label text,
  previous_closing_balance numeric(14,2),
  revision int NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid,
  deleted_at timestamptz,
  deleted_by uuid,
  CONSTRAINT chk_opening_entry_account_match CHECK (
    (account_type = 'CASH' AND bank_account_id IS NULL) OR
    (account_type = 'BANK' AND bank_account_id IS NOT NULL)
  )
);

-- DB-level unique constraints: exactly one active opening balance entry per account per FY
CREATE UNIQUE INDEX IF NOT EXISTS uq_opening_bal_cash_fy
  ON public.opening_balance_entries (business_id, fy_label)
  WHERE account_type = 'CASH' AND deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_opening_bal_bank_fy
  ON public.opening_balance_entries (business_id, bank_account_id, fy_label)
  WHERE account_type = 'BANK' AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_opening_bal_biz_fy
  ON public.opening_balance_entries (business_id, fy_label);

CREATE INDEX IF NOT EXISTS idx_opening_bal_bank
  ON public.opening_balance_entries (business_id, bank_account_id);

CREATE INDEX IF NOT EXISTS idx_opening_bal_eff_date
  ON public.opening_balance_entries (business_id, effective_date);

CREATE OR REPLACE TRIGGER trg_opening_balance_entries_audit
BEFORE INSERT OR UPDATE ON public.opening_balance_entries
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

ALTER TABLE public.opening_balance_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.opening_balance_entries FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS opening_balance_entries_select_policy ON public.opening_balance_entries;
CREATE POLICY opening_balance_entries_select_policy ON public.opening_balance_entries
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) = 'OWNER'
    AND deleted_at IS NULL
  );

-- Audit log table for controlled opening balance changes & rollovers
CREATE TABLE IF NOT EXISTS public.opening_balance_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL REFERENCES public.businesses(id) ON DELETE CASCADE,
  opening_balance_entry_id uuid NOT NULL REFERENCES public.opening_balance_entries(id) ON DELETE CASCADE,
  account_type text NOT NULL CHECK (account_type IN ('CASH', 'BANK')),
  bank_account_id uuid NULL REFERENCES public.bank_accounts(id) ON DELETE CASCADE,
  fy_label text NOT NULL,
  action text NOT NULL CHECK (action IN ('CREATED', 'UPDATED', 'AUTO_ROLLOVER')),
  previous_amount numeric(14,2),
  new_amount numeric(14,2) NOT NULL,
  previous_effective_date date,
  new_effective_date date NOT NULL,
  reason text,
  changed_by uuid,
  changed_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_ob_audit_biz_entry
  ON public.opening_balance_audit_logs (business_id, opening_balance_entry_id);

ALTER TABLE public.opening_balance_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.opening_balance_audit_logs FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS opening_balance_audit_logs_select_policy ON public.opening_balance_audit_logs;
CREATE POLICY opening_balance_audit_logs_select_policy ON public.opening_balance_audit_logs
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) = 'OWNER'
  );


-- ============================================================================
-- 2. Private Schema Helpers (FY boundaries + Shared Account Flow Calculator)
-- ============================================================================

CREATE OR REPLACE FUNCTION app.fy_start_date(p_fy text)
RETURNS date AS $$
DECLARE
  v_start_year int;
BEGIN
  v_start_year := split_part(p_fy, '-', 1)::int;
  RETURN make_date(v_start_year, 4, 1);
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION app.fy_end_date(p_fy text)
RETURNS date AS $$
DECLARE
  v_start_year int;
BEGIN
  v_start_year := split_part(p_fy, '-', 1)::int;
  RETURN make_date(v_start_year + 1, 3, 31);
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION app.next_fy_label(p_fy text)
RETURNS text AS $$
DECLARE
  v_start_year int;
BEGIN
  v_start_year := split_part(p_fy, '-', 1)::int + 1;
  RETURN v_start_year::text || '-' || LPAD(((v_start_year + 1) % 100)::text, 2, '0');
END;
$$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION app.prev_fy_label(p_fy text)
RETURNS text AS $$
DECLARE
  v_start_year int;
BEGIN
  v_start_year := split_part(p_fy, '-', 1)::int - 1;
  RETURN v_start_year::text || '-' || LPAD(((v_start_year + 1) % 100)::text, 2, '0');
END;
$$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Authoritative single-source-of-truth cash/bank period inflow & outflow calculation.
-- Prevents double counting loan interest (already recorded in expenses when created by record_loan_repayment)
-- and maintains exact parity across cash_bank_summary, bank_ledger, cash_ledger, and FY rollover.
CREATE OR REPLACE FUNCTION app.account_period_flows(
  p_biz_id uuid,
  p_account_type text,
  p_bank_id uuid,
  p_from_date date,
  p_to_date date
)
RETURNS TABLE(total_in numeric(14,2), total_out numeric(14,2)) AS $$
DECLARE
  v_in numeric(14,2) := 0;
  v_out numeric(14,2) := 0;
  v_active_bank_count int := 0;
BEGIN
  IF p_account_type = 'CASH' THEN
    SELECT
      COALESCE((
        SELECT SUM(r.amount)
        FROM public.receipts r
        WHERE r.business_id = p_biz_id
          AND r.deleted_at IS NULL
          AND r.mode = 'CASH'
          AND (p_from_date IS NULL OR r.receipt_date >= p_from_date)
          AND (p_to_date IS NULL OR r.receipt_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(mt.amount)
        FROM public.money_transfers mt
        WHERE mt.business_id = p_biz_id
          AND mt.deleted_at IS NULL
          AND mt.transfer_type = 'BANK_TO_CASH'
          AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
          AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
      ), 0)
    INTO v_in;

    SELECT
      COALESCE((
        SELECT SUM(p.amount)
        FROM public.payments p
        WHERE p.business_id = p_biz_id
          AND p.deleted_at IS NULL
          AND p.mode = 'CASH'
          AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
          AND (p_to_date IS NULL OR p.payment_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(e.amount)
        FROM public.expenses e
        WHERE e.business_id = p_biz_id
          AND e.deleted_at IS NULL
          AND e.mode = 'CASH'
          AND (p_from_date IS NULL OR e.expense_date >= p_from_date)
          AND (p_to_date IS NULL OR e.expense_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(
          lr.principal +
          CASE
            WHEN lr.interest > 0 AND NOT EXISTS (
              SELECT 1 FROM public.expenses e
              WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL
            ) THEN lr.interest
            ELSE 0
          END
        )
        FROM public.loan_repayments lr
        JOIN public.loans l ON l.id = lr.loan_id
        WHERE l.business_id = p_biz_id
          AND lr.deleted_at IS NULL
          AND lr.mode = 'CASH'
          AND (p_from_date IS NULL OR lr.repayment_date >= p_from_date)
          AND (p_to_date IS NULL OR lr.repayment_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(mt.amount)
        FROM public.money_transfers mt
        WHERE mt.business_id = p_biz_id
          AND mt.deleted_at IS NULL
          AND mt.transfer_type = 'CASH_TO_BANK'
          AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
          AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
      ), 0)
    INTO v_out;

  ELSE
    SELECT COUNT(*) INTO v_active_bank_count
    FROM public.bank_accounts
    WHERE business_id = p_biz_id AND deleted_at IS NULL;

    SELECT
      COALESCE((
        SELECT SUM(r.amount)
        FROM public.receipts r
        WHERE r.business_id = p_biz_id
          AND r.deleted_at IS NULL
          AND (
            r.bank_account_id = p_bank_id
            OR (r.bank_account_id IS NULL AND r.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)
          )
          AND (p_from_date IS NULL OR r.receipt_date >= p_from_date)
          AND (p_to_date IS NULL OR r.receipt_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(mt.amount)
        FROM public.money_transfers mt
        WHERE mt.business_id = p_biz_id
          AND mt.deleted_at IS NULL
          AND mt.to_bank_account_id = p_bank_id
          AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
          AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
      ), 0)
    INTO v_in;

    SELECT
      COALESCE((
        SELECT SUM(p.amount)
        FROM public.payments p
        WHERE p.business_id = p_biz_id
          AND p.deleted_at IS NULL
          AND (
            p.bank_account_id = p_bank_id
            OR (p.bank_account_id IS NULL AND p.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)
          )
          AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
          AND (p_to_date IS NULL OR p.payment_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(e.amount)
        FROM public.expenses e
        WHERE e.business_id = p_biz_id
          AND e.deleted_at IS NULL
          AND (
            e.bank_account_id = p_bank_id
            OR (e.bank_account_id IS NULL AND e.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)
          )
          AND (p_from_date IS NULL OR e.expense_date >= p_from_date)
          AND (p_to_date IS NULL OR e.expense_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(
          lr.principal +
          CASE
            WHEN lr.interest > 0 AND NOT EXISTS (
              SELECT 1 FROM public.expenses e
              WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL
            ) THEN lr.interest
            ELSE 0
          END
        )
        FROM public.loan_repayments lr
        JOIN public.loans l ON l.id = lr.loan_id
        WHERE l.business_id = p_biz_id
          AND lr.deleted_at IS NULL
          AND (
            lr.bank_account_id = p_bank_id
            OR (lr.bank_account_id IS NULL AND lr.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)
          )
          AND (p_from_date IS NULL OR lr.repayment_date >= p_from_date)
          AND (p_to_date IS NULL OR lr.repayment_date <= p_to_date)
      ), 0)
      +
      COALESCE((
        SELECT SUM(mt.amount)
        FROM public.money_transfers mt
        WHERE mt.business_id = p_biz_id
          AND mt.deleted_at IS NULL
          AND mt.from_bank_account_id = p_bank_id
          AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
          AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
      ), 0)
    INTO v_out;
  END IF;

  RETURN QUERY SELECT ROUND(COALESCE(v_in, 0), 2), ROUND(COALESCE(v_out, 0), 2);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '';


-- ============================================================================
-- 3. Idempotent Financial Year Rollover & Cascade Engines
-- ============================================================================

CREATE OR REPLACE FUNCTION app.ensure_fy_rollover(
  p_biz_id uuid,
  p_target_fy text
)
RETURNS jsonb AS $$
DECLARE
  v_biz public.businesses%ROWTYPE;
  v_earliest_fy text;
  v_curr_fy text;
  v_next_fy text;
  v_prev_start date;
  v_prev_end date;
  v_next_start date;
  v_hop int := 0;

  v_prev_entry public.opening_balance_entries%ROWTYPE;
  v_existing_next public.opening_balance_entries%ROWTYPE;
  v_in numeric(14,2);
  v_out numeric(14,2);
  v_closing numeric(14,2);
  v_new_id uuid;
  v_ba record;
  v_created_count int := 0;
  v_updated_count int := 0;
  v_cash_exists boolean;
  v_bank_exists boolean;
BEGIN
  IF p_biz_id IS NULL OR p_target_fy IS NULL OR p_target_fy !~ '^\d{4}-\d{2}$' THEN
    RETURN jsonb_build_object('created_count', 0, 'updated_count', 0);
  END IF;

  -- Serialize concurrent rollover requests for this business
  PERFORM pg_advisory_xact_lock(hashtext('fy_rollover:' || p_biz_id::text));

  SELECT * INTO v_biz FROM public.businesses WHERE id = p_biz_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('created_count', 0, 'updated_count', 0);
  END IF;

  -- Determine earliest FY where this business had an opening balance entry or creation date
  SELECT MIN(fy) INTO v_earliest_fy
  FROM (
    SELECT fy_label AS fy
    FROM public.opening_balance_entries
    WHERE business_id = p_biz_id AND deleted_at IS NULL
    UNION ALL
    SELECT public.fy_label(COALESCE(v_biz.opening_cash_date, (v_biz.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date))
    UNION ALL
    SELECT public.fy_label(COALESCE(ba.opening_balance_date, (ba.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date))
    FROM public.bank_accounts ba
    WHERE ba.business_id = p_biz_id AND ba.deleted_at IS NULL
    UNION ALL
    SELECT public.fy_label(MIN(receipt_date)) FROM public.receipts WHERE business_id = p_biz_id AND deleted_at IS NULL
    UNION ALL
    SELECT public.fy_label(MIN(payment_date)) FROM public.payments WHERE business_id = p_biz_id AND deleted_at IS NULL
    UNION ALL
    SELECT public.fy_label(MIN(expense_date)) FROM public.expenses WHERE business_id = p_biz_id AND deleted_at IS NULL
    UNION ALL
    SELECT public.fy_label(MIN(transfer_date)) FROM public.money_transfers WHERE business_id = p_biz_id AND deleted_at IS NULL
  ) all_fys
  WHERE fy IS NOT NULL;

  IF v_earliest_fy IS NULL OR v_earliest_fy >= p_target_fy THEN
    RETURN jsonb_build_object('target_fy', p_target_fy, 'created_count', 0, 'updated_count', 0);
  END IF;

  v_curr_fy := v_earliest_fy;
  WHILE v_curr_fy < p_target_fy AND v_hop < 25 LOOP
    v_hop := v_hop + 1;
    v_next_fy := app.next_fy_label(v_curr_fy);
    v_prev_start := app.fy_start_date(v_curr_fy);
    v_prev_end := app.fy_end_date(v_curr_fy);
    v_next_start := app.fy_start_date(v_next_fy);

    -- ------------------------------------------------------------------------
    -- A. CASH IN HAND ROLLOVER (curr_fy -> next_fy)
    -- ------------------------------------------------------------------------
    SELECT * INTO v_prev_entry
    FROM public.opening_balance_entries
    WHERE business_id = p_biz_id
      AND account_type = 'CASH'
      AND fy_label = v_curr_fy
      AND deleted_at IS NULL;

    v_cash_exists := FOUND OR (
      COALESCE(v_biz.opening_cash_date, (v_biz.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date) <= v_prev_end
    );

    IF v_cash_exists THEN
      -- Ensure curr_fy has a cash entry if business already existed in curr_fy
      IF v_prev_entry.id IS NULL THEN
        INSERT INTO public.opening_balance_entries (
          business_id, account_type, bank_account_id, fy_label, effective_date,
          amount, entry_source, notes, created_by, updated_by
        ) VALUES (
          p_biz_id, 'CASH', NULL, v_curr_fy,
          COALESCE(v_biz.opening_cash_date, GREATEST(v_prev_start, (v_biz.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date)),
          COALESCE(v_biz.opening_cash_balance, 0.00),
          'MANUAL',
          COALESCE(NULLIF(TRIM(v_biz.opening_cash_notes), ''), 'Initial Cash Opening Balance'),
          v_biz.created_by, v_biz.created_by
        )
        ON CONFLICT (business_id, fy_label) WHERE account_type = 'CASH' AND deleted_at IS NULL
        DO NOTHING
        RETURNING * INTO v_prev_entry;

        IF v_prev_entry.id IS NULL THEN
          SELECT * INTO v_prev_entry
          FROM public.opening_balance_entries
          WHERE business_id = p_biz_id AND account_type = 'CASH' AND fy_label = v_curr_fy AND deleted_at IS NULL;
        ELSE
          v_created_count := v_created_count + 1;
          INSERT INTO public.opening_balance_audit_logs (
            business_id, opening_balance_entry_id, account_type, bank_account_id,
            fy_label, action, previous_amount, new_amount, previous_effective_date,
            new_effective_date, reason, changed_by
          ) VALUES (
            p_biz_id, v_prev_entry.id, 'CASH', NULL, v_curr_fy, 'CREATED',
            NULL, v_prev_entry.amount, NULL, v_prev_entry.effective_date,
            'Automatic initial Cash opening entry', v_biz.created_by
          );
        END IF;
      END IF;

      SELECT total_in, total_out INTO v_in, v_out
      FROM app.account_period_flows(p_biz_id, 'CASH', NULL, v_prev_start, v_prev_end);

      v_closing := ROUND(COALESCE(v_prev_entry.amount, 0.00) + v_in - v_out, 2);

      SELECT * INTO v_existing_next
      FROM public.opening_balance_entries
      WHERE business_id = p_biz_id
        AND account_type = 'CASH'
        AND fy_label = v_next_fy
        AND deleted_at IS NULL
      FOR UPDATE;

      IF NOT FOUND THEN
        INSERT INTO public.opening_balance_entries (
          business_id, account_type, bank_account_id, fy_label, effective_date,
          amount, entry_source, previous_fy_label, previous_closing_balance,
          notes, created_by, updated_by
        ) VALUES (
          p_biz_id, 'CASH', NULL, v_next_fy, v_next_start,
          v_closing, 'AUTO_FY_ROLLOVER', v_curr_fy, v_closing,
          'Carried forward from FY ' || v_curr_fy || ' closing balance',
          NULL, NULL
        )
        ON CONFLICT (business_id, fy_label) WHERE account_type = 'CASH' AND deleted_at IS NULL
        DO NOTHING
        RETURNING id INTO v_new_id;

        IF v_new_id IS NOT NULL THEN
          v_created_count := v_created_count + 1;
          INSERT INTO public.opening_balance_audit_logs (
            business_id, opening_balance_entry_id, account_type, bank_account_id,
            fy_label, action, previous_amount, new_amount, previous_effective_date,
            new_effective_date, reason, changed_by
          ) VALUES (
            p_biz_id, v_new_id, 'CASH', NULL, v_next_fy, 'AUTO_ROLLOVER',
            NULL, v_closing, NULL, v_next_start,
            'Automatic FY rollover from ' || v_curr_fy, app.current_member_id()
          );
        END IF;
      ELSIF v_existing_next.entry_source = 'AUTO_FY_ROLLOVER'
        AND (v_existing_next.amount IS DISTINCT FROM v_closing OR v_existing_next.previous_closing_balance IS DISTINCT FROM v_closing) THEN
        UPDATE public.opening_balance_entries
        SET amount = v_closing,
            previous_fy_label = v_curr_fy,
            previous_closing_balance = v_closing,
            revision = revision + 1,
            updated_at = now()
        WHERE id = v_existing_next.id;

        v_updated_count := v_updated_count + 1;
        INSERT INTO public.opening_balance_audit_logs (
          business_id, opening_balance_entry_id, account_type, bank_account_id,
          fy_label, action, previous_amount, new_amount, previous_effective_date,
          new_effective_date, reason, changed_by
        ) VALUES (
          p_biz_id, v_existing_next.id, 'CASH', NULL, v_next_fy, 'AUTO_ROLLOVER',
          v_existing_next.amount, v_closing, v_existing_next.effective_date, v_existing_next.effective_date,
          'Reconciled FY ' || v_curr_fy || ' closing carry-forward', app.current_member_id()
        );
      END IF;
    END IF;

    -- ------------------------------------------------------------------------
    -- B. EVERY ACTIVE BANK ACCOUNT ROLLOVER (curr_fy -> next_fy)
    -- ------------------------------------------------------------------------
    FOR v_ba IN
      SELECT * FROM public.bank_accounts
      WHERE business_id = p_biz_id AND deleted_at IS NULL
      ORDER BY created_at ASC
    LOOP
      SELECT * INTO v_prev_entry
      FROM public.opening_balance_entries
      WHERE business_id = p_biz_id
        AND account_type = 'BANK'
        AND bank_account_id = v_ba.id
        AND fy_label = v_curr_fy
        AND deleted_at IS NULL;

      v_bank_exists := FOUND OR (
        COALESCE(v_ba.opening_balance_date, (v_ba.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date) <= v_prev_end
      );

      IF v_bank_exists THEN
        IF v_prev_entry.id IS NULL THEN
          INSERT INTO public.opening_balance_entries (
            business_id, account_type, bank_account_id, fy_label, effective_date,
            amount, entry_source, notes, created_by, updated_by
          ) VALUES (
            p_biz_id, 'BANK', v_ba.id, v_curr_fy,
            COALESCE(v_ba.opening_balance_date, (v_ba.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date),
            COALESCE(v_ba.opening_balance, 0.00),
            'MANUAL',
            COALESCE(NULLIF(TRIM(v_ba.opening_balance_notes), ''), 'Initial Bank Opening Balance'),
            v_ba.created_by, v_ba.created_by
          )
          ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
          DO NOTHING
          RETURNING * INTO v_prev_entry;

          IF v_prev_entry.id IS NULL THEN
            SELECT * INTO v_prev_entry
            FROM public.opening_balance_entries
            WHERE business_id = p_biz_id AND account_type = 'BANK' AND bank_account_id = v_ba.id AND fy_label = v_curr_fy AND deleted_at IS NULL;
          ELSE
            v_created_count := v_created_count + 1;
            INSERT INTO public.opening_balance_audit_logs (
              business_id, opening_balance_entry_id, account_type, bank_account_id,
              fy_label, action, previous_amount, new_amount, previous_effective_date,
              new_effective_date, reason, changed_by
            ) VALUES (
              p_biz_id, v_prev_entry.id, 'BANK', v_ba.id, v_curr_fy, 'CREATED',
              NULL, v_prev_entry.amount, NULL, v_prev_entry.effective_date,
              'Automatic initial Bank opening entry', v_ba.created_by
            );
          END IF;
        END IF;

        SELECT total_in, total_out INTO v_in, v_out
        FROM app.account_period_flows(p_biz_id, 'BANK', v_ba.id, v_prev_start, v_prev_end);

        v_closing := ROUND(COALESCE(v_prev_entry.amount, 0.00) + v_in - v_out, 2);

        SELECT * INTO v_existing_next
        FROM public.opening_balance_entries
        WHERE business_id = p_biz_id
          AND account_type = 'BANK'
          AND bank_account_id = v_ba.id
          AND fy_label = v_next_fy
          AND deleted_at IS NULL
        FOR UPDATE;

        IF NOT FOUND THEN
          INSERT INTO public.opening_balance_entries (
            business_id, account_type, bank_account_id, fy_label, effective_date,
            amount, entry_source, previous_fy_label, previous_closing_balance,
            notes, created_by, updated_by
          ) VALUES (
            p_biz_id, 'BANK', v_ba.id, v_next_fy, v_next_start,
            v_closing, 'AUTO_FY_ROLLOVER', v_curr_fy, v_closing,
            'Carried forward from FY ' || v_curr_fy || ' closing balance',
            NULL, NULL
          )
          ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
          DO NOTHING
          RETURNING id INTO v_new_id;

          IF v_new_id IS NOT NULL THEN
            v_created_count := v_created_count + 1;
            INSERT INTO public.opening_balance_audit_logs (
              business_id, opening_balance_entry_id, account_type, bank_account_id,
              fy_label, action, previous_amount, new_amount, previous_effective_date,
              new_effective_date, reason, changed_by
            ) VALUES (
              p_biz_id, v_new_id, 'BANK', v_ba.id, v_next_fy, 'AUTO_ROLLOVER',
              NULL, v_closing, NULL, v_next_start,
              'Automatic FY rollover from ' || v_curr_fy, app.current_member_id()
            );
          END IF;
        ELSIF v_existing_next.entry_source = 'AUTO_FY_ROLLOVER'
          AND (v_existing_next.amount IS DISTINCT FROM v_closing OR v_existing_next.previous_closing_balance IS DISTINCT FROM v_closing) THEN
          UPDATE public.opening_balance_entries
          SET amount = v_closing,
              previous_fy_label = v_curr_fy,
              previous_closing_balance = v_closing,
              revision = revision + 1,
              updated_at = now()
          WHERE id = v_existing_next.id;

          v_updated_count := v_updated_count + 1;
          INSERT INTO public.opening_balance_audit_logs (
            business_id, opening_balance_entry_id, account_type, bank_account_id,
            fy_label, action, previous_amount, new_amount, previous_effective_date,
            new_effective_date, reason, changed_by
          ) VALUES (
            p_biz_id, v_existing_next.id, 'BANK', v_ba.id, v_next_fy, 'AUTO_ROLLOVER',
            v_existing_next.amount, v_closing, v_existing_next.effective_date, v_existing_next.effective_date,
            'Reconciled FY ' || v_curr_fy || ' closing carry-forward', app.current_member_id()
          );
        END IF;
      END IF;
    END LOOP;

    v_curr_fy := v_next_fy;
  END LOOP;

  RETURN jsonb_build_object(
    'target_fy', p_target_fy,
    'created_count', v_created_count,
    'updated_count', v_updated_count
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

-- Public RPC for manual or UI-triggered idempotent rollover
CREATE OR REPLACE FUNCTION public.run_fy_rollover(p_target_fy text DEFAULT NULL)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_fy text;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501';
  END IF;

  v_fy := COALESCE(NULLIF(TRIM(p_target_fy), ''), public.fy_label((SELECT app.today())));
  IF v_fy !~ '^\d{4}-\d{2}$' THEN
    RAISE EXCEPTION 'INVALID_FY_LABEL' USING ERRCODE = 'P0001';
  END IF;

  RETURN app.ensure_fy_rollover(v_biz_id, v_fy);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.run_fy_rollover(text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.run_fy_rollover(text) TO authenticated;

-- Scheduled nightly rollover for all active businesses
CREATE OR REPLACE FUNCTION public.run_all_businesses_fy_rollover()
RETURNS jsonb AS $$
DECLARE
  v_biz record;
  v_fy text;
  v_res jsonb;
  v_total_created int := 0;
  v_total_updated int := 0;
BEGIN
  FOR v_biz IN
    SELECT id, timezone FROM public.businesses WHERE deleted_at IS NULL
  LOOP
    v_fy := public.fy_label((now() AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date);
    v_res := app.ensure_fy_rollover(v_biz.id, v_fy);
    v_total_created := v_total_created + COALESCE((v_res->>'created_count')::int, 0);
    v_total_updated := v_total_updated + COALESCE((v_res->>'updated_count')::int, 0);
  END LOOP;

  RETURN jsonb_build_object(
    'created_count', v_total_created,
    'updated_count', v_total_updated
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.run_all_businesses_fy_rollover() FROM anon, public, authenticated;
GRANT EXECUTE ON FUNCTION public.run_all_businesses_fy_rollover() TO service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    BEGIN
      PERFORM cron.schedule('daily-fy-opening-balance-rollover', '5 0 * * *', 'SELECT public.run_all_businesses_fy_rollover()');
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END IF;
END $$;


-- Helper: Cascade subsequent AUTO_FY_ROLLOVER entries whenever an earlier opening balance is corrected
CREATE OR REPLACE FUNCTION app.cascade_rollovers_from(
  p_biz_id uuid,
  p_start_fy text
)
RETURNS void AS $$
DECLARE
  v_max_fy text;
BEGIN
  SELECT MAX(fy_label) INTO v_max_fy
  FROM public.opening_balance_entries
  WHERE business_id = p_biz_id AND deleted_at IS NULL;

  IF v_max_fy IS NOT NULL AND v_max_fy > p_start_fy THEN
    PERFORM app.ensure_fy_rollover(p_biz_id, v_max_fy);
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';


-- ============================================================================
-- 4. Automatic Triggers on bank_accounts & businesses (covers direct SQL & RPCs)
-- ============================================================================

CREATE OR REPLACE FUNCTION app.sync_bank_opening_balance_trigger()
RETURNS trigger AS $$
DECLARE
  v_eff_date date;
  v_fy text;
  v_existing public.opening_balance_entries%ROWTYPE;
  v_new_id uuid;
  v_tz text;
BEGIN
  IF current_setting('app.skip_opening_balance_trigger', true) = 'true' THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(timezone, 'Asia/Kolkata') INTO v_tz
  FROM public.businesses WHERE id = NEW.business_id;

  IF TG_OP = 'INSERT' THEN
    v_eff_date := COALESCE(NEW.opening_balance_date, (NEW.created_at AT TIME ZONE COALESCE(v_tz, 'Asia/Kolkata'))::date, CURRENT_DATE);
    v_fy := public.fy_label(v_eff_date);

    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date,
      amount, entry_source, notes, created_by, updated_by
    ) VALUES (
      NEW.business_id, 'BANK', NEW.id, v_fy, v_eff_date,
      ROUND(COALESCE(NEW.opening_balance, 0.00), 2), 'MANUAL',
      COALESCE(NULLIF(TRIM(NEW.opening_balance_notes), ''), 'Initial Bank Opening Balance'),
      COALESCE(NEW.created_by, app.current_member_id()),
      COALESCE(NEW.updated_by, app.current_member_id())
    )
    ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
    DO NOTHING
    RETURNING id INTO v_new_id;

    IF v_new_id IS NOT NULL THEN
      INSERT INTO public.opening_balance_audit_logs (
        business_id, opening_balance_entry_id, account_type, bank_account_id,
        fy_label, action, previous_amount, new_amount, previous_effective_date,
        new_effective_date, reason, changed_by
      ) VALUES (
        NEW.business_id, v_new_id, 'BANK', NEW.id, v_fy, 'CREATED',
        NULL, ROUND(COALESCE(NEW.opening_balance, 0.00), 2), NULL, v_eff_date,
        'Bank account created with opening balance', COALESCE(NEW.created_by, app.current_member_id())
      );
    END IF;

  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
      UPDATE public.opening_balance_entries
      SET deleted_at = NEW.deleted_at,
          deleted_by = NEW.deleted_by
      WHERE business_id = NEW.business_id
        AND account_type = 'BANK'
        AND bank_account_id = NEW.id
        AND deleted_at IS NULL;
      RETURN NEW;
    END IF;

    IF NEW.opening_balance IS DISTINCT FROM OLD.opening_balance
       OR NEW.opening_balance_date IS DISTINCT FROM OLD.opening_balance_date
       OR NEW.opening_balance_notes IS DISTINCT FROM OLD.opening_balance_notes THEN

      SELECT * INTO v_existing
      FROM public.opening_balance_entries
      WHERE business_id = NEW.business_id
        AND account_type = 'BANK'
        AND bank_account_id = NEW.id
        AND entry_source = 'MANUAL'
        AND deleted_at IS NULL
      ORDER BY fy_label ASC
      LIMIT 1;

      v_eff_date := COALESCE(NEW.opening_balance_date, v_existing.effective_date, (NEW.created_at AT TIME ZONE COALESCE(v_tz, 'Asia/Kolkata'))::date, CURRENT_DATE);
      v_fy := COALESCE(v_existing.fy_label, public.fy_label(v_eff_date));

      IF v_existing.id IS NOT NULL THEN
        UPDATE public.opening_balance_entries
        SET amount = ROUND(COALESCE(NEW.opening_balance, 0.00), 2),
            effective_date = v_eff_date,
            notes = COALESCE(NULLIF(TRIM(NEW.opening_balance_notes), ''), notes),
            revision = revision + 1,
            updated_at = now(),
            updated_by = app.current_member_id()
        WHERE id = v_existing.id;

        INSERT INTO public.opening_balance_audit_logs (
          business_id, opening_balance_entry_id, account_type, bank_account_id,
          fy_label, action, previous_amount, new_amount, previous_effective_date,
          new_effective_date, reason, changed_by
        ) VALUES (
          NEW.business_id, v_existing.id, 'BANK', NEW.id, v_existing.fy_label, 'UPDATED',
          v_existing.amount, ROUND(COALESCE(NEW.opening_balance, 0.00), 2), v_existing.effective_date, v_eff_date,
          'Updated bank opening balance', app.current_member_id()
        );

        PERFORM app.cascade_rollovers_from(NEW.business_id, v_existing.fy_label);
      ELSE
        INSERT INTO public.opening_balance_entries (
          business_id, account_type, bank_account_id, fy_label, effective_date,
          amount, entry_source, notes, created_by, updated_by
        ) VALUES (
          NEW.business_id, 'BANK', NEW.id, v_fy, v_eff_date,
          ROUND(COALESCE(NEW.opening_balance, 0.00), 2), 'MANUAL',
          COALESCE(NULLIF(TRIM(NEW.opening_balance_notes), ''), 'Initial Bank Opening Balance'),
          app.current_member_id(), app.current_member_id()
        )
        ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
        DO UPDATE SET
          amount = EXCLUDED.amount,
          effective_date = EXCLUDED.effective_date,
          notes = EXCLUDED.notes,
          entry_source = 'MANUAL',
          revision = public.opening_balance_entries.revision + 1,
          updated_at = now()
        RETURNING id INTO v_new_id;

        PERFORM app.cascade_rollovers_from(NEW.business_id, v_fy);
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

DROP TRIGGER IF EXISTS trg_sync_bank_opening_balance ON public.bank_accounts;
CREATE TRIGGER trg_sync_bank_opening_balance
AFTER INSERT OR UPDATE ON public.bank_accounts
FOR EACH ROW EXECUTE FUNCTION app.sync_bank_opening_balance_trigger();


CREATE OR REPLACE FUNCTION app.sync_cash_opening_balance_trigger()
RETURNS trigger AS $$
DECLARE
  v_eff_date date;
  v_fy text;
  v_existing public.opening_balance_entries%ROWTYPE;
  v_new_id uuid;
BEGIN
  IF current_setting('app.skip_opening_balance_trigger', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    v_eff_date := COALESCE(NEW.opening_cash_date, (NEW.created_at AT TIME ZONE COALESCE(NEW.timezone, 'Asia/Kolkata'))::date, CURRENT_DATE);
    v_fy := public.fy_label(v_eff_date);

    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date,
      amount, entry_source, notes, created_by, updated_by
    ) VALUES (
      NEW.id, 'CASH', NULL, v_fy, v_eff_date,
      ROUND(COALESCE(NEW.opening_cash_balance, 0.00), 2), 'MANUAL',
      COALESCE(NULLIF(TRIM(NEW.opening_cash_notes), ''), 'Initial Cash Opening Balance'),
      NEW.created_by, NEW.created_by
    )
    ON CONFLICT (business_id, fy_label) WHERE account_type = 'CASH' AND deleted_at IS NULL
    DO NOTHING
    RETURNING id INTO v_new_id;

    IF v_new_id IS NOT NULL THEN
      INSERT INTO public.opening_balance_audit_logs (
        business_id, opening_balance_entry_id, account_type, bank_account_id,
        fy_label, action, previous_amount, new_amount, previous_effective_date,
        new_effective_date, reason, changed_by
      ) VALUES (
        NEW.id, v_new_id, 'CASH', NULL, v_fy, 'CREATED',
        NULL, ROUND(COALESCE(NEW.opening_cash_balance, 0.00), 2), NULL, v_eff_date,
        'Initial cash opening balance entry', NEW.created_by
      );
    END IF;

  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.opening_cash_balance IS DISTINCT FROM OLD.opening_cash_balance
       OR NEW.opening_cash_date IS DISTINCT FROM OLD.opening_cash_date
       OR NEW.opening_cash_notes IS DISTINCT FROM OLD.opening_cash_notes THEN

      SELECT * INTO v_existing
      FROM public.opening_balance_entries
      WHERE business_id = NEW.id
        AND account_type = 'CASH'
        AND entry_source = 'MANUAL'
        AND deleted_at IS NULL
      ORDER BY fy_label ASC
      LIMIT 1;

      v_eff_date := COALESCE(NEW.opening_cash_date, v_existing.effective_date, (NEW.created_at AT TIME ZONE COALESCE(NEW.timezone, 'Asia/Kolkata'))::date, CURRENT_DATE);
      v_fy := COALESCE(v_existing.fy_label, public.fy_label(v_eff_date));

      IF v_existing.id IS NOT NULL THEN
        UPDATE public.opening_balance_entries
        SET amount = ROUND(COALESCE(NEW.opening_cash_balance, 0.00), 2),
            effective_date = v_eff_date,
            notes = COALESCE(NULLIF(TRIM(NEW.opening_cash_notes), ''), notes),
            revision = revision + 1,
            updated_at = now(),
            updated_by = app.current_member_id()
        WHERE id = v_existing.id;

        INSERT INTO public.opening_balance_audit_logs (
          business_id, opening_balance_entry_id, account_type, bank_account_id,
          fy_label, action, previous_amount, new_amount, previous_effective_date,
          new_effective_date, reason, changed_by
        ) VALUES (
          NEW.id, v_existing.id, 'CASH', NULL, v_existing.fy_label, 'UPDATED',
          v_existing.amount, ROUND(COALESCE(NEW.opening_cash_balance, 0.00), 2), v_existing.effective_date, v_eff_date,
          'Updated cash opening balance', app.current_member_id()
        );

        PERFORM app.cascade_rollovers_from(NEW.id, v_existing.fy_label);
      ELSE
        INSERT INTO public.opening_balance_entries (
          business_id, account_type, bank_account_id, fy_label, effective_date,
          amount, entry_source, notes, created_by, updated_by
        ) VALUES (
          NEW.id, 'CASH', NULL, v_fy, v_eff_date,
          ROUND(COALESCE(NEW.opening_cash_balance, 0.00), 2), 'MANUAL',
          COALESCE(NULLIF(TRIM(NEW.opening_cash_notes), ''), 'Initial Cash Opening Balance'),
          app.current_member_id(), app.current_member_id()
        )
        ON CONFLICT (business_id, fy_label) WHERE account_type = 'CASH' AND deleted_at IS NULL
        DO UPDATE SET
          amount = EXCLUDED.amount,
          effective_date = EXCLUDED.effective_date,
          notes = EXCLUDED.notes,
          entry_source = 'MANUAL',
          revision = public.opening_balance_entries.revision + 1,
          updated_at = now()
        RETURNING id INTO v_new_id;

        PERFORM app.cascade_rollovers_from(NEW.id, v_fy);
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

DROP TRIGGER IF EXISTS trg_sync_cash_opening_balance ON public.businesses;
CREATE TRIGGER trg_sync_cash_opening_balance
AFTER INSERT OR UPDATE ON public.businesses
FOR EACH ROW EXECUTE FUNCTION app.sync_cash_opening_balance_trigger();


-- ============================================================================
-- 5. Backfill All Existing Businesses & Bank Accounts
-- ============================================================================

DO $$
DECLARE
  v_biz record;
  v_ba record;
  v_eff date;
  v_fy text;
  v_ob_id uuid;
  v_curr_fy text;
BEGIN
  FOR v_biz IN SELECT * FROM public.businesses WHERE deleted_at IS NULL LOOP
    v_eff := COALESCE(v_biz.opening_cash_date, (v_biz.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date, CURRENT_DATE);
    v_fy := public.fy_label(v_eff);

    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date,
      amount, entry_source, notes, created_by, updated_by
    ) VALUES (
      v_biz.id, 'CASH', NULL, v_fy, v_eff,
      ROUND(COALESCE(v_biz.opening_cash_balance, 0.00), 2), 'MANUAL',
      COALESCE(NULLIF(TRIM(v_biz.opening_cash_notes), ''), 'Initial Cash Opening Balance'),
      v_biz.created_by, v_biz.created_by
    )
    ON CONFLICT (business_id, fy_label) WHERE account_type = 'CASH' AND deleted_at IS NULL
    DO NOTHING
    RETURNING id INTO v_ob_id;

    IF v_ob_id IS NOT NULL THEN
      INSERT INTO public.opening_balance_audit_logs (
        business_id, opening_balance_entry_id, account_type, bank_account_id,
        fy_label, action, previous_amount, new_amount, previous_effective_date,
        new_effective_date, reason
      ) VALUES (
        v_biz.id, v_ob_id, 'CASH', NULL, v_fy, 'CREATED',
        NULL, ROUND(COALESCE(v_biz.opening_cash_balance, 0.00), 2), NULL, v_eff,
        'Backfilled initial Cash opening entry'
      );
    END IF;

    FOR v_ba IN SELECT * FROM public.bank_accounts WHERE business_id = v_biz.id AND deleted_at IS NULL LOOP
      v_eff := COALESCE(v_ba.opening_balance_date, (v_ba.created_at AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date, CURRENT_DATE);
      v_fy := public.fy_label(v_eff);

      INSERT INTO public.opening_balance_entries (
        business_id, account_type, bank_account_id, fy_label, effective_date,
        amount, entry_source, notes, created_by, updated_by
      ) VALUES (
        v_biz.id, 'BANK', v_ba.id, v_fy, v_eff,
        ROUND(COALESCE(v_ba.opening_balance, 0.00), 2), 'MANUAL',
        COALESCE(NULLIF(TRIM(v_ba.opening_balance_notes), ''), 'Initial Bank Opening Balance'),
        v_ba.created_by, v_ba.created_by
      )
      ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
      DO NOTHING
      RETURNING id INTO v_ob_id;

      IF v_ob_id IS NOT NULL THEN
        INSERT INTO public.opening_balance_audit_logs (
          business_id, opening_balance_entry_id, account_type, bank_account_id,
          fy_label, action, previous_amount, new_amount, previous_effective_date,
          new_effective_date, reason
        ) VALUES (
          v_biz.id, v_ob_id, 'BANK', v_ba.id, v_fy, 'CREATED',
          NULL, ROUND(COALESCE(v_ba.opening_balance, 0.00), 2), NULL, v_eff,
          'Backfilled initial Bank opening entry'
        );
      END IF;
    END LOOP;

    v_curr_fy := public.fy_label((now() AT TIME ZONE COALESCE(v_biz.timezone, 'Asia/Kolkata'))::date);
    PERFORM app.ensure_fy_rollover(v_biz.id, v_curr_fy);
  END LOOP;
END $$;


-- ============================================================================
-- 6. Controlled, Audited Opening Balance Configuration RPCs
-- ============================================================================

-- A. Configure or update Cash in Hand Opening Balance
CREATE OR REPLACE FUNCTION public.set_cash_opening_balance(payload jsonb)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_amount numeric(14,2);
  v_eff_date date;
  v_fy text;
  v_ref text;
  v_notes text;
  v_reason text;
  v_existing public.opening_balance_entries%ROWTYPE;
  v_result public.opening_balance_entries%ROWTYPE;
  v_earliest_fy text;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only Owner can configure opening balances';
  END IF;

  v_amount := ROUND((payload->>'amount')::numeric, 2);
  IF v_amount IS NULL THEN
    RAISE EXCEPTION 'OPENING_BALANCE_INVALID' USING ERRCODE = 'P0001';
  END IF;

  v_eff_date := COALESCE(NULLIF(TRIM(payload->>'effective_date'), '')::date, (SELECT app.today()));
  v_fy := public.fy_label(v_eff_date);
  v_ref := NULLIF(TRIM(payload->>'reference'), '');
  v_notes := COALESCE(NULLIF(TRIM(payload->>'notes'), ''), 'Initial Cash Opening Balance');
  v_reason := NULLIF(TRIM(payload->>'reason'), '');

  PERFORM pg_advisory_xact_lock(hashtext('ob_cash:' || v_biz_id::text));

  SELECT * INTO v_existing
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id
    AND account_type = 'CASH'
    AND fy_label = v_fy
    AND deleted_at IS NULL
  FOR UPDATE;

  IF FOUND THEN
    UPDATE public.opening_balance_entries
    SET amount = v_amount,
        effective_date = v_eff_date,
        entry_source = 'MANUAL',
        reference = COALESCE(v_ref, reference),
        notes = v_notes,
        revision = revision + 1,
        updated_at = now(),
        updated_by = v_member_id
    WHERE id = v_existing.id
    RETURNING * INTO v_result;

    INSERT INTO public.opening_balance_audit_logs (
      business_id, opening_balance_entry_id, account_type, bank_account_id,
      fy_label, action, previous_amount, new_amount, previous_effective_date,
      new_effective_date, reason, changed_by
    ) VALUES (
      v_biz_id, v_result.id, 'CASH', NULL, v_fy, 'UPDATED',
      v_existing.amount, v_amount, v_existing.effective_date, v_eff_date,
      COALESCE(v_reason, 'Manual cash opening balance configuration'), v_member_id
    );
  ELSE
    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date,
      amount, entry_source, reference, notes, created_by, updated_by
    ) VALUES (
      v_biz_id, 'CASH', NULL, v_fy, v_eff_date,
      v_amount, 'MANUAL', v_ref, v_notes, v_member_id, v_member_id
    ) RETURNING * INTO v_result;

    INSERT INTO public.opening_balance_audit_logs (
      business_id, opening_balance_entry_id, account_type, bank_account_id,
      fy_label, action, previous_amount, new_amount, previous_effective_date,
      new_effective_date, reason, changed_by
    ) VALUES (
      v_biz_id, v_result.id, 'CASH', NULL, v_fy, 'CREATED',
      NULL, v_amount, NULL, v_eff_date,
      COALESCE(v_reason, 'Manual cash opening balance setup'), v_member_id
    );
  END IF;

  -- Sync scalar businesses.opening_cash_balance if this is the earliest FY for Cash
  SELECT MIN(fy_label) INTO v_earliest_fy
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id AND account_type = 'CASH' AND deleted_at IS NULL;

  IF v_earliest_fy IS NULL OR v_fy <= v_earliest_fy THEN
    PERFORM set_config('app.skip_opening_balance_trigger', 'true', true);
    UPDATE public.businesses
    SET opening_cash_balance = v_amount,
        opening_cash_date = v_eff_date,
        opening_cash_notes = v_notes
    WHERE id = v_biz_id;
    PERFORM set_config('app.skip_opening_balance_trigger', 'false', true);
  END IF;

  -- Cascade updates to any subsequent FY rollover entries
  PERFORM app.cascade_rollovers_from(v_biz_id, v_fy);

  RETURN to_jsonb(v_result);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.set_cash_opening_balance(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.set_cash_opening_balance(jsonb) TO authenticated;


-- B. Create or Edit Bank Account + Opening Balance Entry Atomically
CREATE OR REPLACE FUNCTION public.save_bank_account(payload jsonb)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_id uuid;
  v_bank_name text;
  v_account_name text;
  v_account_number text;
  v_ifsc text;
  v_upi_id text;
  v_amount numeric(14,2);
  v_eff_date date;
  v_fy text;
  v_ref text;
  v_notes text;
  v_reason text;
  v_ba public.bank_accounts%ROWTYPE;
  v_existing_ob public.opening_balance_entries%ROWTYPE;
  v_ob public.opening_balance_entries%ROWTYPE;
  v_target_fy text;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only Owner can manage bank accounts';
  END IF;

  v_bank_name := NULLIF(TRIM(payload->>'bank_name'), '');
  v_account_name := NULLIF(TRIM(payload->>'account_name'), '');
  IF v_bank_name IS NULL OR v_account_name IS NULL THEN
    RAISE EXCEPTION 'BANK_DETAILS_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  v_account_number := NULLIF(TRIM(payload->>'account_number'), '');
  v_ifsc := NULLIF(UPPER(TRIM(payload->>'ifsc')), '');
  v_upi_id := NULLIF(TRIM(payload->>'upi_id'), '');
  v_amount := ROUND(COALESCE((payload->>'opening_balance')::numeric, 0.00), 2);
  v_eff_date := COALESCE(NULLIF(TRIM(payload->>'opening_balance_date'), '')::date, (SELECT app.today()));
  v_fy := public.fy_label(v_eff_date);
  v_ref := NULLIF(TRIM(payload->>'reference'), '');
  v_notes := COALESCE(NULLIF(TRIM(payload->>'opening_balance_notes'), ''), 'Initial Bank Opening Balance');
  v_reason := NULLIF(TRIM(payload->>'reason'), '');

  IF payload->>'id' IS NOT NULL AND TRIM(payload->>'id') <> '' THEN
    v_id := (payload->>'id')::uuid;
  END IF;

  PERFORM set_config('app.skip_opening_balance_trigger', 'true', true);

  IF v_id IS NULL THEN
    INSERT INTO public.bank_accounts (
      business_id, bank_name, account_name, account_number, ifsc, upi_id,
      opening_balance, opening_balance_date, opening_balance_notes, active,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_bank_name, v_account_name, v_account_number, v_ifsc, v_upi_id,
      v_amount, v_eff_date, v_notes, true,
      v_member_id, v_member_id
    ) RETURNING * INTO v_ba;

    INSERT INTO public.opening_balance_entries (
      business_id, account_type, bank_account_id, fy_label, effective_date,
      amount, entry_source, reference, notes, created_by, updated_by
    ) VALUES (
      v_biz_id, 'BANK', v_ba.id, v_fy, v_eff_date,
      v_amount, 'MANUAL', v_ref, v_notes, v_member_id, v_member_id
    ) RETURNING * INTO v_ob;

    INSERT INTO public.opening_balance_audit_logs (
      business_id, opening_balance_entry_id, account_type, bank_account_id,
      fy_label, action, previous_amount, new_amount, previous_effective_date,
      new_effective_date, reason, changed_by
    ) VALUES (
      v_biz_id, v_ob.id, 'BANK', v_ba.id, v_fy, 'CREATED',
      NULL, v_amount, NULL, v_eff_date,
      COALESCE(v_reason, 'New bank account created'), v_member_id
    );
  ELSE
    SELECT * INTO v_ba
    FROM public.bank_accounts
    WHERE id = v_id AND business_id = v_biz_id AND deleted_at IS NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      PERFORM set_config('app.skip_opening_balance_trigger', 'false', true);
      RAISE EXCEPTION 'BANK_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;

    -- Locate original MANUAL entry (or entry for target FY)
    SELECT * INTO v_existing_ob
    FROM public.opening_balance_entries
    WHERE business_id = v_biz_id
      AND account_type = 'BANK'
      AND bank_account_id = v_id
      AND entry_source = 'MANUAL'
      AND deleted_at IS NULL
    ORDER BY fy_label ASC
    LIMIT 1
    FOR UPDATE;

    v_target_fy := COALESCE(NULLIF(TRIM(payload->>'fy_label'), ''), v_existing_ob.fy_label, v_fy);

    UPDATE public.bank_accounts
    SET bank_name = v_bank_name,
        account_name = v_account_name,
        account_number = v_account_number,
        ifsc = v_ifsc,
        upi_id = v_upi_id,
        opening_balance = v_amount,
        opening_balance_date = COALESCE(NULLIF(TRIM(payload->>'opening_balance_date'), '')::date, opening_balance_date, v_eff_date),
        opening_balance_notes = v_notes,
        updated_at = now(),
        updated_by = v_member_id
    WHERE id = v_id
    RETURNING * INTO v_ba;

    IF v_existing_ob.id IS NOT NULL THEN
      IF v_existing_ob.amount IS DISTINCT FROM v_amount
         OR v_existing_ob.effective_date IS DISTINCT FROM v_eff_date
         OR v_existing_ob.notes IS DISTINCT FROM v_notes
         OR v_existing_ob.reference IS DISTINCT FROM v_ref THEN
        UPDATE public.opening_balance_entries
        SET amount = v_amount,
            effective_date = v_eff_date,
            reference = COALESCE(v_ref, reference),
            notes = v_notes,
            revision = revision + 1,
            updated_at = now(),
            updated_by = v_member_id
        WHERE id = v_existing_ob.id
        RETURNING * INTO v_ob;

        INSERT INTO public.opening_balance_audit_logs (
          business_id, opening_balance_entry_id, account_type, bank_account_id,
          fy_label, action, previous_amount, new_amount, previous_effective_date,
          new_effective_date, reason, changed_by
        ) VALUES (
          v_biz_id, v_ob.id, 'BANK', v_id, v_ob.fy_label, 'UPDATED',
          v_existing_ob.amount, v_amount, v_existing_ob.effective_date, v_eff_date,
          COALESCE(v_reason, 'Bank account opening balance updated'), v_member_id
        );
      ELSE
        v_ob := v_existing_ob;
      END IF;
    ELSE
      INSERT INTO public.opening_balance_entries (
        business_id, account_type, bank_account_id, fy_label, effective_date,
        amount, entry_source, reference, notes, created_by, updated_by
      ) VALUES (
        v_biz_id, 'BANK', v_id, v_target_fy, v_eff_date,
        v_amount, 'MANUAL', v_ref, v_notes, v_member_id, v_member_id
      )
      ON CONFLICT (business_id, bank_account_id, fy_label) WHERE account_type = 'BANK' AND deleted_at IS NULL
      DO UPDATE SET
        amount = EXCLUDED.amount,
        effective_date = EXCLUDED.effective_date,
        reference = COALESCE(EXCLUDED.reference, public.opening_balance_entries.reference),
        notes = EXCLUDED.notes,
        entry_source = 'MANUAL',
        revision = public.opening_balance_entries.revision + 1,
        updated_at = now(),
        updated_by = v_member_id
      RETURNING * INTO v_ob;

      INSERT INTO public.opening_balance_audit_logs (
        business_id, opening_balance_entry_id, account_type, bank_account_id,
        fy_label, action, previous_amount, new_amount, previous_effective_date,
        new_effective_date, reason, changed_by
      ) VALUES (
        v_biz_id, v_ob.id, 'BANK', v_id, v_ob.fy_label, 'CREATED',
        NULL, v_amount, NULL, v_eff_date,
        COALESCE(v_reason, 'Configured bank opening balance'), v_member_id
      );
    END IF;
  END IF;

  PERFORM set_config('app.skip_opening_balance_trigger', 'false', true);

  -- Cascade updates to any subsequent FY rollover entries
  PERFORM app.cascade_rollovers_from(v_biz_id, v_ob.fy_label);

  RETURN jsonb_build_object(
    'bank_account', to_jsonb(v_ba),
    'opening_entry', to_jsonb(v_ob)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.save_bank_account(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.save_bank_account(jsonb) TO authenticated;


-- ============================================================================
-- 7. Unified cash_bank_summary, bank_ledger, cash_ledger
-- ============================================================================

CREATE OR REPLACE FUNCTION public.cash_bank_summary(
  p_from_date date DEFAULT NULL,
  p_to_date date DEFAULT NULL
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_biz public.businesses%ROWTYPE;

  v_target_fy text;
  v_fy_start date;
  v_fy_end date;
  v_eff_from date;
  v_eff_to date;

  -- Cash metrics
  v_cash_ob_row public.opening_balance_entries%ROWTYPE;
  v_cash_opening numeric(14,2) := 0;
  v_cash_ob_date date;
  v_cash_ob_source text := 'MANUAL';
  v_cash_ob_notes text := 'Initial Cash Opening Balance';
  v_cash_ob_ref text := NULL;
  v_cash_prior_in numeric(14,2) := 0;
  v_cash_prior_out numeric(14,2) := 0;

  v_cash_receipts numeric(14,2) := 0;
  v_cash_withdrawals numeric(14,2) := 0;
  v_cash_total_in numeric(14,2) := 0;
  v_cash_payments numeric(14,2) := 0;
  v_cash_expenses numeric(14,2) := 0;
  v_cash_loan_repayments numeric(14,2) := 0;
  v_cash_deposits numeric(14,2) := 0;
  v_cash_total_out numeric(14,2) := 0;
  v_cash_current_balance numeric(14,2) := 0;
  v_cash_all_time_balance numeric(14,2) := 0;

  v_bank_accounts jsonb := '[]'::jsonb;
  v_total_bank_balance numeric(14,2) := 0;
  v_recent_transfers jsonb := '[]'::jsonb;
  v_active_bank_count int := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only owners can access cash and bank ledgers';
  END IF;

  SELECT * INTO v_biz FROM public.businesses WHERE id = v_biz_id;

  -- Determine target FY (roll forward up to requested date or today)
  v_target_fy := public.fy_label(COALESCE(p_from_date, p_to_date, v_today));
  PERFORM app.ensure_fy_rollover(v_biz_id, public.fy_label(COALESCE(p_to_date, p_from_date, v_today)));

  v_fy_start := app.fy_start_date(v_target_fy);
  v_fy_end := app.fy_end_date(v_target_fy);

  -- When called without date range (Dashboard / Live), inspect the current FY up to end of all txns
  IF p_from_date IS NULL AND p_to_date IS NULL THEN
    v_eff_from := v_fy_start;
    v_eff_to := NULL;
  ELSE
    v_eff_from := p_from_date;
    v_eff_to := p_to_date;
  END IF;

  -- 1. Cash in Hand Opening Balance for v_target_fy (plus prior intra-FY flows if mid-FY filter)
  SELECT * INTO v_cash_ob_row
  FROM public.opening_balance_entries
  WHERE business_id = v_biz_id
    AND account_type = 'CASH'
    AND fy_label = v_target_fy
    AND deleted_at IS NULL;

  IF FOUND THEN
    IF v_eff_to IS NOT NULL AND v_cash_ob_row.effective_date > v_eff_to THEN
      v_cash_opening := 0;
      v_cash_ob_date := v_eff_from;
      v_cash_ob_source := v_cash_ob_row.entry_source;
      v_cash_ob_notes := 'Before cash opening date';
      v_cash_ob_ref := v_cash_ob_row.reference;
    ELSE
      v_cash_opening := COALESCE(v_cash_ob_row.amount, 0.00);
      v_cash_ob_date := COALESCE(v_cash_ob_row.effective_date, v_fy_start);
      v_cash_ob_source := v_cash_ob_row.entry_source;
      v_cash_ob_notes := COALESCE(v_cash_ob_row.notes, 'Opening Balance');
      v_cash_ob_ref := v_cash_ob_row.reference;

      IF v_eff_from IS NOT NULL AND v_eff_from > v_fy_start THEN
        SELECT total_in, total_out INTO v_cash_prior_in, v_cash_prior_out
        FROM app.account_period_flows(v_biz_id, 'CASH', NULL, v_fy_start, (v_eff_from - 1));
        v_cash_opening := ROUND(v_cash_opening + v_cash_prior_in - v_cash_prior_out, 2);
        IF v_cash_ob_date < v_eff_from THEN
          v_cash_ob_date := v_eff_from;
          v_cash_ob_notes := 'Opening balance brought forward';
        END IF;
      END IF;
    END IF;
  ELSE
    -- Account has no entry in v_target_fy (e.g. viewing an FY prior to business creation)
    v_cash_opening := 0.00;
    v_cash_ob_date := COALESCE(v_eff_from, v_fy_start);
    v_cash_ob_source := 'MANUAL';
    v_cash_ob_notes := 'Opening Balance';
  END IF;

  -- 2. Cash Period Inflows [v_eff_from, v_eff_to]
  SELECT COALESCE(SUM(amount), 0) INTO v_cash_receipts
  FROM public.receipts
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND mode = 'CASH'
    AND (v_eff_from IS NULL OR receipt_date >= v_eff_from)
    AND (v_eff_to IS NULL OR receipt_date <= v_eff_to);

  SELECT COALESCE(SUM(amount), 0) INTO v_cash_withdrawals
  FROM public.money_transfers
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND transfer_type = 'BANK_TO_CASH'
    AND (v_eff_from IS NULL OR transfer_date >= v_eff_from)
    AND (v_eff_to IS NULL OR transfer_date <= v_eff_to);

  v_cash_total_in := ROUND(v_cash_receipts + v_cash_withdrawals, 2);

  -- 3. Cash Period Outflows [v_eff_from, v_eff_to]
  SELECT COALESCE(SUM(amount), 0) INTO v_cash_payments
  FROM public.payments
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND mode = 'CASH'
    AND (v_eff_from IS NULL OR payment_date >= v_eff_from)
    AND (v_eff_to IS NULL OR payment_date <= v_eff_to);

  SELECT COALESCE(SUM(amount), 0) INTO v_cash_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND mode = 'CASH'
    AND (v_eff_from IS NULL OR expense_date >= v_eff_from)
    AND (v_eff_to IS NULL OR expense_date <= v_eff_to);

  SELECT COALESCE(SUM(
    lr.principal +
    CASE
      WHEN lr.interest > 0 AND NOT EXISTS (
        SELECT 1 FROM public.expenses e WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL
      ) THEN lr.interest
      ELSE 0
    END
  ), 0) INTO v_cash_loan_repayments
  FROM public.loan_repayments lr
  JOIN public.loans l ON l.id = lr.loan_id
  WHERE l.business_id = v_biz_id AND lr.deleted_at IS NULL AND lr.mode = 'CASH'
    AND (v_eff_from IS NULL OR lr.repayment_date >= v_eff_from)
    AND (v_eff_to IS NULL OR lr.repayment_date <= v_eff_to);

  SELECT COALESCE(SUM(amount), 0) INTO v_cash_deposits
  FROM public.money_transfers
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND transfer_type = 'CASH_TO_BANK'
    AND (v_eff_from IS NULL OR transfer_date >= v_eff_from)
    AND (v_eff_to IS NULL OR transfer_date <= v_eff_to);

  v_cash_total_out := ROUND(v_cash_payments + v_cash_expenses + v_cash_loan_repayments + v_cash_deposits, 2);
  v_cash_current_balance := ROUND(v_cash_opening + v_cash_total_in - v_cash_total_out, 2);

  -- Live all-time drawer balance (always matches current FY closing up to today/future)
  DECLARE
    v_all_cash_in numeric(14,2);
    v_all_cash_out numeric(14,2);
    v_init_cash_ob numeric(14,2);
  BEGIN
    SELECT COALESCE(
      (SELECT amount FROM public.opening_balance_entries WHERE business_id = v_biz_id AND account_type = 'CASH' AND entry_source = 'MANUAL' AND deleted_at IS NULL ORDER BY fy_label ASC LIMIT 1),
      COALESCE(v_biz.opening_cash_balance, 0.00)
    ) INTO v_init_cash_ob;

    SELECT total_in, total_out INTO v_all_cash_in, v_all_cash_out
    FROM app.account_period_flows(v_biz_id, 'CASH', NULL, NULL, NULL);

    v_cash_all_time_balance := ROUND(v_init_cash_ob + v_all_cash_in - v_all_cash_out, 2);
  END;

  -- 4. Bank Accounts with FY Opening Balance Entries + Period Flows
  SELECT COUNT(*) INTO v_active_bank_count
  FROM public.bank_accounts WHERE business_id = v_biz_id AND deleted_at IS NULL;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', ba.id,
        'bank_name', ba.bank_name,
        'account_name', ba.account_name,
        'account_number', ba.account_number,
        'ifsc', ba.ifsc,
        'upi_id', ba.upi_id,
        'active', ba.active,
        'initial_setup_balance', COALESCE(ba.opening_balance, 0.00),
        'opening_balance', ba_calc.period_opening,
        'opening_balance_date', ba_calc.ob_date,
        'opening_balance_source', ba_calc.ob_source,
        'opening_balance_notes', ba_calc.ob_notes,
        'opening_balance_reference', ba_calc.ob_ref,
        'has_opening_entry', ba_calc.has_ob_entry,
        'total_in', ba_calc.period_in,
        'total_out', ba_calc.period_out,
        'current_balance', ROUND(ba_calc.period_opening + ba_calc.period_in - ba_calc.period_out, 2),
        'all_time_balance', ba_calc.all_time_bal
      ) ORDER BY ba.created_at ASC
    ),
    '[]'::jsonb
  )
  INTO v_bank_accounts
  FROM public.bank_accounts ba
  CROSS JOIN LATERAL (
    SELECT
      ob_cur.id IS NOT NULL AND (v_eff_to IS NULL OR ob_cur.effective_date <= v_eff_to) AS has_ob_entry,
      CASE
        WHEN ob_cur.id IS NULL THEN 0.00
        WHEN v_eff_to IS NOT NULL AND ob_cur.effective_date > v_eff_to THEN 0.00
        WHEN v_eff_from IS NOT NULL AND v_eff_from > v_fy_start THEN
          ROUND(ob_cur.amount + COALESCE(prior_flows.total_in, 0) - COALESCE(prior_flows.total_out, 0), 2)
        ELSE ROUND(ob_cur.amount, 2)
      END AS period_opening,
      CASE
        WHEN ob_cur.id IS NULL THEN COALESCE(v_eff_from, v_fy_start)
        WHEN v_eff_from IS NOT NULL AND v_eff_from > v_fy_start AND ob_cur.effective_date < v_eff_from THEN v_eff_from
        ELSE ob_cur.effective_date
      END AS ob_date,
      COALESCE(ob_cur.entry_source, 'MANUAL') AS ob_source,
      CASE
        WHEN ob_cur.id IS NOT NULL AND v_eff_from IS NOT NULL AND v_eff_from > v_fy_start AND ob_cur.effective_date < v_eff_from THEN 'Opening balance brought forward'
        ELSE COALESCE(ob_cur.notes, 'Initial Bank Opening Balance')
      END AS ob_notes,
      ob_cur.reference AS ob_ref,
      COALESCE(cur_flows.total_in, 0.00) AS period_in,
      COALESCE(cur_flows.total_out, 0.00) AS period_out,
      ROUND(
        COALESCE(
          (SELECT amount FROM public.opening_balance_entries WHERE business_id = v_biz_id AND account_type = 'BANK' AND bank_account_id = ba.id AND entry_source = 'MANUAL' AND deleted_at IS NULL ORDER BY fy_label ASC LIMIT 1),
          COALESCE(ba.opening_balance, 0.00)
        ) + COALESCE(all_flows.total_in, 0) - COALESCE(all_flows.total_out, 0),
        2
      ) AS all_time_bal
    FROM (SELECT 1) dummy
    LEFT JOIN public.opening_balance_entries ob_cur
      ON ob_cur.business_id = v_biz_id
      AND ob_cur.account_type = 'BANK'
      AND ob_cur.bank_account_id = ba.id
      AND ob_cur.fy_label = v_target_fy
      AND ob_cur.deleted_at IS NULL
    LEFT JOIN LATERAL app.account_period_flows(
      v_biz_id, 'BANK', ba.id, v_fy_start,
      CASE WHEN v_eff_from IS NOT NULL AND v_eff_from > v_fy_start THEN (v_eff_from - 1) ELSE NULL END
    ) prior_flows ON (v_eff_from IS NOT NULL AND v_eff_from > v_fy_start)
    LEFT JOIN LATERAL app.account_period_flows(
      v_biz_id, 'BANK', ba.id, v_eff_from, v_eff_to
    ) cur_flows ON true
    LEFT JOIN LATERAL app.account_period_flows(
      v_biz_id, 'BANK', ba.id, NULL, NULL
    ) all_flows ON true
  ) ba_calc
  WHERE ba.business_id = v_biz_id AND ba.deleted_at IS NULL;

  SELECT COALESCE(SUM((elem->>'current_balance')::numeric), 0)
  INTO v_total_bank_balance
  FROM jsonb_array_elements(v_bank_accounts) AS elem;

  -- 5. Recent Contra Transfers
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', mt.id,
        'transfer_date', mt.transfer_date,
        'transfer_type', mt.transfer_type,
        'amount', mt.amount,
        'from_bank_account_id', mt.from_bank_account_id,
        'to_bank_account_id', mt.to_bank_account_id,
        'from_bank_name', COALESCE(fb.bank_name, 'Cash in Hand'),
        'to_bank_name', COALESCE(tb.bank_name, 'Cash in Hand'),
        'reference', mt.reference,
        'notes', mt.notes,
        'created_at', mt.created_at
      ) ORDER BY mt.transfer_date DESC, mt.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_recent_transfers
  FROM public.money_transfers mt
  LEFT JOIN public.bank_accounts fb ON fb.id = mt.from_bank_account_id
  LEFT JOIN public.bank_accounts tb ON tb.id = mt.to_bank_account_id
  WHERE mt.business_id = v_biz_id AND mt.deleted_at IS NULL
    AND (v_eff_from IS NULL OR mt.transfer_date >= v_eff_from)
    AND (v_eff_to IS NULL OR mt.transfer_date <= v_eff_to)
  LIMIT 30;

  RETURN jsonb_build_object(
    'fy_label', v_target_fy,
    'cash', jsonb_build_object(
      'opening_balance', v_cash_opening,
      'opening_balance_date', v_cash_ob_date,
      'opening_balance_source', v_cash_ob_source,
      'opening_balance_notes', v_cash_ob_notes,
      'opening_balance_reference', v_cash_ob_ref,
      'initial_setup_balance', COALESCE(v_biz.opening_cash_balance, 0.00),
      'total_in', v_cash_total_in,
      'total_out', v_cash_total_out,
      'current_balance', v_cash_current_balance,
      'all_time_balance', v_cash_all_time_balance
    ),
    'cash_in_hand', jsonb_build_object(
      'opening_balance', v_cash_opening,
      'opening_balance_date', v_cash_ob_date,
      'opening_balance_source', v_cash_ob_source,
      'opening_balance_notes', v_cash_ob_notes,
      'opening_balance_reference', v_cash_ob_ref,
      'initial_setup_balance', COALESCE(v_biz.opening_cash_balance, 0.00),
      'total_in', v_cash_total_in,
      'total_out', v_cash_total_out,
      'current_balance', v_cash_current_balance,
      'live_balance', v_cash_all_time_balance,
      'all_time_balance', v_cash_all_time_balance,
      'receipts', v_cash_receipts,
      'withdrawals', v_cash_withdrawals,
      'payments', v_cash_payments,
      'expenses', v_cash_expenses,
      'loan_repayments', v_cash_loan_repayments,
      'deposits', v_cash_deposits
    ),
    'bank_accounts', v_bank_accounts,
    'total_bank_balance', v_total_bank_balance,
    'total_liquid_funds', ROUND(v_cash_current_balance + v_total_bank_balance, 2),
    'recent_transfers', v_recent_transfers
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.cash_bank_summary(date, date) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.cash_bank_summary(date, date) TO authenticated;


-- B. Upgraded bank_ledger with Mandatory First OPENING_BALANCE Row(s) & Accurate Running Balances
CREATE OR REPLACE FUNCTION public.bank_ledger(
  p_bank_account_id uuid DEFAULT NULL,
  p_from_date date DEFAULT NULL,
  p_to_date date DEFAULT NULL
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_accounts jsonb := '[]'::jsonb;
  v_entries jsonb := '[]'::jsonb;
  v_tot_in numeric(14,2) := 0;
  v_tot_out numeric(14,2) := 0;
  v_opening_balance numeric(14,2) := 0;
  v_closing_balance numeric(14,2) := 0;
  v_summary_data jsonb;
  v_active_bank_count int := 0;
  v_target_fy text;
  v_is_all_time boolean := (p_from_date IS NULL AND p_to_date IS NULL);
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only Owner can view bank ledgers';
  END IF;

  v_target_fy := public.fy_label(COALESCE(p_from_date, p_to_date, v_today));
  v_summary_data := public.cash_bank_summary(p_from_date, p_to_date);
  v_accounts := COALESCE(v_summary_data->'bank_accounts', '[]'::jsonb);

  SELECT COUNT(*) INTO v_active_bank_count
  FROM public.bank_accounts WHERE business_id = v_biz_id AND deleted_at IS NULL;

  -- When all-time (NULL, NULL), starting balance is sum of initial MANUAL opening entries (avoids double-counting rollover entries)
  IF v_is_all_time THEN
    IF p_bank_account_id IS NOT NULL THEN
      SELECT COALESCE(
        (SELECT amount FROM public.opening_balance_entries WHERE business_id = v_biz_id AND account_type = 'BANK' AND bank_account_id = p_bank_account_id AND entry_source = 'MANUAL' AND deleted_at IS NULL ORDER BY fy_label ASC LIMIT 1),
        (SELECT opening_balance FROM public.bank_accounts WHERE id = p_bank_account_id AND business_id = v_biz_id AND deleted_at IS NULL),
        0.00
      ) INTO v_opening_balance;
    ELSE
      SELECT COALESCE(SUM(
        COALESCE(
          (SELECT amount FROM public.opening_balance_entries obe WHERE obe.business_id = v_biz_id AND obe.account_type = 'BANK' AND obe.bank_account_id = ba.id AND obe.entry_source = 'MANUAL' AND obe.deleted_at IS NULL ORDER BY obe.fy_label ASC LIMIT 1),
          ba.opening_balance,
          0.00
        )
      ), 0.00) INTO v_opening_balance
      FROM public.bank_accounts ba
      WHERE ba.business_id = v_biz_id AND ba.deleted_at IS NULL;
    END IF;
  ELSE
    IF p_bank_account_id IS NOT NULL THEN
      SELECT COALESCE((elem->>'opening_balance')::numeric, 0)
      INTO v_opening_balance
      FROM jsonb_array_elements(v_accounts) AS elem
      WHERE (elem->>'id')::uuid = p_bank_account_id;
    ELSE
      SELECT COALESCE(SUM((elem->>'opening_balance')::numeric), 0)
      INTO v_opening_balance
      FROM jsonb_array_elements(v_accounts) AS elem;
    END IF;
  END IF;

  -- Assemble Opening Balance row(s) + chronological transactions
  WITH opening_rows AS (
    SELECT
      'ob-' || ba.id::text || '-' || COALESCE(ob.fy_label, v_target_fy) AS id,
      CASE
        WHEN v_is_all_time THEN COALESCE(ob_init.effective_date, ba.opening_balance_date, (ba.created_at AT TIME ZONE 'Asia/Kolkata')::date)
        ELSE COALESCE((elem->>'opening_balance_date')::date, p_from_date, (ba.created_at AT TIME ZONE 'Asia/Kolkata')::date)
      END AS txn_date,
      0 AS sort_priority,
      'OPENING_BALANCE'::text AS txn_type,
      'OPENING'::text AS direction,
      0::numeric(14,2) AS in_amount,
      0::numeric(14,2) AS out_amount,
      CASE
        WHEN v_is_all_time THEN COALESCE(ob_init.amount, ba.opening_balance, 0.00)
        ELSE COALESCE((elem->>'opening_balance')::numeric, 0.00)
      END AS opening_impact,
      'OPENING'::text AS mode,
      COALESCE(
        CASE WHEN v_is_all_time THEN ob_init.reference ELSE ob.reference END,
        'OB-' || COALESCE(CASE WHEN v_is_all_time THEN ob_init.fy_label ELSE ob.fy_label END, v_target_fy)
      ) AS ref_no,
      'Opening Balance'::text AS party_name,
      CASE
        WHEN v_is_all_time THEN COALESCE(ob_init.notes, 'Initial Bank Opening Balance')
        ELSE COALESCE(NULLIF(elem->>'opening_balance_notes', ''), ob.notes, 'Opening Balance')
      END AS description,
      COALESCE(CASE WHEN v_is_all_time THEN ob_init.entry_source ELSE ob.entry_source END, 'MANUAL') AS entry_source,
      ba.id AS bank_account_id,
      ba.bank_name AS bank_label,
      ba.account_number,
      ba.created_at AS sort_ts
    FROM public.bank_accounts ba
    LEFT JOIN jsonb_array_elements(v_accounts) elem ON (elem->>'id')::uuid = ba.id
    LEFT JOIN public.opening_balance_entries ob
      ON ob.business_id = v_biz_id AND ob.account_type = 'BANK' AND ob.bank_account_id = ba.id AND ob.fy_label = v_target_fy AND ob.deleted_at IS NULL
    LEFT JOIN LATERAL (
      SELECT * FROM public.opening_balance_entries obe
      WHERE obe.business_id = v_biz_id AND obe.account_type = 'BANK' AND obe.bank_account_id = ba.id AND obe.entry_source = 'MANUAL' AND obe.deleted_at IS NULL
      ORDER BY obe.fy_label ASC LIMIT 1
    ) ob_init ON true
    WHERE ba.business_id = v_biz_id
      AND ba.deleted_at IS NULL
      AND (p_bank_account_id IS NULL OR ba.id = p_bank_account_id)
      AND (
        v_is_all_time
        OR COALESCE((elem->>'has_opening_entry')::boolean, true)
      )
  ),
  bank_txns AS (
    -- 1. Money IN: Receipts
    SELECT
      r.id::text AS id,
      r.receipt_date AS txn_date,
      1 AS sort_priority,
      'RECEIPT'::text AS txn_type,
      'IN'::text AS direction,
      r.amount AS in_amount,
      0::numeric(14,2) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      r.mode,
      COALESCE(r.reference, r.number) AS ref_no,
      COALESCE(c.name, 'Other Income') AS party_name,
      COALESCE(r.notes, r.income_category, 'Customer Receipt') AS description,
      NULL::text AS entry_source,
      COALESCE(r.bank_account_id, ba.id) AS bank_account_id,
      COALESCE(r.bank_name, ba.bank_name, r.mode) AS bank_label,
      ba.account_number,
      r.created_at AS sort_ts
    FROM public.receipts r
    LEFT JOIN public.customers c ON c.id = r.customer_id
    LEFT JOIN public.bank_accounts ba ON (
      ba.id = r.bank_account_id
      OR (r.bank_account_id IS NULL AND r.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.business_id = v_biz_id AND ba.deleted_at IS NULL)
    )
    WHERE r.business_id = v_biz_id AND r.deleted_at IS NULL
      AND (
        (p_bank_account_id IS NOT NULL AND (
          r.bank_account_id = p_bank_account_id
          OR (r.bank_account_id IS NULL AND r.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.id = p_bank_account_id)
        ))
        OR (p_bank_account_id IS NULL AND (r.bank_account_id IS NOT NULL OR (r.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)))
      )
      AND (p_from_date IS NULL OR r.receipt_date >= p_from_date)
      AND (p_to_date IS NULL OR r.receipt_date <= p_to_date)

    UNION ALL

    -- 2. Money IN: Contra Transfers TO Bank
    SELECT
      mt.id::text AS id,
      mt.transfer_date AS txn_date,
      1 AS sort_priority,
      'TRANSFER_IN'::text AS txn_type,
      'IN'::text AS direction,
      mt.amount AS in_amount,
      0::numeric(14,2) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      CASE WHEN mt.transfer_type = 'CASH_TO_BANK' THEN 'CASH' ELSE 'BANK' END AS mode,
      COALESCE(mt.reference, 'Deposit') AS ref_no,
      CASE
        WHEN mt.transfer_type = 'CASH_TO_BANK' THEN 'Cash Deposit (Contra)'
        ELSE 'Transfer from ' || COALESCE(fba.bank_name, 'Bank')
      END AS party_name,
      COALESCE(mt.notes, 'Internal Contra Transfer') AS description,
      NULL::text AS entry_source,
      mt.to_bank_account_id AS bank_account_id,
      tba.bank_name AS bank_label,
      tba.account_number,
      mt.created_at AS sort_ts
    FROM public.money_transfers mt
    JOIN public.bank_accounts tba ON tba.id = mt.to_bank_account_id AND tba.deleted_at IS NULL
    LEFT JOIN public.bank_accounts fba ON fba.id = mt.from_bank_account_id
    WHERE mt.business_id = v_biz_id AND mt.deleted_at IS NULL
      AND (p_bank_account_id IS NULL OR mt.to_bank_account_id = p_bank_account_id)
      AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
      AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)

    UNION ALL

    -- 3. Money OUT: Vendor Payments
    SELECT
      p.id::text AS id,
      p.payment_date AS txn_date,
      1 AS sort_priority,
      'PAYMENT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      p.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      p.mode,
      COALESCE(p.notes, 'Vendor Pmt') AS ref_no,
      COALESCE(v.name, 'Vendor') AS party_name,
      p.description,
      NULL::text AS entry_source,
      COALESCE(p.bank_account_id, ba.id) AS bank_account_id,
      COALESCE(p.bank_name, ba.bank_name, p.mode) AS bank_label,
      ba.account_number,
      p.created_at AS sort_ts
    FROM public.payments p
    LEFT JOIN public.vendors v ON v.id = p.vendor_id
    LEFT JOIN public.bank_accounts ba ON (
      ba.id = p.bank_account_id
      OR (p.bank_account_id IS NULL AND p.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.business_id = v_biz_id AND ba.deleted_at IS NULL)
    )
    WHERE p.business_id = v_biz_id AND p.deleted_at IS NULL
      AND (
        (p_bank_account_id IS NOT NULL AND (
          p.bank_account_id = p_bank_account_id
          OR (p.bank_account_id IS NULL AND p.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.id = p_bank_account_id)
        ))
        OR (p_bank_account_id IS NULL AND (p.bank_account_id IS NOT NULL OR (p.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)))
      )
      AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
      AND (p_to_date IS NULL OR p.payment_date <= p_to_date)

    UNION ALL

    -- 4. Money OUT: Expenses (includes Loan Interest expenses linked to loan_repayments)
    SELECT
      e.id::text AS id,
      e.expense_date AS txn_date,
      1 AS sort_priority,
      'EXPENSE'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      e.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      e.mode,
      COALESCE(e.notes, 'Expense') AS ref_no,
      COALESCE(ec.name, 'Expense') AS party_name,
      e.description,
      NULL::text AS entry_source,
      COALESCE(e.bank_account_id, ba.id) AS bank_account_id,
      COALESCE(e.bank_name, ba.bank_name, e.mode) AS bank_label,
      ba.account_number,
      e.created_at AS sort_ts
    FROM public.expenses e
    LEFT JOIN public.expense_categories ec ON ec.id = e.category_id
    LEFT JOIN public.bank_accounts ba ON (
      ba.id = e.bank_account_id
      OR (e.bank_account_id IS NULL AND e.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.business_id = v_biz_id AND ba.deleted_at IS NULL)
    )
    WHERE e.business_id = v_biz_id AND e.deleted_at IS NULL
      AND (
        (p_bank_account_id IS NOT NULL AND (
          e.bank_account_id = p_bank_account_id
          OR (e.bank_account_id IS NULL AND e.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.id = p_bank_account_id)
        ))
        OR (p_bank_account_id IS NULL AND (e.bank_account_id IS NOT NULL OR (e.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)))
      )
      AND (p_from_date IS NULL OR e.expense_date >= p_from_date)
      AND (p_to_date IS NULL OR e.expense_date <= p_to_date)

    UNION ALL

    -- 5. Money OUT: Loan Principal Repayments (interest already in Expenses unless no linked expense)
    SELECT
      lr.id::text AS id,
      lr.repayment_date AS txn_date,
      1 AS sort_priority,
      'LOAN_REPAYMENT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      (
        lr.principal +
        CASE
          WHEN lr.interest > 0 AND NOT EXISTS (
            SELECT 1 FROM public.expenses e WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL
          ) THEN lr.interest
          ELSE 0
        END
      ) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      lr.mode,
      COALESCE(lr.notes, 'Loan Principal') AS ref_no,
      l.lender_name AS party_name,
      'Loan Principal Repayment (' || lr.principal || ')' AS description,
      NULL::text AS entry_source,
      COALESCE(lr.bank_account_id, ba.id) AS bank_account_id,
      COALESCE(lr.bank_name, ba.bank_name, lr.mode) AS bank_label,
      ba.account_number,
      lr.created_at AS sort_ts
    FROM public.loan_repayments lr
    JOIN public.loans l ON l.id = lr.loan_id
    LEFT JOIN public.bank_accounts ba ON (
      ba.id = lr.bank_account_id
      OR (lr.bank_account_id IS NULL AND lr.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.business_id = v_biz_id AND ba.deleted_at IS NULL)
    )
    WHERE l.business_id = v_biz_id AND lr.deleted_at IS NULL
      AND (
        lr.principal > 0
        OR (lr.interest > 0 AND NOT EXISTS (SELECT 1 FROM public.expenses e WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL))
      )
      AND (
        (p_bank_account_id IS NOT NULL AND (
          lr.bank_account_id = p_bank_account_id
          OR (lr.bank_account_id IS NULL AND lr.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1 AND ba.id = p_bank_account_id)
        ))
        OR (p_bank_account_id IS NULL AND (lr.bank_account_id IS NOT NULL OR (lr.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE') AND v_active_bank_count = 1)))
      )
      AND (p_from_date IS NULL OR lr.repayment_date >= p_from_date)
      AND (p_to_date IS NULL OR lr.repayment_date <= p_to_date)

    UNION ALL

    -- 6. Money OUT: Contra Transfers FROM Bank
    SELECT
      mt.id::text AS id,
      mt.transfer_date AS txn_date,
      1 AS sort_priority,
      'TRANSFER_OUT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      mt.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      CASE WHEN mt.transfer_type = 'BANK_TO_CASH' THEN 'CASH' ELSE 'BANK' END AS mode,
      COALESCE(mt.reference, 'Withdrawal') AS ref_no,
      CASE
        WHEN mt.transfer_type = 'BANK_TO_CASH' THEN 'Cash Withdrawal (Contra)'
        ELSE 'Transfer to ' || COALESCE(tba.bank_name, 'Bank')
      END AS party_name,
      COALESCE(mt.notes, 'Internal Contra Transfer') AS description,
      NULL::text AS entry_source,
      mt.from_bank_account_id AS bank_account_id,
      fba.bank_name AS bank_label,
      fba.account_number,
      mt.created_at AS sort_ts
    FROM public.money_transfers mt
    JOIN public.bank_accounts fba ON fba.id = mt.from_bank_account_id AND fba.deleted_at IS NULL
    LEFT JOIN public.bank_accounts tba ON tba.id = mt.to_bank_account_id
    WHERE mt.business_id = v_biz_id AND mt.deleted_at IS NULL
      AND (p_bank_account_id IS NULL OR mt.from_bank_account_id = p_bank_account_id)
      AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
      AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
  ),
  combined_rows AS (
    SELECT * FROM opening_rows
    UNION ALL
    SELECT * FROM bank_txns
  ),
  ordered_rows AS (
    SELECT
      cr.*,
      SUM(cr.opening_impact + cr.in_amount - cr.out_amount) OVER (
        ORDER BY cr.sort_priority ASC, cr.txn_date ASC, cr.sort_ts ASC, cr.id ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      ) AS running_balance
    FROM combined_rows cr
  )
  SELECT
    COALESCE(SUM(in_amount), 0),
    COALESCE(SUM(out_amount), 0),
    COALESCE(
      jsonb_agg(
        to_jsonb(orw.*)
        ORDER BY orw.sort_priority ASC, orw.txn_date ASC, orw.sort_ts ASC, orw.id ASC
      ),
      '[]'::jsonb
    )
  INTO v_tot_in, v_tot_out, v_entries
  FROM ordered_rows orw;

  v_closing_balance := ROUND(v_opening_balance + v_tot_in - v_tot_out, 2);

  RETURN jsonb_build_object(
    'account_type', 'BANK',
    'bank_account_id', p_bank_account_id,
    'fy_label', v_target_fy,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'bank_accounts', v_accounts,
    'summary', jsonb_build_object(
      'opening_balance', v_opening_balance,
      'total_in', v_tot_in,
      'total_out', v_tot_out,
      'net_flow', ROUND(v_tot_in - v_tot_out, 2),
      'closing_balance', v_closing_balance,
      'current_balance', v_closing_balance
    ),
    'entries', v_entries,
    'transactions', v_entries,
    'total_count', jsonb_array_length(v_entries)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.bank_ledger(uuid, date, date) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.bank_ledger(uuid, date, date) TO authenticated;


-- C. Dedicated cash_ledger RPC with Mandatory First OPENING_BALANCE Entry & Running Cash Drawer Balance
CREATE OR REPLACE FUNCTION public.cash_ledger(
  p_from_date date DEFAULT NULL,
  p_to_date date DEFAULT NULL
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_summary_data jsonb;
  v_accounts jsonb := '[]'::jsonb;
  v_cash_summary jsonb;
  v_opening_balance numeric(14,2) := 0;
  v_ob_date date;
  v_ob_source text := 'MANUAL';
  v_ob_notes text := 'Initial Cash Opening Balance';
  v_ob_ref text;
  v_tot_in numeric(14,2) := 0;
  v_tot_out numeric(14,2) := 0;
  v_closing_balance numeric(14,2) := 0;
  v_entries jsonb := '[]'::jsonb;
  v_target_fy text;
  v_is_all_time boolean := (p_from_date IS NULL AND p_to_date IS NULL);
  v_ob_init public.opening_balance_entries%ROWTYPE;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only Owner can view cash ledger';
  END IF;

  v_target_fy := public.fy_label(COALESCE(p_from_date, p_to_date, v_today));
  v_summary_data := public.cash_bank_summary(p_from_date, p_to_date);
  v_accounts := COALESCE(v_summary_data->'bank_accounts', '[]'::jsonb);
  v_cash_summary := v_summary_data->'cash_in_hand';

  IF v_is_all_time THEN
    SELECT * INTO v_ob_init
    FROM public.opening_balance_entries
    WHERE business_id = v_biz_id AND account_type = 'CASH' AND entry_source = 'MANUAL' AND deleted_at IS NULL
    ORDER BY fy_label ASC
    LIMIT 1;

    v_opening_balance := COALESCE(v_ob_init.amount, (v_cash_summary->>'opening_balance')::numeric, 0.00);
    v_ob_date := COALESCE(v_ob_init.effective_date, (v_cash_summary->>'opening_balance_date')::date, v_today);
    v_ob_source := COALESCE(v_ob_init.entry_source, 'MANUAL');
    v_ob_notes := COALESCE(v_ob_init.notes, 'Initial Cash Opening Balance');
    v_ob_ref := v_ob_init.reference;
  ELSE
    v_opening_balance := COALESCE((v_cash_summary->>'opening_balance')::numeric, 0.00);
    v_ob_date := COALESCE((v_cash_summary->>'opening_balance_date')::date, p_from_date, v_today);
    v_ob_source := COALESCE(v_cash_summary->>'opening_balance_source', 'MANUAL');
    v_ob_notes := COALESCE(v_cash_summary->>'opening_balance_notes', 'Opening Balance');
    v_ob_ref := v_cash_summary->>'opening_balance_reference';
  END IF;

  WITH opening_row AS (
    SELECT
      'ob-cash-' || v_target_fy AS id,
      v_ob_date AS txn_date,
      0 AS sort_priority,
      'OPENING_BALANCE'::text AS txn_type,
      'OPENING'::text AS direction,
      0::numeric(14,2) AS in_amount,
      0::numeric(14,2) AS out_amount,
      v_opening_balance AS opening_impact,
      'OPENING'::text AS mode,
      COALESCE(v_ob_ref, 'OB-' || v_target_fy) AS ref_no,
      'Opening Balance'::text AS party_name,
      v_ob_notes AS description,
      v_ob_source AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      NULL::timestamptz AS sort_ts
  ),
  cash_txns AS (
    -- 1. Cash Receipts IN
    SELECT
      r.id::text AS id,
      r.receipt_date AS txn_date,
      1 AS sort_priority,
      'RECEIPT'::text AS txn_type,
      'IN'::text AS direction,
      r.amount AS in_amount,
      0::numeric(14,2) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CASH'::text AS mode,
      COALESCE(r.reference, r.number) AS ref_no,
      COALESCE(c.name, 'Other Income') AS party_name,
      COALESCE(r.notes, r.income_category, 'Customer Cash Receipt') AS description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      r.created_at AS sort_ts
    FROM public.receipts r
    LEFT JOIN public.customers c ON c.id = r.customer_id
    WHERE r.business_id = v_biz_id AND r.deleted_at IS NULL AND r.mode = 'CASH'
      AND (p_from_date IS NULL OR r.receipt_date >= p_from_date)
      AND (p_to_date IS NULL OR r.receipt_date <= p_to_date)

    UNION ALL

    -- 2. Cash Withdrawals from Bank IN
    SELECT
      mt.id::text AS id,
      mt.transfer_date AS txn_date,
      1 AS sort_priority,
      'TRANSFER_IN'::text AS txn_type,
      'IN'::text AS direction,
      mt.amount AS in_amount,
      0::numeric(14,2) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CONTRA'::text AS mode,
      COALESCE(mt.reference, 'Withdrawal') AS ref_no,
      'Withdrawn from ' || COALESCE(fba.bank_name, 'Bank') AS party_name,
      COALESCE(mt.notes, 'Bank to Cash Contra') AS description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      mt.created_at AS sort_ts
    FROM public.money_transfers mt
    LEFT JOIN public.bank_accounts fba ON fba.id = mt.from_bank_account_id
    WHERE mt.business_id = v_biz_id AND mt.deleted_at IS NULL AND mt.transfer_type = 'BANK_TO_CASH'
      AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
      AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)

    UNION ALL

    -- 3. Cash Vendor Payments OUT
    SELECT
      p.id::text AS id,
      p.payment_date AS txn_date,
      1 AS sort_priority,
      'PAYMENT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      p.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CASH'::text AS mode,
      COALESCE(p.notes, 'Vendor Pmt') AS ref_no,
      COALESCE(v.name, 'Vendor') AS party_name,
      p.description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      p.created_at AS sort_ts
    FROM public.payments p
    LEFT JOIN public.vendors v ON v.id = p.vendor_id
    WHERE p.business_id = v_biz_id AND p.deleted_at IS NULL AND p.mode = 'CASH'
      AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
      AND (p_to_date IS NULL OR p.payment_date <= p_to_date)

    UNION ALL

    -- 4. Cash Expenses OUT
    SELECT
      e.id::text AS id,
      e.expense_date AS txn_date,
      1 AS sort_priority,
      'EXPENSE'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      e.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CASH'::text AS mode,
      COALESCE(e.notes, 'Expense') AS ref_no,
      COALESCE(ec.name, 'Expense') AS party_name,
      e.description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      e.created_at AS sort_ts
    FROM public.expenses e
    LEFT JOIN public.expense_categories ec ON ec.id = e.category_id
    WHERE e.business_id = v_biz_id AND e.deleted_at IS NULL AND e.mode = 'CASH'
      AND (p_from_date IS NULL OR e.expense_date >= p_from_date)
      AND (p_to_date IS NULL OR e.expense_date <= p_to_date)

    UNION ALL

    -- 5. Cash Loan Principal Repayments OUT
    SELECT
      lr.id::text AS id,
      lr.repayment_date AS txn_date,
      1 AS sort_priority,
      'LOAN_REPAYMENT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      (
        lr.principal +
        CASE
          WHEN lr.interest > 0 AND NOT EXISTS (
            SELECT 1 FROM public.expenses e WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL
          ) THEN lr.interest
          ELSE 0
        END
      ) AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CASH'::text AS mode,
      COALESCE(lr.notes, 'Loan Principal') AS ref_no,
      l.lender_name AS party_name,
      'Loan Principal Repayment (' || lr.principal || ')' AS description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      lr.created_at AS sort_ts
    FROM public.loan_repayments lr
    JOIN public.loans l ON l.id = lr.loan_id
    WHERE l.business_id = v_biz_id AND lr.deleted_at IS NULL AND lr.mode = 'CASH'
      AND (
        lr.principal > 0
        OR (lr.interest > 0 AND NOT EXISTS (SELECT 1 FROM public.expenses e WHERE e.loan_repayment_id = lr.id AND e.deleted_at IS NULL))
      )
      AND (p_from_date IS NULL OR lr.repayment_date >= p_from_date)
      AND (p_to_date IS NULL OR lr.repayment_date <= p_to_date)

    UNION ALL

    -- 6. Cash Deposits to Bank OUT
    SELECT
      mt.id::text AS id,
      mt.transfer_date AS txn_date,
      1 AS sort_priority,
      'TRANSFER_OUT'::text AS txn_type,
      'OUT'::text AS direction,
      0::numeric(14,2) AS in_amount,
      mt.amount AS out_amount,
      0::numeric(14,2) AS opening_impact,
      'CONTRA'::text AS mode,
      COALESCE(mt.reference, 'Deposit') AS ref_no,
      'Deposited to ' || COALESCE(tba.bank_name, 'Bank') AS party_name,
      COALESCE(mt.notes, 'Cash to Bank Contra') AS description,
      NULL::text AS entry_source,
      NULL::uuid AS bank_account_id,
      'Cash in Hand'::text AS bank_label,
      mt.created_at AS sort_ts
    FROM public.money_transfers mt
    LEFT JOIN public.bank_accounts tba ON tba.id = mt.to_bank_account_id
    WHERE mt.business_id = v_biz_id AND mt.deleted_at IS NULL AND mt.transfer_type = 'CASH_TO_BANK'
      AND (p_from_date IS NULL OR mt.transfer_date >= p_from_date)
      AND (p_to_date IS NULL OR mt.transfer_date <= p_to_date)
  ),
  combined_rows AS (
    SELECT * FROM opening_row
    UNION ALL
    SELECT * FROM cash_txns
  ),
  ordered_rows AS (
    SELECT
      cr.*,
      SUM(cr.opening_impact + cr.in_amount - cr.out_amount) OVER (
        ORDER BY cr.sort_priority ASC, cr.txn_date ASC, cr.sort_ts ASC, cr.id ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      ) AS running_balance
    FROM combined_rows cr
  )
  SELECT
    COALESCE(SUM(in_amount), 0),
    COALESCE(SUM(out_amount), 0),
    COALESCE(
      jsonb_agg(
        to_jsonb(orw.*)
        ORDER BY orw.sort_priority ASC, orw.txn_date ASC, orw.sort_ts ASC, orw.id ASC
      ),
      '[]'::jsonb
    )
  INTO v_tot_in, v_tot_out, v_entries
  FROM ordered_rows orw;

  v_closing_balance := ROUND(v_opening_balance + v_tot_in - v_tot_out, 2);

  RETURN jsonb_build_object(
    'account_type', 'CASH',
    'bank_account_id', NULL,
    'fy_label', v_target_fy,
    'from_date', p_from_date,
    'to_date', p_to_date,
    'bank_accounts', v_accounts,
    'summary', jsonb_build_object(
      'opening_balance', v_opening_balance,
      'total_in', v_tot_in,
      'total_out', v_tot_out,
      'net_flow', ROUND(v_tot_in - v_tot_out, 2),
      'closing_balance', v_closing_balance,
      'current_balance', v_closing_balance
    ),
    'entries', v_entries,
    'transactions', v_entries,
    'total_count', jsonb_array_length(v_entries)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.cash_ledger(date, date) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.cash_ledger(date, date) TO authenticated;


-- ============================================================================
-- 8. Upgrade report() RPC with 'cash_bank' Opening/Closing Balance Report
--    (while keeping 'pnl' strictly cash-basis operating profit excluding opening balances)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.report(
  type text,
  params jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_fy text;
  v_from date;
  v_to date;
  v_data jsonb;
  v_period text;
  v_period_label text;
  v_biz public.businesses%ROWTYPE;

  -- P&L specific variables
  v_income numeric(14,2) := 0;
  v_payments numeric(14,2) := 0;
  v_expenses numeric(14,2) := 0;
  v_outgoing numeric(14,2) := 0;
  v_net_profit numeric(14,2) := 0;
  v_total_outstanding numeric(14,2) := 0;
  v_loans_taken numeric(14,2) := 0;
  v_principal_repaid numeric(14,2) := 0;
  v_interest_paid numeric(14,2) := 0;
  v_monthly_trend jsonb;
  v_expense_by_cat jsonb;
  v_income_by_cat jsonb;
  v_min_trend_date date;

  -- Cash & Bank Report variables
  v_cb jsonb;
  v_cb_rows jsonb := '[]'::jsonb;
  v_cb_open_total numeric(14,2) := 0;
  v_cb_in_total numeric(14,2) := 0;
  v_cb_out_total numeric(14,2) := 0;
  v_cb_close_total numeric(14,2) := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_biz
  FROM public.businesses
  WHERE id = v_biz_id;

  v_period := UPPER(COALESCE(params->>'period', ''));
  v_fy := params->>'fy_label';
  IF v_fy IS NULL THEN
    v_fy := public.fy_label(v_today);
  END IF;

  -- 1. Resolve Date Boundaries
  IF v_period = 'TODAY' THEN
    v_from := v_today;
    v_to := v_today;
    v_period_label := 'Today (' || to_char(v_today, 'DD Mon YYYY') || ')';
  ELSIF v_period = 'MONTH' THEN
    v_from := date_trunc('month', v_today)::date;
    v_to := (date_trunc('month', v_today) + interval '1 month - 1 day')::date;
    v_period_label := 'This Month (' || to_char(v_today, 'Mon YYYY') || ')';
  ELSIF v_period = 'CUSTOM' THEN
    v_from := COALESCE((params->>'from')::date, v_today);
    v_to := COALESCE((params->>'to')::date, v_today);
    v_period_label := to_char(v_from, 'DD Mon YYYY') || ' – ' || to_char(v_to, 'DD Mon YYYY');
  ELSIF v_period = 'ALL' OR (params->>'all_time')::boolean IS TRUE THEN
    v_from := '1970-01-01'::date;
    v_to := (v_today + interval '5 years')::date;
    v_period_label := 'All Time';
  ELSE
    v_from := (params->>'from')::date;
    v_to := (params->>'to')::date;

    IF v_from IS NULL AND v_to IS NULL THEN
      DECLARE
        v_start_year int := split_part(v_fy, '-', 1)::int;
      BEGIN
        v_from := make_date(v_start_year, 4, 1);
        v_to := make_date(v_start_year + 1, 3, 31);
      EXCEPTION WHEN OTHERS THEN
        v_from := date_trunc('year', v_today)::date;
        v_to := (date_trunc('year', v_today) + interval '1 year - 1 day')::date;
      END;
      v_period_label := 'FY ' || v_fy;
    ELSE
      v_period_label := to_char(v_from, 'DD Mon YYYY') || ' – ' || to_char(v_to, 'DD Mon YYYY');
    END IF;
  END IF;

  CASE LOWER(type)
    ----------------------------------------------------------------------------
    -- CASH & BANK OPENING / CLOSING BALANCES REPORT
    ----------------------------------------------------------------------------
    WHEN 'cash_bank' THEN
      v_cb := public.cash_bank_summary(
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END
      );

      WITH all_accts AS (
        SELECT
          'CASH'::text AS account_type,
          NULL::uuid AS id,
          'Cash in Hand'::text AS account_name,
          'Physical Cash Drawer'::text AS sub_label,
          COALESCE((v_cb->'cash_in_hand'->>'opening_balance')::numeric, 0) AS opening_balance,
          (v_cb->'cash_in_hand'->>'opening_balance_date')::date AS effective_date,
          COALESCE(v_cb->'cash_in_hand'->>'opening_balance_source', 'MANUAL') AS entry_source,
          v_cb->'cash_in_hand'->>'opening_balance_notes' AS opening_notes,
          COALESCE((v_cb->'cash_in_hand'->>'total_in')::numeric, 0) AS total_in,
          COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0) AS total_out,
          COALESCE((v_cb->'cash_in_hand'->>'current_balance')::numeric, 0) AS closing_balance,
          0 AS sort_idx
        UNION ALL
        SELECT
          'BANK'::text AS account_type,
          (elem->>'id')::uuid AS id,
          elem->>'bank_name' AS account_name,
          COALESCE(elem->>'account_name', '') || COALESCE(' · ' || NULLIF(elem->>'account_number', ''), '') AS sub_label,
          COALESCE((elem->>'opening_balance')::numeric, 0) AS opening_balance,
          (elem->>'opening_balance_date')::date AS effective_date,
          COALESCE(elem->>'opening_balance_source', 'MANUAL') AS entry_source,
          elem->>'opening_balance_notes' AS opening_notes,
          COALESCE((elem->>'total_in')::numeric, 0) AS total_in,
          COALESCE((elem->>'total_out')::numeric, 0) AS total_out,
          COALESCE((elem->>'current_balance')::numeric, 0) AS closing_balance,
          1 AS sort_idx
        FROM jsonb_array_elements(COALESCE(v_cb->'bank_accounts', '[]'::jsonb)) elem
      )
      SELECT
        COALESCE(jsonb_agg(to_jsonb(a.*) ORDER BY a.sort_idx ASC, a.account_name ASC), '[]'::jsonb),
        COALESCE(SUM(a.opening_balance), 0),
        COALESCE(SUM(a.total_in), 0),
        COALESCE(SUM(a.total_out), 0),
        COALESCE(SUM(a.closing_balance), 0)
      INTO v_cb_rows, v_cb_open_total, v_cb_in_total, v_cb_out_total, v_cb_close_total
      FROM all_accts a;

      RETURN jsonb_build_object(
        'type', 'cash_bank',
        'fy_label', v_cb->>'fy_label',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_opening_balance', v_cb_open_total,
        'total_in', v_cb_in_total,
        'total_out', v_cb_out_total,
        'total_closing_balance', v_cb_close_total,
        'total_liquid_funds', v_cb_close_total,
        'rows', v_cb_rows,
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      );

    ----------------------------------------------------------------------------
    -- CUSTOMER LEDGER REPORT
    ----------------------------------------------------------------------------
    WHEN 'customer_ledger' THEN
      v_data := public.party_ledger_report(
        'CUSTOMER',
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END,
        params->>'search'
      );
      RETURN v_data || jsonb_build_object(
        'period', v_period,
        'period_label', v_period_label,
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      );

    ----------------------------------------------------------------------------
    -- VENDOR LEDGER REPORT
    ----------------------------------------------------------------------------
    WHEN 'vendor_ledger' THEN
      v_data := public.party_ledger_report(
        'VENDOR',
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END,
        params->>'search'
      );
      RETURN v_data || jsonb_build_object(
        'period', v_period,
        'period_label', v_period_label,
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      );

    ----------------------------------------------------------------------------
    -- 1. PROFIT & LOSS (BR-1: Cash-basis, loans & opening balances excluded)
    ----------------------------------------------------------------------------
    WHEN 'pnl' THEN
      SELECT COALESCE(SUM(amount), 0) INTO v_income
      FROM public.receipts
      WHERE business_id = v_biz_id AND receipt_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      SELECT COALESCE(SUM(amount), 0) INTO v_payments
      FROM public.payments
      WHERE business_id = v_biz_id AND payment_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      SELECT COALESCE(SUM(amount), 0) INTO v_expenses
      FROM public.expenses
      WHERE business_id = v_biz_id AND expense_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      v_outgoing := v_payments + v_expenses;
      v_net_profit := v_income - v_outgoing;

      SELECT COALESCE(SUM(amount), 0) INTO v_loans_taken
      FROM public.loans
      WHERE business_id = v_biz_id AND loan_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      SELECT
        COALESCE(SUM(principal), 0),
        COALESCE(SUM(interest), 0)
      INTO
        v_principal_repaid,
        v_interest_paid
      FROM public.loan_repayments
      WHERE business_id = v_biz_id AND repayment_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      WITH exp_grouped AS (
        SELECT
          ec.name AS category_name,
          COALESCE(SUM(e.amount), 0) AS total
        FROM public.expense_categories ec
        JOIN public.expenses e ON e.category_id = ec.id
        WHERE ec.business_id = v_biz_id
          AND e.expense_date BETWEEN v_from AND v_to
          AND e.deleted_at IS NULL
        GROUP BY ec.name
        ORDER BY total DESC
      )
      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'category_name', eg.category_name,
            'total', eg.total
          )
        ),
        '[]'::jsonb
      )
      INTO v_expense_by_cat
      FROM exp_grouped eg;

      WITH inc_grouped AS (
        SELECT
          r.kind,
          r.income_category,
          COALESCE(SUM(r.amount), 0) AS total
        FROM public.receipts r
        WHERE r.business_id = v_biz_id
          AND r.receipt_date BETWEEN v_from AND v_to
          AND r.deleted_at IS NULL
        GROUP BY r.kind, r.income_category
        ORDER BY total DESC
      )
      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'kind', ig.kind,
            'category', ig.income_category,
            'total', ig.total
          )
        ),
        '[]'::jsonb
      )
      INTO v_income_by_cat
      FROM inc_grouped ig;

      IF v_period = 'ALL' THEN
        SELECT COALESCE(MIN(receipt_date), date_trunc('year', v_today)::date)
        INTO v_min_trend_date
        FROM public.receipts
        WHERE business_id = v_biz_id AND deleted_at IS NULL;
      ELSE
        v_min_trend_date := v_from;
      END IF;

      WITH months AS (
        SELECT generate_series(
          date_trunc('month', v_min_trend_date),
          date_trunc('month', v_to),
          '1 month'::interval
        )::date AS m_start
      ),
      monthly_calc AS (
        SELECT
          to_char(m.m_start, 'Mon YYYY') AS month_label,
          m.m_start,
          COALESCE((
            SELECT SUM(r.amount)
            FROM public.receipts r
            WHERE r.business_id = v_biz_id
              AND r.receipt_date >= m.m_start
              AND r.receipt_date < (m.m_start + interval '1 month')::date
              AND r.deleted_at IS NULL
          ), 0) AS income,
          COALESCE((
            SELECT SUM(p.amount)
            FROM public.payments p
            WHERE p.business_id = v_biz_id
              AND p.payment_date >= m.m_start
              AND p.payment_date < (m.m_start + interval '1 month')::date
              AND p.deleted_at IS NULL
          ), 0)
          +
          COALESCE((
            SELECT SUM(e.amount)
            FROM public.expenses e
            WHERE e.business_id = v_biz_id
              AND e.expense_date >= m.m_start
              AND e.expense_date < (m.m_start + interval '1 month')::date
              AND e.deleted_at IS NULL
          ), 0) AS outgoing
        FROM months m
      )
      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'month', mc.month_label,
            'income', mc.income,
            'outgoing', mc.outgoing,
            'profit', (mc.income - mc.outgoing)
          )
          ORDER BY mc.m_start ASC
        ),
        '[]'::jsonb
      )
      INTO v_monthly_trend
      FROM monthly_calc mc;

      SELECT COALESCE(SUM(total - paid_amount), 0)
      INTO v_total_outstanding
      FROM public.invoices
      WHERE business_id = v_biz_id AND status = 'ACTIVE' AND deleted_at IS NULL;

      RETURN jsonb_build_object(
        'type', 'pnl',
        'fy_label', v_fy,
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'income', v_income,
        'outgoing', v_outgoing,
        'payments', v_payments,
        'expenses', v_expenses,
        'net_profit', v_net_profit,
        'total_outstanding', v_total_outstanding,
        'loans', jsonb_build_object(
          'taken', v_loans_taken,
          'principal_repaid', v_principal_repaid,
          'interest_paid', v_interest_paid
        ),
        'expense_categories', v_expense_by_cat,
        'income_categories', v_income_by_cat,
        'monthly_trend', v_monthly_trend,
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      );

    ----------------------------------------------------------------------------
    -- 2. INVOICES REPORT (Enhanced with status-wise filtering)
    ----------------------------------------------------------------------------
    WHEN 'invoices' THEN
      WITH inv_base AS (
        SELECT
          i.id,
          i.number,
          i.invoice_date,
          i.due_date,
          i.party_name,
          i.party_mobile,
          i.subtotal,
          i.discount_amount,
          i.total,
          i.paid_amount,
          (i.total - i.paid_amount) AS balance,
          i.status,
          CASE
            WHEN i.status = 'ACTIVE' AND (i.total > i.paid_amount) AND i.due_date < v_today THEN true
            ELSE false
          END AS is_overdue
        FROM public.invoices i
        WHERE i.business_id = v_biz_id
          AND i.deleted_at IS NULL
          AND i.invoice_date BETWEEN v_from AND v_to
      ),
      inv_list AS (
        SELECT *
        FROM inv_base i
        WHERE (
          params->>'status' IS NULL
          OR UPPER(params->>'status') = 'ALL'
          OR (UPPER(params->>'status') = 'PAID' AND i.status = 'ACTIVE' AND (i.balance = 0 OR i.paid_amount >= i.total))
          OR (UPPER(params->>'status') = 'UNPAID' AND i.status = 'ACTIVE' AND i.paid_amount = 0)
          OR (UPPER(params->>'status') = 'PARTIAL' AND i.status = 'ACTIVE' AND i.paid_amount > 0 AND i.paid_amount < i.total)
          OR (UPPER(params->>'status') = 'OVERDUE' AND i.status = 'ACTIVE' AND i.is_overdue = true)
          OR (UPPER(params->>'status') = 'CANCELLED' AND i.status = 'CANCELLED')
          OR (i.status = params->>'status')
        )
        ORDER BY i.invoice_date DESC, i.number DESC
      )
      SELECT jsonb_build_object(
        'type', 'invoices',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'status_filter', COALESCE(params->>'status', 'ALL'),
        'total_billed', COALESCE(SUM(total), 0),
        'total_paid', COALESCE(SUM(paid_amount), 0),
        'total_balance', COALESCE(SUM(balance), 0),
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(inv_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM inv_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 3. RECEIPTS REPORT
    ----------------------------------------------------------------------------
    WHEN 'receipts' THEN
      WITH rec_list AS (
        SELECT
          r.id,
          r.number,
          r.receipt_date,
          c.name AS customer_name,
          r.amount,
          r.mode,
          r.kind,
          r.income_category,
          r.reference,
          r.unallocated_amount
        FROM public.receipts r
        LEFT JOIN public.customers c ON c.id = r.customer_id
        WHERE r.business_id = v_biz_id
          AND r.deleted_at IS NULL
          AND r.receipt_date BETWEEN v_from AND v_to
          AND (params->>'mode' IS NULL OR r.mode = params->>'mode')
          AND (params->>'kind' IS NULL OR r.kind = params->>'kind')
        ORDER BY r.receipt_date DESC, r.number DESC
      )
      SELECT jsonb_build_object(
        'type', 'receipts',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0),
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(rec_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM rec_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 4. PAYMENTS REPORT
    ----------------------------------------------------------------------------
    WHEN 'payments' THEN
      WITH pay_list AS (
        SELECT
          p.id,
          p.payment_date,
          v.name AS vendor_name,
          p.description,
          i.number AS invoice_number,
          p.amount,
          p.mode,
          p.notes
        FROM public.payments p
        JOIN public.vendors v ON v.id = p.vendor_id
        LEFT JOIN public.invoices i ON i.id = p.invoice_id
        WHERE p.business_id = v_biz_id
          AND p.deleted_at IS NULL
          AND p.payment_date BETWEEN v_from AND v_to
          AND (params->>'vendor_id' IS NULL OR p.vendor_id = (params->>'vendor_id')::uuid)
        ORDER BY p.payment_date DESC
      )
      SELECT jsonb_build_object(
        'type', 'payments',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0),
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(pay_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM pay_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 5. EXPENSES REPORT
    ----------------------------------------------------------------------------
    WHEN 'expenses' THEN
      WITH exp_list AS (
        SELECT
          e.id,
          e.expense_date,
          ec.name AS category_name,
          e.description,
          e.amount,
          e.mode,
          e.payee,
          e.notes
        FROM public.expenses e
        JOIN public.expense_categories ec ON ec.id = e.category_id
        WHERE e.business_id = v_biz_id
          AND e.deleted_at IS NULL
          AND e.expense_date BETWEEN v_from AND v_to
          AND (params->>'category_id' IS NULL OR e.category_id = (params->>'category_id')::uuid)
        ORDER BY e.expense_date DESC
      )
      SELECT jsonb_build_object(
        'type', 'expenses',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0),
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(exp_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM exp_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 6. OUTSTANDING DUES REPORT
    ----------------------------------------------------------------------------
    WHEN 'outstanding' THEN
      WITH dues_query AS (
        SELECT
          c.id,
          c.name AS customer_name,
          c.mobile AS customer_mobile,
          c.type AS customer_type,
          COALESCE(SUM(i.total), 0) AS total_billed,
          COALESCE(SUM(i.paid_amount), 0) AS total_paid,
          COALESCE(SUM(i.total - i.paid_amount), 0) AS balance,
          COALESCE(SUM(CASE WHEN i.due_date < v_today THEN (i.total - i.paid_amount) ELSE 0 END), 0) AS overdue_balance,
          MIN(i.invoice_date) AS oldest_invoice_date
        FROM public.customers c
        JOIN public.invoices i ON i.customer_id = c.id
        WHERE c.business_id = v_biz_id
          AND c.deleted_at IS NULL
          AND i.business_id = v_biz_id
          AND i.status = 'ACTIVE'
          AND i.deleted_at IS NULL
          AND (i.total > i.paid_amount)
          AND (v_period = 'ALL' OR i.invoice_date BETWEEN v_from AND v_to)
        GROUP BY c.id, c.name, c.mobile, c.type
        HAVING COALESCE(SUM(i.total - i.paid_amount), 0) > 0
        ORDER BY balance DESC
      )
      SELECT jsonb_build_object(
        'type', 'outstanding',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_outstanding', COALESCE(SUM(balance), 0),
        'total_balance', COALESCE(SUM(balance), 0),
        'total_overdue', COALESCE(SUM(overdue_balance), 0),
        'customer_count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(dues_query.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM dues_query;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 7. LOANS REPORT
    ----------------------------------------------------------------------------
    WHEN 'loans' THEN
      WITH loan_list AS (
        SELECT
          l.id,
          l.lender_name,
          l.loan_date,
          l.amount AS taken_amount,
          COALESCE(SUM(lr.principal), 0) AS principal_repaid,
          COALESCE(SUM(lr.interest), 0) AS interest_paid,
          (l.amount - COALESCE(SUM(lr.principal), 0)) AS current_outstanding
        FROM public.loans l
        LEFT JOIN public.loan_repayments lr ON lr.loan_id = l.id AND lr.deleted_at IS NULL
          AND (v_period = 'ALL' OR lr.repayment_date BETWEEN v_from AND v_to)
        WHERE l.business_id = v_biz_id
          AND l.deleted_at IS NULL
          AND (
            v_period = 'ALL'
            OR l.loan_date BETWEEN v_from AND v_to
            OR EXISTS (
              SELECT 1 FROM public.loan_repayments r
              WHERE r.loan_id = l.id AND r.deleted_at IS NULL AND r.repayment_date BETWEEN v_from AND v_to
            )
          )
        GROUP BY l.id, l.lender_name, l.loan_date, l.amount
        ORDER BY l.loan_date DESC
      )
      SELECT jsonb_build_object(
        'type', 'loans',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_taken', COALESCE(SUM(taken_amount), 0),
        'total_principal_repaid', COALESCE(SUM(principal_repaid), 0),
        'total_outstanding', COALESCE(SUM(current_outstanding), 0),
        'rows', COALESCE(jsonb_agg(to_jsonb(loan_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM loan_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 8. JOBS REPORT
    ----------------------------------------------------------------------------
    WHEN 'jobs' THEN
      WITH job_list AS (
        SELECT
          j.id,
          j.job_type_name,
          j.party_name,
          j.applicant_name,
          j.amount,
          j.deadline_date,
          j.status,
          m.name AS assigned_staff_name,
          i.number AS invoice_number,
          i.invoice_date
        FROM public.jobs j
        JOIN public.invoices i ON i.id = j.invoice_id
        LEFT JOIN public.members m ON m.id = j.assigned_staff_id
        WHERE j.business_id = v_biz_id
          AND j.deleted_at IS NULL
          AND (v_period = 'ALL' OR i.invoice_date BETWEEN v_from AND v_to)
          AND (params->>'status' IS NULL OR j.status = params->>'status')
        ORDER BY j.deadline_date ASC
      )
      SELECT jsonb_build_object(
        'type', 'jobs',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(job_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM job_list;

      RETURN v_data;

    ----------------------------------------------------------------------------
    -- 9. COMMISSION REPORT
    ----------------------------------------------------------------------------
    WHEN 'commission' THEN
      WITH comm_list AS (
        SELECT
          ce.id,
          m.name AS staff_name,
          j.job_type_name,
          ce.base_amount,
          ce.percent,
          ce.amount,
          ce.status,
          ce.earned_at
        FROM public.commission_entries ce
        JOIN public.members m ON m.id = ce.staff_id
        JOIN public.jobs j ON j.id = ce.job_id
        WHERE ce.business_id = v_biz_id
          AND ce.deleted_at IS NULL
          AND (params->>'staff_id' IS NULL OR ce.staff_id = (params->>'staff_id')::uuid)
          AND (
            v_period = 'ALL'
            OR (ce.earned_at IS NOT NULL AND ce.earned_at::date BETWEEN v_from AND v_to)
            OR (ce.earned_at IS NULL AND ce.created_at::date BETWEEN v_from AND v_to)
          )
        ORDER BY ce.created_at DESC
      )
      SELECT jsonb_build_object(
        'type', 'commission',
        'from', v_from,
        'to', v_to,
        'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0),
        'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(comm_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id,
          'name', v_biz.name,
          'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile,
          'email', v_biz.email,
          'address', v_biz.address,
          'upi_id', v_biz.upi_id
        )
      )
      INTO v_data
      FROM comm_list;

      RETURN v_data;

    ELSE
      RAISE EXCEPTION 'UNKNOWN_REPORT_TYPE' USING ERRCODE = 'P0001';
  END CASE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.report(text, jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.report(text, jsonb) TO authenticated;
