export const ALL_PIPELINES_FILTER_VALUE = 'all';

export const DEFAULT_DEAL_LIST_FILTERS = Object.freeze({
  aiOnly: false,
  archived: false,
  companyId: '',
  contactId: '',
  dateRange: Object.freeze({ from: '', to: '', type: '' }),
  nextAction: '',
  ownerId: '',
  pipelineId: '',
  stageId: '',
  teamId: '',
  showInactive: false,
});

export const createDefaultDealListFilters = () => ({
  ...DEFAULT_DEAL_LIST_FILTERS,
  dateRange: { ...DEFAULT_DEAL_LIST_FILTERS.dateRange },
});

const VALID_NEXT_ACTIONS = new Set(['overdue', 'no_action', 'waiting_expired']);
const VALID_PRESENTATIONS = new Set(['board', 'list']);

const readSingleQueryValue = value => {
  const raw = Array.isArray(value) ? value[0] : value;
  return typeof raw === 'string' ? raw.trim() : '';
};

const parsePositiveIntString = value => {
  const raw = readSingleQueryValue(value);
  if (!raw) return '';
  const num = Number(raw);
  return Number.isSafeInteger(num) && num > 0 ? String(num) : '';
};

export const isDrilldownFilterQuery = (query = {}) => {
  const raw = readSingleQueryValue(query?.drilldown);
  return raw === '1' || raw === 'true';
};

export const parsePipelineFilterQuery = value => {
  const raw = readSingleQueryValue(value);
  if (raw === ALL_PIPELINES_FILTER_VALUE) return ALL_PIPELINES_FILTER_VALUE;
  return parsePositiveIntString(raw);
};

export const parseOwnerFilterQuery = value => {
  const raw = readSingleQueryValue(value);
  if (raw === 'none') return 'none';
  return parsePositiveIntString(raw);
};

export const parseNextActionFilterQuery = value => {
  const raw = readSingleQueryValue(value);
  return VALID_NEXT_ACTIONS.has(raw) ? raw : '';
};

export const parsePresentationQuery = value => {
  const raw = readSingleQueryValue(value);
  return VALID_PRESENTATIONS.has(raw) ? raw : '';
};

export const hasDealListFilterQuery = (query = {}) => {
  if (readSingleQueryValue(query?.action)) return false;
  if (parsePositiveIntString(query?.dealId)) return false;

  return Boolean(
    isDrilldownFilterQuery(query) ||
      parsePipelineFilterQuery(query?.pipelineId) ||
      parsePositiveIntString(query?.stageId) ||
      parseOwnerFilterQuery(query?.ownerId) ||
      parseNextActionFilterQuery(query?.nextAction) ||
      parsePresentationQuery(query?.view)
  );
};

const customFiltersDiffer = (left = {}, right = {}) => {
  const leftKeys = Object.keys(left || {});
  const rightKeys = Object.keys(right || {});
  if (leftKeys.length !== rightKeys.length) return true;
  return leftKeys.some(
    key => JSON.stringify(left[key]) !== JSON.stringify(right[key])
  );
};

export const buildNextDealListFilterState = ({
  query = {},
  currentFilters = {},
  currentSearchQuery = '',
  currentCustomFilters = {},
  currentPresentation = 'board',
  resolvePipelineId = id => id || '',
  resolveStageId = id => id || '',
}) => {
  if (!hasDealListFilterQuery(query)) {
    return { applied: false, changed: false };
  }

  const drilldown = isDrilldownFilterQuery(query);
  const queryPipelineId = parsePipelineFilterQuery(query?.pipelineId);
  const queryStageId = parsePositiveIntString(query?.stageId);
  const parsedOwnerId = parseOwnerFilterQuery(query?.ownerId);
  const parsedNextAction = parseNextActionFilterQuery(query?.nextAction);
  const requestedView = parsePresentationQuery(query?.view);

  const hasPipelineParam = Object.prototype.hasOwnProperty.call(
    query || {},
    'pipelineId'
  );
  const hasStageParam = Object.prototype.hasOwnProperty.call(
    query || {},
    'stageId'
  );
  const hasOwnerParam = Object.prototype.hasOwnProperty.call(
    query || {},
    'ownerId'
  );
  const hasNextActionParam = Object.prototype.hasOwnProperty.call(
    query || {},
    'nextAction'
  );

  let nextPresentation = currentPresentation;
  if (requestedView) {
    nextPresentation = requestedView;
  } else if (
    drilldown ||
    queryPipelineId === ALL_PIPELINES_FILTER_VALUE ||
    queryStageId ||
    parsedOwnerId ||
    parsedNextAction
  ) {
    nextPresentation = 'list';
  }

  const baseFilters = drilldown
    ? createDefaultDealListFilters()
    : {
        ...createDefaultDealListFilters(),
        ...currentFilters,
        dateRange: {
          ...DEFAULT_DEAL_LIST_FILTERS.dateRange,
          ...(currentFilters?.dateRange || {}),
        },
      };

  const rawPipelineCandidate = drilldown
    ? queryPipelineId ||
      (!hasPipelineParam && !queryStageId && nextPresentation === 'list'
        ? ALL_PIPELINES_FILTER_VALUE
        : '')
    : queryPipelineId || baseFilters.pipelineId;

  const nextPipelineId =
    rawPipelineCandidate === ALL_PIPELINES_FILTER_VALUE &&
    nextPresentation === 'list'
      ? ALL_PIPELINES_FILTER_VALUE
      : String(
          resolvePipelineId(
            rawPipelineCandidate === ALL_PIPELINES_FILTER_VALUE
              ? ''
              : rawPipelineCandidate,
            nextPresentation
          ) || ''
        );

  const rawStageCandidate =
    drilldown || hasStageParam ? queryStageId : baseFilters.stageId;
  const nextStageId =
    nextPipelineId === ALL_PIPELINES_FILTER_VALUE
      ? ''
      : String(resolveStageId(rawStageCandidate, nextPipelineId) || '');

  const nextOwnerId =
    drilldown || hasOwnerParam
      ? parsedOwnerId
      : String(baseFilters.ownerId || '');

  const nextNextAction =
    drilldown || hasNextActionParam
      ? parsedNextAction
      : String(baseFilters.nextAction || '');

  const nextFilters = {
    ...baseFilters,
    dateRange: {
      ...DEFAULT_DEAL_LIST_FILTERS.dateRange,
      ...(baseFilters.dateRange || {}),
    },
    nextAction: nextNextAction,
    ownerId: nextOwnerId,
    pipelineId: nextPipelineId,
    stageId: nextStageId,
  };
  const nextSearchQuery = drilldown ? '' : String(currentSearchQuery || '');
  const nextCustomFilters = drilldown
    ? {}
    : { ...(currentCustomFilters || {}) };

  const changed =
    String(currentFilters.pipelineId || '') !== String(nextPipelineId || '') ||
    String(currentFilters.stageId || '') !== String(nextStageId || '') ||
    String(currentFilters.ownerId || '') !== String(nextOwnerId || '') ||
    String(currentFilters.nextAction || '') !== String(nextNextAction || '') ||
    Boolean(currentFilters.archived) !== Boolean(nextFilters.archived) ||
    Boolean(currentFilters.aiOnly) !== Boolean(nextFilters.aiOnly) ||
    Boolean(currentFilters.showInactive) !==
      Boolean(nextFilters.showInactive) ||
    String(currentFilters.companyId || '') !==
      String(nextFilters.companyId || '') ||
    String(currentFilters.contactId || '') !==
      String(nextFilters.contactId || '') ||
    String(currentFilters.teamId || '') !== String(nextFilters.teamId || '') ||
    String(currentFilters.dateRange?.from || '') !==
      String(nextFilters.dateRange.from || '') ||
    String(currentFilters.dateRange?.to || '') !==
      String(nextFilters.dateRange.to || '') ||
    String(currentFilters.dateRange?.type || '') !==
      String(nextFilters.dateRange.type || '') ||
    String(currentSearchQuery || '') !== nextSearchQuery ||
    customFiltersDiffer(currentCustomFilters, nextCustomFilters) ||
    String(currentPresentation || '') !== String(nextPresentation || '');

  return {
    applied: true,
    changed,
    drilldown,
    pipelineId: nextPipelineId,
    stageId: nextStageId,
    ownerId: nextOwnerId,
    nextAction: nextNextAction,
    presentation: nextPresentation,
    filters: nextFilters,
    searchQuery: nextSearchQuery,
    customFilters: nextCustomFilters,
  };
};
