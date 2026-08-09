/**
 * FASE 2.2 — Contrato de datos para cobro combinado multi-hijo.
 *
 * Este módulo define el shape de "qué representa un pago combinado"
 * sin cambiar todavía el cálculo de monto en la Edge Function.
 *
 * Reglas de Oro que respeta:
 *  - #11.A: no hay cálculos financieros aquí, solo tipos y transporte.
 *  - #0.A: no toca Izipay/webhook/HMAC; solo prepara el contrato.
 *  - #1: la autoridad del monto sigue en la Edge Function y la DB.
 */

/** Deuda de un solo alumno en un cobro combinado. */
export type CombinedStudentDebtItem = {
  studentId: string;
  /** UUIDs de transactions.pending (ya materializados) que se pagan. */
  debtTxIds: string[];
  /** UUIDs de lunch_orders virtuales que se materializaron. */
  lunchOrderIds: string[];
  /** Monto de deuda de este alumno (solo para display; la autoridad es server). */
  displayAmount?: number;
};

/** Excedente de recarga en un cobro combinado. */
export type CombinedRechargeSurplus = {
  /** A qué alumno se acredita el excedente (F3.3 decidirá política). */
  targetStudentId: string;
  /** Monto del excedente en PEN. */
  amount: number;
};

/** Contrato completo de un cobro multi-hijo (para Fase 3). */
export type CombinedPaymentContract = {
  /** Padre que inicia el cobro. */
  parentId: string;
  /** Un ítem por cada hijo con deuda. */
  items: CombinedStudentDebtItem[];
  /** Excedente de recarga (opcional; puede ser null si no hay carrito). */
  rechargeSurplus: CombinedRechargeSurplus | null;
  /** Request type original (debt_payment | lunch_payment | recharge). */
  requestType: 'recharge' | 'debt_payment' | 'lunch_payment';
  /** school_id común (solo se permite misma sede en Fase 3). */
  schoolId: string;
  /** Tipo de comprobante + datos fiscales (mismo shape que payment_sessions). */
  invoiceType?: string | null;
  invoiceClientData?: unknown | null;
};

/**
 * Payload que el frontend enviaría a izipay-create-order en Fase 3.
 * NO ES EL CONTRATO ACTUAL; solo documenta qué campos se añadirán.
 */
export type IzipayCreateOrderPayloadV2 = {
  // Campos actuales (Fase 1 / single-alumno)
  studentId: string;
  paid_tx_ids: string[];
  recharge_surplus: number;
  request_type: 'recharge' | 'debt_payment' | 'lunch_payment';
  orderId?: string;
  currency?: string;

  // Campos nuevos para Fase 3 (multi-hijo)
  /** Si viene, indica que es un cobro combinado. */
  combined_student_ids?: string[];
  /** Contrato completo para que la Edge Function valide y calcule. */
  combined_contract?: CombinedPaymentContract;
};

/**
 * Validación mínima del contrato (sin cálculos financieros).
 * Devuelve mensaje de error legible o null si el shape es válido.
 */
export function validateCombinedPaymentContract(
  contract: CombinedPaymentContract | null | undefined,
): string | null {
  if (!contract) return 'Falta el contrato de pago combinado.';
  if (!contract.parentId || contract.parentId.length === 0) return 'Falta parentId.';
  if (!contract.schoolId || contract.schoolId.length === 0) return 'Falta schoolId.';
  if (!Array.isArray(contract.items) || contract.items.length === 0) {
    return 'No hay hijos con deuda en el contrato.';
  }
  if (contract.items.length === 1) {
    return 'El contrato combinado requiere al menos 2 hijos.';
  }
  for (const item of contract.items) {
    if (!item.studentId || item.studentId.length === 0) return 'Falta studentId en un ítem.';
    if (!Array.isArray(item.debtTxIds) && !Array.isArray(item.lunchOrderIds)) {
      return `El alumno ${item.studentId} no tiene deuda ni almuerzos.`;
    }
  }
  return null;
}
