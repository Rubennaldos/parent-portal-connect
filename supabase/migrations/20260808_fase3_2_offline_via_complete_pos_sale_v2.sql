-- ============================================================================
-- FASE 3.2 — Subida offline = mismo camino que venta online
-- Fecha: 2026-08-08
-- Plan: docs/PLAN-VENTAS-OFFLINE.md
-- Depende de: FASE 1.1, 1.2, 2.2 + complete_pos_sale_v2 (v2.4+)
-- ============================================================================
--
-- PROBLEMA:
--   apply_offline_queued_sale era un atajo (inserts directos) sin stock,
--   kardex, precios SSOT, saldo invisible ni sales completo.
--
-- SOLUCIÓN (sin fideo, sin segundo cerebro):
--   1) Este RPC SOLO adapta la cola → complete_pos_sale_v2.
--   2) Precios, stock, kardex, topes, ticket y sales los decide el RPC online.
--   3) Candado: p_idempotency_key = offline:{uuid} (mismo contrato FASE 1.1).
--   4) NO se toca Izipay / webhooks / fn_sync_student_balance.
--   5) NO se reescribe complete_pos_sale_v2 (se llama, no se copia).
--
-- CONTRATO p_payload (mínimo):
--   lines          jsonb[]  — mismo formato que complete_pos_sale_v2
--   client_mode    text
--   cashier_id     uuid
--   student_id     uuid? / teacher_id uuid?
--   payment_method text?    — solo genérico; alumno/profesor → NULL en el RPC
--   billing_data   jsonb?   — default ticket
--   payment_details jsonb?  — auditoría (offline_id, synced_from_offline)
--   created_at     text?    — marca temporal offline (auditoría)
-- ============================================================================


CREATE OR REPLACE FUNCTION public.apply_offline_queued_sale(
  p_school_id  uuid,
  p_offline_id text,
  p_payload    jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id     uuid := auth.uid();
  v_actor_role   text;
  v_key          text;
  v_cashier_id   uuid;
  v_client_mode  text;
  v_student_id   uuid;
  v_teacher_id   uuid;
  v_lines        jsonb;
  v_pay_method   text;
  v_billing      jsonb;
  v_pay_meta     jsonb;
  v_cash_session uuid;
  v_today_lima   date;
  v_result       jsonb;
  v_tx_id        uuid;
BEGIN
  -- ── 0. Autorización ──────────────────────────────────────────────────────
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Usuario no autenticado.';
  END IF;

  SELECT role INTO v_actor_role
  FROM profiles
  WHERE id = v_actor_id;

  IF v_actor_role IS NULL OR v_actor_role NOT IN (
    'admin_general', 'superadmin', 'gestor_unidad', 'cajero', 'operador_caja'
  ) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Rol % no autorizado para sincronizar venta offline.', v_actor_role;
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_SCHOOL_REQUIRED: school_id es obligatorio.';
  END IF;

  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'OFFLINE_SALE_PAYLOAD_INVALID: p_payload debe ser un objeto JSON.';
  END IF;

  v_key := public.fn_pos_offline_idempotency_key(p_offline_id);

  -- ── 1. Validar identidad de cajero ───────────────────────────────────────
  BEGIN
    v_cashier_id := NULLIF(p_payload->>'cashier_id', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CASHIER_INVALID: cashier_id inválido';
  END;

  IF v_cashier_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CASHIER_REQUIRED: cashier_id es obligatorio.';
  END IF;

  IF v_cashier_id IS DISTINCT FROM v_actor_id
     AND v_actor_role NOT IN ('admin_general', 'superadmin') THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Solo el cajero dueño (o admin) puede sincronizar esta venta.';
  END IF;

  v_client_mode := COALESCE(NULLIF(btrim(p_payload->>'client_mode'), ''), 'generic');
  IF v_client_mode NOT IN ('student', 'teacher', 'generic') THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CLIENT_MODE_INVALID: %', v_client_mode;
  END IF;

  BEGIN
    v_student_id := NULLIF(p_payload->>'student_id', '')::uuid;
    v_teacher_id := NULLIF(p_payload->>'teacher_id', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OFFLINE_SALE_PARTY_INVALID: student_id/teacher_id inválido';
  END;

  -- ── 2. Líneas: mismas que complete_pos_sale_v2 (precios los recalcula él) ─
  v_lines := COALESCE(p_payload->'lines', '[]'::jsonb);
  IF jsonb_typeof(v_lines) <> 'array' OR jsonb_array_length(v_lines) = 0 THEN
    RAISE EXCEPTION 'OFFLINE_SALE_LINES_EMPTY: faltan líneas para complete_pos_sale_v2.';
  END IF;

  v_pay_method := NULLIF(btrim(COALESCE(p_payload->>'payment_method', '')), '');
  v_billing := COALESCE(p_payload->'billing_data', jsonb_build_object('document_type', 'ticket'));

  v_pay_meta := COALESCE(p_payload->'payment_details', '{}'::jsonb)
    || jsonb_build_object(
      'synced_from_offline', true,
      'offline_id', lower(btrim(p_offline_id)),
      'offline_created_at', COALESCE(p_payload->>'created_at', NULL),
      'idempotency_key', v_key,
      'temp_ticket_code', COALESCE(p_payload->>'temp_ticket_code', NULL)
    );

  -- ── 3. Sesión de caja abierta (reloj Lima) — si existe, se adjunta ───────
  v_today_lima := (timezone('America/Lima', now()))::date;

  SELECT cs.id
  INTO   v_cash_session
  FROM   cash_sessions cs
  WHERE  cs.school_id = p_school_id
    AND  cs.status = 'open'
    AND  (
      cs.session_date = v_today_lima
      OR DATE(cs.opened_at AT TIME ZONE 'America/Lima') = v_today_lima
    )
  ORDER BY cs.opened_at DESC
  LIMIT 1;

  -- Admin puede sincronizar sin sesión; cajero sin caja abierta → error claro.
  IF v_cash_session IS NULL
     AND v_actor_role NOT IN ('admin_general', 'superadmin') THEN
    RAISE EXCEPTION
      'NO_OPEN_SESSION: Abrí caja en esta sede antes de sincronizar ventas offline.';
  END IF;

  -- ── 4. MISMO CEREBRO QUE VENTA ONLINE ────────────────────────────────────
  v_result := public.complete_pos_sale_v2(
    p_school_id,
    v_cashier_id,
    v_lines,
    v_client_mode,
    CASE WHEN v_client_mode = 'student' THEN v_student_id ELSE NULL END,
    CASE WHEN v_client_mode = 'teacher' THEN v_teacher_id ELSE NULL END,
    CASE
      WHEN v_client_mode IN ('student', 'teacher') THEN NULL
      ELSE COALESCE(v_pay_method, 'efectivo')
    END,
    v_pay_meta,
    v_billing,
    v_key,                 -- candado offline:{uuid}
    NULL,                 -- cash_given
    '[]'::jsonb,           -- payment_splits
    v_cash_session
  );

  -- ── 5. Marcar clave como origen offline (auditoría FASE 1.1) ─────────────
  UPDATE public.pos_idempotency_keys
  SET    source = 'offline'
  WHERE  school_id = p_school_id
    AND  idempotency_key = v_key
    AND  source IS DISTINCT FROM 'offline';

  v_tx_id := NULLIF(v_result->>'transaction_id', '')::uuid;

  IF COALESCE((v_result->>'idempotent_hit')::boolean, false) THEN
    -- Clave reclamada pero venta aún en vuelo → no marcar synced en cliente.
    IF v_tx_id IS NULL THEN
      RETURN jsonb_build_object(
        'ok',                 false,
        'idempotent_hit',     true,
        'duplicate_rejected', false,
        'in_progress',        true,
        'idempotency_key',    v_key,
        'transaction_id',     NULL,
        'message',            'Venta offline en proceso en el servidor. Reintentá en unos segundos.',
        'via',                'complete_pos_sale_v2'
      );
    END IF;

    RETURN jsonb_build_object(
      'ok',                 true,
      'idempotent_hit',     true,
      'duplicate_rejected', true,
      'idempotency_key',    v_key,
      'transaction_id',     v_tx_id,
      'ticket_code',        v_result->>'ticket_code',
      'total',              NULLIF(v_result->>'total', '')::numeric,
      'message',            'Venta offline ya registrada. No se duplica.',
      'via',                'complete_pos_sale_v2'
    );
  END IF;

  IF NOT COALESCE((v_result->>'ok')::boolean, false) OR v_tx_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_APPLY_FAILED: %',
      COALESCE(v_result->>'error', v_result::text);
  END IF;

  RETURN jsonb_build_object(
    'ok',                 true,
    'idempotent_hit',     false,
    'duplicate_rejected', false,
    'idempotency_key',    v_key,
    'transaction_id',     v_tx_id,
    'ticket_code',        v_result->>'ticket_code',
    'total',              NULLIF(v_result->>'total', '')::numeric,
    'payment_status',     v_result->>'payment_status',
    'balance_after',      NULLIF(v_result->>'balance_after', '')::numeric,
    'business_date_lima', v_result->>'business_date_lima',
    'via',                'complete_pos_sale_v2'
  );
END;
$$;


COMMENT ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) IS
  'FASE 3.2 — Adaptador de cola offline → complete_pos_sale_v2. '
  'Sin atajo de inserts. Candado offline:{uuid}. Stock/precios/kardex/sales = mismo camino online.';

REVOKE ALL ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) TO authenticated;


SELECT '✅ FASE 3.2 — apply_offline_queued_sale delega en complete_pos_sale_v2' AS status;
