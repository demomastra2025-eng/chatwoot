export const DEFAULT_CONTACT_SORT_FIELD = 'last_activity_at';

const LEGACY_SORT_FIELD_MAP = {
  company_name: 'company',
};

export const normalizeContactSortField = (field = '') => {
  const trimmed = String(field || '').trim();
  if (!trimmed) return DEFAULT_CONTACT_SORT_FIELD;
  return LEGACY_SORT_FIELD_MAP[trimmed] || trimmed;
};

export const parseContactSortSettings = (sortString = '') => {
  const raw = String(sortString || '').trim();
  const hasDescending = raw.startsWith('-');
  const sortField = hasDescending ? raw.slice(1) : raw;
  return {
    sort: normalizeContactSortField(sortField),
    order: hasDescending ? '-' : '',
  };
};
