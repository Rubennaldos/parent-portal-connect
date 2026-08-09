/**
 * FASE 3.1.1 — Resolver el alcance de alumnos cuyas deudas se suman.
 *
 * Autoridad: solo IDs que existen en DB, pertenecen al padre y (si multi)
 * comparten la misma sede. Sin cálculos de monto aquí.
 *
 * Sin `combined_student_ids` (o < 2) → solo el alumno primario (comportamiento histórico).
 */

// @ts-nocheck — Edge Function Deno (cliente Supabase tipado de forma laxa)

export type DebtStudentScopeOk = {
  ok: true;
  studentIds: string[];
  schoolId: string;
  isCombined: boolean;
};

export type DebtStudentScopeErr = {
  ok: false;
  status: number;
  error: string;
  error_code: string;
};

export type DebtStudentScope = DebtStudentScopeOk | DebtStudentScopeErr;

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function uniqueUuids(ids: string[]): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const raw of ids) {
    const id = String(raw ?? "").trim();
    if (!UUID_RE.test(id)) continue;
    if (seen.has(id)) continue;
    seen.add(id);
    out.push(id);
  }
  return out;
}

/**
 * Resuelve qué student_ids pueden entrar al cálculo de deuda (Regla 1).
 * No suma montos; solo ownership + misma sede.
 */
export async function resolveDebtStudentScope(params: {
  // deno-lint-ignore no-explicit-any
  supabase: any;
  callerUserId: string;
  primaryStudentId: string;
  primarySchoolId: string;
  combinedStudentIds?: string[] | null;
}): Promise<DebtStudentScope> {
  const {
    supabase,
    callerUserId,
    primaryStudentId,
    primarySchoolId,
    combinedStudentIds,
  } = params;

  const combined = uniqueUuids(
    Array.isArray(combinedStudentIds) ? combinedStudentIds : [],
  );

  // Camino histórico: un solo alumno.
  if (combined.length < 2) {
    return {
      ok: true,
      studentIds: [primaryStudentId],
      schoolId: primarySchoolId,
      isCombined: false,
    };
  }

  if (!combined.includes(primaryStudentId)) {
    return {
      ok: false,
      status: 400,
      error_code: "COMBINED_PRIMARY_REQUIRED",
      error:
        "El alumno principal debe estar incluido en combined_student_ids.",
    };
  }

  const { data: rows, error } = await supabase
    .from("students")
    .select("id, school_id, parent_id")
    .in("id", combined)
    .eq("parent_id", callerUserId);

  if (error) {
    return {
      ok: false,
      status: 500,
      error_code: "COMBINED_OWNERSHIP_QUERY_FAILED",
      error: `Error al verificar alumnos del cobro combinado: ${error.message}`,
    };
  }

  const found = rows ?? [];
  if (found.length !== combined.length) {
    return {
      ok: false,
      status: 403,
      error_code: "COMBINED_STUDENT_FORBIDDEN",
      error:
        "Uno o más alumnos del cobro combinado no pertenecen al padre autenticado.",
    };
  }

  const schoolIds = [
    ...new Set(
      found
        .map((r: { school_id: string | null }) => r.school_id)
        .filter(Boolean),
    ),
  ] as string[];

  if (schoolIds.length !== 1) {
    return {
      ok: false,
      status: 400,
      error_code: "COMBINED_MULTI_SCHOOL",
      error:
        "No se puede combinar deudas de sedes distintas. Pagá cada sede por separado.",
    };
  }

  return {
    ok: true,
    studentIds: combined,
    schoolId: schoolIds[0],
    isCombined: true,
  };
}
