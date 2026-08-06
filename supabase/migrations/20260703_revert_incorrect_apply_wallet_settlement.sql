-- ============================================================================
-- 2026-07-03 — REVERTIR liquidación incorrecta apply_wallet_to_debt_admin
--
-- INCIDENTE:
--   Se ejecutó apply_wallet_to_debt_admin (portal-nuevo-cliente) que:
--     · Marcó 18 tickets como paid/partial con payment_method='balance'
--     · Escribió students.balance directo (viola SSOT Regla #10)
--     · NO tocó wallet_balance ni wallet_transactions
--
-- LIQUIDACIONES AFECTADAS:
--   SAL-20260703-862B43 → Matias (31518df9-...) — 9 tickets, S/ 91.00
--   SAL-20260703-7BE3AE → Mia     (5050fce3-...) — 9 tickets, S/ 67.50
--
-- SEGURIDAD SUNAT:
--   Los 18 tickets tienen billing_status='excluded' (nunca 'sent') → reversión OK.
--
-- EFECTO ESPERADO POST-REVERT:
--   · tickets → payment_status='pending', payment_method=NULL
--   · students.balance vía fn_sync_student_balance → ~91 / ~67.50
--   · wallet_balance intacto (~85.50 / ~56.50)
--   · deuda pendiente restaurada (~268 / ~262.50)
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_count           int;
  v_matias_id       uuid := '31518df9-25dc-481b-b508-ef4a03c08d2f';
  v_mia_id          uuid := '5050fce3-b428-4f2a-81cf-cb0286c80492';
  v_parent_id       uuid := '744ea48b-ddef-427a-90db-53f767d02ab7';
  v_matias_balance  numeric;
  v_mia_balance     numeric;
  v_matias_wallet   numeric;
  v_mia_wallet      numeric;
  v_matias_debt     numeric;
  v_mia_debt        numeric;
BEGIN
  SELECT COUNT(*)
    INTO v_count
  FROM public.transactions
  WHERE metadata->>'settlement_ref' IN ('SAL-20260703-862B43', 'SAL-20260703-7BE3AE')
    AND payment_status IN ('paid', 'partial');

  IF v_count = 0 THEN
    RAISE NOTICE 'REVERT SKIP: no hay tickets con esas liquidaciones (ya revertido o idempotente).';
    RETURN;
  END IF;

  IF v_count <> 18 THEN
    RAISE EXCEPTION
      'REVERT ABORT: se esperaban 18 tickets, se encontraron %. Revisar manualmente.',
      v_count;
  END IF;

  -- ── Revertir los 18 tickets (16 paid + 2 partial) a pending limpio ───────
  -- Todo lo que la RPC incorrecta escribió vino 100% de wallet, sin abono previo
  -- legítimo (settlement_ref confirma que ambos partial fueron generados por ella).
  UPDATE public.transactions t
  SET
    payment_status = 'pending',
    payment_method = NULL,
    metadata       = (
      COALESCE(t.metadata, '{}'::jsonb)
      - 'settled_with_wallet'
      - 'settlement_ref'
      - 'settled_at'
      - 'settled_by'
      - 'wallet_amount_applied'
      - 'partial_paid_amount'
      - 'partial_paid_at'
      - 'partial_paid_by'
      - 'partial_paid_method'
      - 'applied_via'
    )
  WHERE t.metadata->>'settlement_ref' IN ('SAL-20260703-862B43', 'SAL-20260703-7BE3AE')
    AND t.payment_status IN ('paid', 'partial');

  -- ── Re-sincronizar prepago (SSOT Regla #10) ───────────────────────────────
  PERFORM public.fn_sync_student_balance(v_matias_id);
  PERFORM public.fn_sync_student_balance(v_mia_id);

  -- ── Verificaciones ────────────────────────────────────────────────────────
  SELECT balance, wallet_balance INTO v_matias_balance, v_matias_wallet
  FROM public.students WHERE id = v_matias_id;

  SELECT balance, wallet_balance INTO v_mia_balance, v_mia_wallet
  FROM public.students WHERE id = v_mia_id;

  SELECT COALESCE(SUM(ABS(amount)), 0) INTO v_matias_debt
  FROM public.transactions
  WHERE student_id = v_matias_id
    AND type = 'purchase'
    AND NOT COALESCE(is_deleted, false)
    AND payment_status IN ('pending', 'partial');

  SELECT COALESCE(SUM(ABS(amount)), 0) INTO v_mia_debt
  FROM public.transactions
  WHERE student_id = v_mia_id
    AND type = 'purchase'
    AND NOT COALESCE(is_deleted, false)
    AND payment_status IN ('pending', 'partial');

  IF EXISTS (
    SELECT 1 FROM public.transactions
    WHERE metadata->>'settlement_ref' IN ('SAL-20260703-862B43', 'SAL-20260703-7BE3AE')
  ) THEN
    RAISE EXCEPTION 'REVERT FAIL: aún quedan claves settlement_ref en metadata.';
  END IF;

  -- Auditoría (best-effort)
  BEGIN
    INSERT INTO public.huella_digital_logs (
      usuario_id,
      accion,
      modulo,
      contexto,
      school_id,
      creado_at
    )
    SELECT
      v_parent_id,
      'REVERT_INCORRECT_WALLET_SETTLEMENT',
      'PORTAL_PADRES',
      jsonb_build_object(
        'settlement_refs', jsonb_build_array('SAL-20260703-862B43', 'SAL-20260703-7BE3AE'),
        'tickets_reverted', v_count,
        'matias_balance_after', v_matias_balance,
        'mia_balance_after', v_mia_balance,
        'matias_wallet_unchanged', v_matias_wallet,
        'mia_wallet_unchanged', v_mia_wallet,
        'matias_debt_after', v_matias_debt,
        'mia_debt_after', v_mia_debt,
        'reason', 'apply_wallet_to_debt_admin violó SSOT — reversión manual autorizada'
      ),
      s.school_id,
      now()
    FROM public.students s
    WHERE s.id = v_matias_id
    LIMIT 1;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'huella_digital_logs no registrado: %', SQLERRM;
  END;

  RAISE NOTICE 'REVERT OK — Matias balance=%, wallet=%, deuda=%',
    v_matias_balance, v_matias_wallet, v_matias_debt;
  RAISE NOTICE 'REVERT OK — Mia balance=%, wallet=%, deuda=%',
    v_mia_balance, v_mia_wallet, v_mia_debt;
END;
$$;

-- ── Eliminar RPCs incorrectas (portal-nuevo-cliente) ────────────────────────
DROP FUNCTION IF EXISTS public.apply_wallet_to_debt(UUID, UUID[]);
DROP FUNCTION IF EXISTS public.apply_wallet_to_debt_admin(UUID, UUID, UUID[]);

COMMIT;

SELECT '20260703_revert_incorrect_apply_wallet_settlement — ejecutado' AS resultado;
