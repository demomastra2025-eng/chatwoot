const normalizeRatio = (accuracy, accuracyPercent) => {
  if (accuracyPercent != null) return Number(accuracyPercent) / 100;
  if (accuracy == null) return null;
  const numeric = Number(accuracy);
  if (Number.isNaN(numeric)) return null;
  return numeric > 1 ? numeric / 100 : numeric;
};

export const extractShadowCounts = row => {
  const source = row || {};
  const nested = source.shadow_training || {};
  const hasExplicitEquivalent =
    source.equivalent_count != null || nested.equivalent_count != null;
  const hasExplicitDiscrepancy =
    source.discrepancy_count != null || nested.discrepancy_count != null;
  const rawVerifiable =
    source.verifiable_count ?? nested.verifiable_count ?? null;

  const equivalent = Number(
    source.equivalent_count ?? nested.equivalent_count ?? 0
  );
  const discrepancy = Number(
    source.discrepancy_count ?? nested.discrepancy_count ?? 0
  );
  let verifiable = 0;
  if (rawVerifiable != null) {
    verifiable = Number(rawVerifiable);
  } else if (hasExplicitEquivalent || hasExplicitDiscrepancy) {
    verifiable = equivalent + discrepancy;
  }
  const uncertain = Number(
    source.uncertain_count ??
      nested.uncertain_count ??
      source.counters?.uncertain ??
      0
  );
  const ratio = normalizeRatio(
    source.shadow_accuracy ?? nested.accuracy ?? null,
    source.shadow_accuracy_percent ?? nested.accuracy_percent ?? null
  );
  const effectiveEquivalent =
    hasExplicitEquivalent || verifiable <= 0 || ratio == null
      ? equivalent
      : ratio * verifiable;

  return {
    verifiable,
    equivalent,
    effectiveEquivalent,
    discrepancy,
    uncertain,
  };
};

export const computeShadowAccuracyPercent = rowsOrRow => {
  const rows = Array.isArray(rowsOrRow) ? rowsOrRow : [rowsOrRow];
  let totalVerifiable = 0;
  let totalEquivalent = 0;

  rows.filter(Boolean).forEach(row => {
    const counts = extractShadowCounts(row);
    totalVerifiable += counts.verifiable;
    totalEquivalent += counts.effectiveEquivalent;
  });

  if (totalVerifiable <= 0) return null;
  return Math.round(((100 * totalEquivalent) / totalVerifiable) * 100) / 100;
};

const COMMA_DECIMAL_LOCALES = new Set(['ru', 'kk']);

const normalizeFormatLocale = locale => {
  const raw = String(locale || 'en').trim();
  const base = raw.split(/[-_]/)[0].toLowerCase();
  if (COMMA_DECIMAL_LOCALES.has(base)) return 'ru-RU';
  return raw || 'en';
};

export const formatAccuracyPercent = (value, locale) => {
  if (value == null) return '—';
  const rounded = Math.round(Number(value) * 100) / 100;
  const formatLocale = normalizeFormatLocale(locale);
  try {
    const formatted = new Intl.NumberFormat(formatLocale, {
      maximumFractionDigits: 2,
      minimumFractionDigits: 0,
    }).format(rounded);
    return `${formatted}%`;
  } catch {
    const fallback =
      formatLocale === 'ru-RU'
        ? String(rounded).replace('.', ',')
        : String(rounded);
    return `${fallback}%`;
  }
};
