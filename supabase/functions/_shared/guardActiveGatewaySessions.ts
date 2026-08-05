/**
 * FASE 3.1.2 — Candado de sesión IziPay activa para 1 o N alumnos.
 *
 * Misma regla que check_active_gateway_session (90s desde created_at):
 * si hay sesión pending/processing reciente en CUALQUIERA de los alumnos
 * del cobro, se rechaza con SESSION_ACTIVE.
 *
 * También limpia sesiones stale (>90s) de esos alumnos (mismo criterio
 * que el bloque 5c histórico de izipay-create-order).
 */

// @ts-nocheck — Edge Function Deno

const GUARD_WINDOW_MS = 90_000;

export type ActiveSessionGuardOk = { ok: true };

export type ActiveSessionGuardErr = {
  ok: false;
  status: number;
  error: string;
  error_code: "SESSION_ACTIVE" | "SESSION_GUARD_UNAVAILABLE";
  expires_in_seconds?: number;
  active_session_id?: string;
};

export type ActiveSessionGuardResult =
  | ActiveSessionGuardOk
  | ActiveSessionGuardErr;

/**
 * 1) Expira sesiones globales muy viejas (RPC existente, no crítico).
 * 2) Si algún alumno del alcance tiene sesión IziPay < 90s → SESSION_ACTIVE.
 * 3) Limpia sesiones pending/processing > 90s de esos alumnos.
 */
export async function guardActiveGatewaySessionsForStudents(params: {
  // deno-lint-ignore no-explicit-any
  supabase: any;
  studentIds: string[];
  gateway?: string;
}): Promise<ActiveSessionGuardResult> {
  const gateway = params.gateway ?? "izipay";
  const studentIds = [...new Set((params.studentIds ?? []).filter(Boolean))];

  if (studentIds.length === 0) {
    return { ok: true };
  }

  try {
    await params.supabase.rpc("expire_stale_gateway_sessions");
  } catch (_) {
    /* no crítico — igual que el camino histórico */
  }

  const guardSinceIso = new Date(Date.now() - GUARD_WINDOW_MS).toISOString();

  const { data: activeRows, error: activeErr } = await params.supabase
    .from("payment_sessions")
    .select("id, created_at, student_id")
    .in("student_id", studentIds)
    .eq("gateway_name", gateway)
    .in("gateway_status", ["pending", "processing"])
    .gt("created_at", guardSinceIso)
    .order("created_at", { ascending: false })
    .limit(1);

  if (activeErr) {
    // Fail-closed: no abrir cobro si no podemos verificar el candado.
    return {
      ok: false,
      status: 503,
      error_code: "SESSION_GUARD_UNAVAILABLE",
      error:
        "No se pudo verificar si hay un pago en proceso. Espera unos segundos e intenta de nuevo.",
    };
  }

  const sess = Array.isArray(activeRows) && activeRows.length > 0
    ? activeRows[0]
    : null;

  if (sess) {
    const guardExpiresAt =
      new Date(sess.created_at).getTime() + GUARD_WINDOW_MS;
    const expiresInSeconds = Math.max(
      5,
      Math.ceil((guardExpiresAt - Date.now()) / 1_000),
    );
    return {
      ok: false,
      status: 409,
      error_code: "SESSION_ACTIVE",
      error: `Ya hay un pago en proceso para este alumno. Espera ${expiresInSeconds} segundos o usa "Verificar pago".`,
      expires_in_seconds: expiresInSeconds,
      active_session_id: String(sess.id ?? ""),
    };
  }

  // Limpieza stale (>90s) de los alumnos del alcance — no crítico.
  try {
    await params.supabase
      .from("payment_sessions")
      .update({ gateway_status: "expired", status: "expired" })
      .in("student_id", studentIds)
      .eq("gateway_name", gateway)
      .not("status", "in", "(completed,failed,expired)")
      .lt("created_at", guardSinceIso);
  } catch (_) {
    /* no crítico */
  }

  return { ok: true };
}
