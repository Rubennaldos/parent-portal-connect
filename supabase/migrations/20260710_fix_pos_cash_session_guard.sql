-- =====================================================================
-- SUPERSEDED por 20260710_cash_sessions_operational_contract.sql
-- Se conserva solo como historial. No aplicar sola en producción.
-- El contrato definitivo restaura RLS V7.2 + vista operativa + RPCs.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.get_open_cash_session(p_school_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   DATE := (timezone('America/Lima', now()))::date;
  v_role    TEXT := public.fn_cash_caller_role();
  v_session cash_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Debes iniciar sesión.';
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_SCHOOL: school_id requerido.';
  END IF;

  IF v_role NOT IN ('admin_general', 'superadmin') THEN
    IF NOT EXISTS (
      SELECT 1 FROM profiles
      WHERE id = auth.uid()
        AND school_id = p_school_id
    ) THEN
      RAISE EXCEPTION 'UNAUTHORIZED_SCHOOL: No tienes acceso a esta sede.';
    END IF;
  END IF;

  -- 1) Match exacto por session_date (día fiscal Lima)
  SELECT * INTO v_session
  FROM cash_sessions
  WHERE school_id = p_school_id
    AND session_date = v_today
    AND status = 'open'
  LIMIT 1;

  -- 2) Fallback: sesión abierta cuyo opened_at cae en hoy Lima
  IF NOT FOUND THEN
    SELECT * INTO v_session
    FROM cash_sessions
    WHERE school_id = p_school_id
      AND status = 'open'
      AND DATE(opened_at AT TIME ZONE 'America/Lima') = v_today
    ORDER BY opened_at DESC
    LIMIT 1;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', true, 'session', NULL);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'session', jsonb_build_object(
      'id',             v_session.id,
      'school_id',      v_session.school_id,
      'session_date',   v_session.session_date,
      'status',         v_session.status,
      'opened_by',      v_session.opened_by,
      'opened_at',      v_session.opened_at,
      'closed_by',      v_session.closed_by,
      'closed_at',      v_session.closed_at,
      'initial_cash',   v_session.initial_cash,
      'initial_yape',   v_session.initial_yape,
      'initial_plin',   v_session.initial_plin,
      'initial_other',  v_session.initial_other,
      'cashier_name',   v_session.cashier_name,
      'declared_cash',  v_session.declared_cash,
      'declared_tarjeta', v_session.declared_tarjeta,
      'created_at',     v_session.created_at,
      'updated_at',     v_session.updated_at
    )
  );
END;
$$;

COMMENT ON FUNCTION public.get_open_cash_session IS
  'SSOT guard POS: sesión de caja abierta para hoy (Lima). Bypasea GRANT por columna.';

GRANT EXECUTE ON FUNCTION public.get_open_cash_session(UUID) TO authenticated;


-- Apertura / reconciliación atómica para el modal del POS
CREATE OR REPLACE FUNCTION public.ensure_cash_session_open(p_school_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   DATE := (timezone('America/Lima', now()))::date;
  v_role    TEXT := public.fn_cash_caller_role();
  v_user    UUID := auth.uid();
  v_session cash_sessions%ROWTYPE;
  v_action  TEXT;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Debes iniciar sesión.';
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_SCHOOL: school_id requerido.';
  END IF;

  IF v_role NOT IN (
    'admin_general', 'superadmin', 'gestor_unidad', 'operador_caja', 'cajero'
  ) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Tu rol (%) no puede abrir caja.', v_role;
  END IF;

  IF v_role NOT IN ('admin_general', 'superadmin') THEN
    IF NOT EXISTS (
      SELECT 1 FROM profiles WHERE id = v_user AND school_id = p_school_id
    ) THEN
      RAISE EXCEPTION 'UNAUTHORIZED_SCHOOL: No tienes acceso a esta sede.';
    END IF;
  END IF;

  SELECT * INTO v_session
  FROM cash_sessions
  WHERE school_id = p_school_id
    AND session_date = v_today
  FOR UPDATE;

  IF FOUND THEN
    IF v_session.status = 'open' THEN
      v_action := 'already_open';
    ELSE
      UPDATE cash_sessions SET
        status     = 'open',
        closed_at  = NULL,
        closed_by  = NULL,
        updated_at = clock_timestamp()
      WHERE id = v_session.id
      RETURNING * INTO v_session;
      v_action := 'reopened';
    END IF;
  ELSE
    INSERT INTO cash_sessions (
      school_id, session_date, opened_by, status,
      initial_cash, initial_yape, initial_plin, initial_other
    ) VALUES (
      p_school_id, v_today, v_user, 'open',
      0, 0, 0, 0
    )
    RETURNING * INTO v_session;
    v_action := 'created';
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'action', v_action,
    'session', jsonb_build_object(
      'id',           v_session.id,
      'school_id',    v_session.school_id,
      'session_date', v_session.session_date,
      'status',       v_session.status,
      'opened_by',    v_session.opened_by,
      'opened_at',    v_session.opened_at
    )
  );
END;
$$;

COMMENT ON FUNCTION public.ensure_cash_session_open IS
  'Abre, reabre o devuelve sesión abierta del día (Lima). Atómico con FOR UPDATE.';

GRANT EXECUTE ON FUNCTION public.ensure_cash_session_open(UUID) TO authenticated;

SELECT '20260710_fix_pos_cash_session_guard OK' AS resultado;
