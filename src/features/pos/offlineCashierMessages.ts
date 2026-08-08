/**
 * FASE 4.2 — Mensajes POS offline para la cajera.
 *
 * Un solo registro de textos (Regla #12). La UI solo muestra; no inventa frases.
 * Sin jerga técnica. Nunca sugiere recargar ni cobrar de nuevo.
 */

import type { SyncOfflineResult } from '@/lib/offlineStorage';

export type CashierToast = {
  title: string;
  description: string;
  variant?: 'default' | 'destructive';
  duration?: number;
};

export const OFFLINE_BANNER = {
  offline: {
    title: 'Sin internet — las ventas se guardan en este equipo',
    support: 'Seguí cobrando. Cuando vuelva internet se suben solas.',
  },
  syncing: {
    title: 'Subiendo ventas guardadas…',
    support: 'No toques “Subir ahora” otra vez. No cobres de nuevo.',
  },
  pending: (n: number) => ({
    title: `Hay ${n} venta(s) guardadas por subir`,
    support: 'Podés esperar a que suban solas o tocar Subir ahora.',
    button: 'Subir ahora',
  }),
} as const;

export function toastVentaGuardadaOffline(tempTicket: string): CashierToast {
  return {
    title: 'Venta guardada en el equipo',
    description: `Ticket temporal: ${tempTicket}. Producto entregado. Se subirá sola al volver internet. No cobres otra vez.`,
    duration: 7000,
  };
}

export function toastSyncEnCurso(): CashierToast {
  return {
    title: 'Ya se están subiendo',
    description: 'Esperá un momento. No cobres de nuevo.',
  };
}

export function toastSinInternetAlSubir(): CashierToast {
  return {
    title: 'Todavía no hay internet',
    description: 'Las ventas se subirán solas cuando vuelva. No cobres de nuevo.',
    variant: 'destructive',
  };
}

/**
 * Traduce el error técnico a una frase accionable para la cajera.
 */
export function humanizeOfflineSyncError(raw: string): string {
  const msg = raw || '';

  if (/NO_OPEN_SESSION/i.test(msg)) {
    return 'Abrí la caja de hoy y después tocá “Subir ahora”.';
  }
  if (/INSUFFICIENT_STOCK/i.test(msg)) {
    return 'No hay stock suficiente para una venta guardada. No cobres de nuevo. Avisá a administración.';
  }
  if (/SPENDING_LIMIT/i.test(msg)) {
    return 'El tope del alumno bloqueó una venta al subir. No cobres de nuevo. Avisá a administración.';
  }
  if (/KIOSK_DISABLED/i.test(msg)) {
    return 'El alumno tiene el kiosco bloqueado. No cobres de nuevo. Avisá a administración.';
  }
  if (/STUDENT_INACTIVE/i.test(msg)) {
    return 'El alumno está inactivo en el sistema. No cobres de nuevo. Avisá a administración.';
  }
  if (/STUDENT_NOT_FOUND/i.test(msg)) {
    return 'No se encontró al alumno de una venta guardada. Anotá el ticket OFF-… y avisá a soporte.';
  }
  if (/PRODUCT_NOT_FOUND|INACTIVE_PRODUCT|STOCK_CONFIG/i.test(msg)) {
    return 'Hay un producto inválido o sin stock configurado en una venta guardada. Avisá a administración.';
  }
  if (/OFFLINE_SALE_LINES_EMPTY|OFFLINE_SALE_CART/i.test(msg)) {
    return 'Una venta guardada vino vacía o incompleta. Anotá el ticket OFF-… y avisá a soporte.';
  }
  if (/UNAUTHORIZED|JWT|not authenticated/i.test(msg)) {
    return 'La sesión expiró. Volvé a iniciar sesión y tocá “Subir ahora”. No cobres de nuevo.';
  }
  if (/failed to fetch|network|Sin conexión|Todavía no hay internet/i.test(msg)) {
    return 'Todavía no hay internet. Esperá; se subirán solas cuando vuelva.';
  }

  // Extraer ticket temporal si viene en "OFF-…: mensaje"
  const ticketMatch = msg.match(/(OFF-[A-Za-z0-9-]+)/);
  const ticketHint = ticketMatch
    ? ` Ticket: ${ticketMatch[1]}.`
    : '';

  return `No se pudo subir una venta.${ticketHint} No cobres de nuevo. Avisá a soporte.`;
}

function summarizeErrors(errors: string[]): string {
  if (errors.length === 0) return '';
  const unique = Array.from(new Set(errors.map(humanizeOfflineSyncError)));
  // Máximo 2 frases para no saturar el toast
  return unique.slice(0, 2).join(' ');
}

/**
 * Toasts al terminar una corrida de subida (auto o manual).
 * Puede devolver 0–2 toasts (éxito parcial + fallos).
 */
export function toastsAfterOfflineSync(result: SyncOfflineResult): CashierToast[] {
  if (result.coalesced) {
    return [toastSyncEnCurso()];
  }

  const out: CashierToast[] = [];
  const { synced, failed, errors } = result;

  if (synced === 0 && failed === 0) {
    out.push({
      title: 'No hay ventas pendientes',
      description: 'Todo está al día en este equipo.',
    });
    return out;
  }

  if (synced > 0 && failed === 0) {
    out.push({
      title: `Listo — ${synced} venta(s) subidas`,
      description: 'Ya están en el sistema (stock, reportes y caja).',
      duration: 6000,
    });
    return out;
  }

  if (synced > 0 && failed > 0) {
    out.push({
      title: `Subieron ${synced} — fallaron ${failed}`,
      description: `${summarizeErrors(errors)} Las que fallaron siguen pendientes; no cobres de nuevo.`,
      variant: 'destructive',
      duration: 10000,
    });
    return out;
  }

  // Solo fallos
  out.push({
    title: `No se pudieron subir ${failed} venta(s)`,
    description: summarizeErrors(errors),
    variant: 'destructive',
    duration: 10000,
  });
  return out;
}
