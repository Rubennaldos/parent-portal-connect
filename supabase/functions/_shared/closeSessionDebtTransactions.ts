/**
 * FASE 3.2 — Cerrar compras pendientes vinculadas a una sesión IziPay.
 *
 * Autoridad: payment_sessions.debt_tx_ids (congelados al iniciar el cobro).
 * No filtra por un solo student_id: en cobro multi-hijo los tickets
 * pertenecen a varios alumnos del mismo padre.
 *
 * No toca HMAC, logs_pasarela ni apply_gateway_credit.
 */

// @ts-nocheck — Edge Function Deno

export type CloseSessionDebtsResult = {
  clearedCount: number;
  requestedCount: number;
  error: string | null;
};

/**
 * Marca como paid las purchases pending listadas en debtTxIds.
 * Idempotente a nivel de estado: solo filas pending → paid.
 */
export async function closeSessionDebtTransactions(params: {
  // deno-lint-ignore no-explicit-any
  supabase: any;
  debtTxIds: string[];
  paymentMethod?: string | null;
}): Promise<CloseSessionDebtsResult> {
  const debtTxIds = [...new Set((params.debtTxIds ?? []).filter(Boolean))];
  if (debtTxIds.length === 0) {
    return { clearedCount: 0, requestedCount: 0, error: null };
  }

  const { data: clearedDebts, error: clearDebtErr } = await params.supabase
    .from("transactions")
    .update({
      payment_status: "paid",
      payment_method: params.paymentMethod ?? "card",
    })
    .in("id", debtTxIds)
    .eq("type", "purchase")
    .eq("payment_status", "pending")
    .neq("is_deleted", true)
    .select("id");

  if (clearDebtErr) {
    return {
      clearedCount: 0,
      requestedCount: debtTxIds.length,
      error: clearDebtErr.message,
    };
  }

  return {
    clearedCount: Array.isArray(clearedDebts) ? clearedDebts.length : 0,
    requestedCount: debtTxIds.length,
    error: null,
  };
}
