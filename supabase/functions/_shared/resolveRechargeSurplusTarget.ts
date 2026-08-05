/**
 * FASE 3.3 — Destino del excedente de recarga (política A: primary).
 *
 * El surplus se acredita SOLO al alumno principal del cobro.
 * No hay reparto proporcional. El frontend no elige el target.
 */

// @ts-nocheck — Edge Function Deno

export type RechargeSurplusPolicy = "primary";

export type RechargeSurplusTargetOk = {
  ok: true;
  policy: RechargeSurplusPolicy;
  targetStudentId: string;
  surplusAmount: number;
};

export type RechargeSurplusTargetErr = {
  ok: false;
  status: number;
  error: string;
  error_code: string;
};

export type RechargeSurplusTargetResult =
  | RechargeSurplusTargetOk
  | RechargeSurplusTargetErr;

/**
 * Resuelve a qué alumno va el recharge_surplus.
 * Autoridad server-side: siempre el primario del body (ya ownership-validado).
 */
export function resolveRechargeSurplusTarget(params: {
  primaryStudentId: string;
  debtStudentIds: string[];
  surplusAmount: number;
}): RechargeSurplusTargetResult {
  const primary = String(params.primaryStudentId ?? "").trim();
  const surplus = Math.max(0, Number(params.surplusAmount) || 0);
  const scope = Array.isArray(params.debtStudentIds)
    ? params.debtStudentIds
    : [];

  if (!primary) {
    return {
      ok: false,
      status: 400,
      error_code: "RECHARGE_TARGET_PRIMARY_REQUIRED",
      error: "Falta el alumno principal para acreditar el excedente de recarga.",
    };
  }

  // Si hay alcance multi, el primario debe estar incluido (coherencia 3.1.1).
  if (scope.length >= 2 && !scope.includes(primary)) {
    return {
      ok: false,
      status: 400,
      error_code: "RECHARGE_TARGET_NOT_IN_SCOPE",
      error:
        "El alumno principal debe estar en el cobro combinado para recibir el excedente.",
    };
  }

  return {
    ok: true,
    policy: "primary",
    targetStudentId: primary,
    surplusAmount: surplus,
  };
}
