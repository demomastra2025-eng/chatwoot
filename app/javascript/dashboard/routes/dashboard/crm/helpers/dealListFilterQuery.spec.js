import { describe, expect, it } from 'vitest';

import {
  ALL_PIPELINES_FILTER_VALUE,
  buildNextDealListFilterState,
  createDefaultDealListFilters,
  hasDealListFilterQuery,
  isDrilldownFilterQuery,
  parseNextActionFilterQuery,
  parseOwnerFilterQuery,
  parsePipelineFilterQuery,
} from './dealListFilterQuery';

describe('dealListFilterQuery', () => {
  it('detects filter queries while ignoring create/detail action queries', () => {
    expect(hasDealListFilterQuery({})).toBe(false);
    expect(hasDealListFilterQuery({ action: 'new', pipelineId: '3' })).toBe(
      false
    );
    expect(hasDealListFilterQuery({ dealId: '99', stageId: '11' })).toBe(false);
    expect(hasDealListFilterQuery({ drilldown: '1' })).toBe(true);
    expect(hasDealListFilterQuery({ pipelineId: 'all' })).toBe(true);
    expect(hasDealListFilterQuery({ nextAction: 'no_action' })).toBe(true);
    expect(hasDealListFilterQuery({ ownerId: 'none' })).toBe(true);
    expect(hasDealListFilterQuery({ view: 'list' })).toBe(true);
    expect(isDrilldownFilterQuery({ drilldown: '1' })).toBe(true);
    expect(isDrilldownFilterQuery({})).toBe(false);
    expect(parsePipelineFilterQuery('all')).toBe(ALL_PIPELINES_FILTER_VALUE);
    expect(parsePipelineFilterQuery('3')).toBe('3');
    expect(parseOwnerFilterQuery('none')).toBe('none');
    expect(parseOwnerFilterQuery('7')).toBe('7');
    expect(parseNextActionFilterQuery('no_action')).toBe('no_action');
    expect(parseNextActionFilterQuery('unknown')).toBe('');
  });

  it('reproduction (a): Overview drilldown=1&pipelineId=all resets saved ownerId=7 and stageId=99 and scopes to all pipelines', () => {
    const state = buildNextDealListFilterState({
      query: {
        drilldown: '1',
        pipelineId: 'all',
        nextAction: 'no_action',
        view: 'list',
      },
      currentFilters: {
        ...createDefaultDealListFilters(),
        pipelineId: '1',
        ownerId: 7,
        stageId: 99,
      },
      currentPresentation: 'board',
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });

    expect(state.applied).toBe(true);
    expect(state.drilldown).toBe(true);
    expect(state.pipelineId).toBe('all');
    expect(state.ownerId).toBe('');
    expect(state.stageId).toBe('');
    expect(state.nextAction).toBe('no_action');
    expect(state.presentation).toBe('list');
    expect(state.filters).toEqual({
      ...createDefaultDealListFilters(),
      pipelineId: 'all',
      ownerId: '',
      stageId: '',
      nextAction: 'no_action',
    });
  });

  it('reproduction (b): Sales discipline drilldown=1 resets saved archived, companyId, contactId, teamId, aiOnly, dateRange, searchQuery, and customFilters', () => {
    const state = buildNextDealListFilterState({
      query: {
        drilldown: '1',
        pipelineId: '2',
        stageId: '21',
        ownerId: 'none',
        nextAction: 'no_action',
        view: 'list',
      },
      currentFilters: {
        archived: true,
        companyId: 5,
        contactId: 8,
        teamId: 2,
        aiOnly: true,
        showInactive: true,
        dateRange: { from: '2026-01-01', to: '2026-01-02', type: 'custom' },
        pipelineId: '1',
        stageId: '99',
        ownerId: '7',
        nextAction: 'overdue',
      },
      currentSearchQuery: 'foo',
      currentCustomFilters: { k: 'v' },
      currentPresentation: 'board',
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });

    expect(state).toEqual({
      applied: true,
      changed: true,
      drilldown: true,
      pipelineId: '2',
      stageId: '21',
      ownerId: 'none',
      nextAction: 'no_action',
      presentation: 'list',
      filters: {
        aiOnly: false,
        archived: false,
        companyId: '',
        contactId: '',
        dateRange: { from: '', to: '', type: '' },
        nextAction: 'no_action',
        ownerId: 'none',
        pipelineId: '2',
        stageId: '21',
        teamId: '',
        showInactive: false,
      },
      searchQuery: '',
      customFilters: {},
    });

    const repeat = buildNextDealListFilterState({
      query: {
        drilldown: '1',
        pipelineId: '2',
        stageId: '21',
        ownerId: 'none',
        nextAction: 'no_action',
        view: 'list',
      },
      currentFilters: state.filters,
      currentSearchQuery: state.searchQuery,
      currentCustomFilters: state.customFilters,
      currentPresentation: state.presentation,
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });
    expect(repeat.changed).toBe(false);
  });

  it('reproduction (c): ordinary URL without drilldown=1 preserves saved filter preferences and falls back from all when switching to board', () => {
    const savedFilters = {
      archived: true,
      companyId: 5,
      contactId: 8,
      teamId: 2,
      aiOnly: true,
      showInactive: false,
      dateRange: { from: '2026-01-01', to: '2026-01-02', type: 'custom' },
      pipelineId: '2',
      stageId: '21',
      ownerId: '7',
      nextAction: 'overdue',
    };

    const listSwitch = buildNextDealListFilterState({
      query: { view: 'list' },
      currentFilters: savedFilters,
      currentSearchQuery: 'foo',
      currentCustomFilters: { k: 'v' },
      currentPresentation: 'board',
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });

    expect(listSwitch.drilldown).toBe(false);
    expect(listSwitch.presentation).toBe('list');
    expect(listSwitch.filters).toEqual(savedFilters);
    expect(listSwitch.searchQuery).toBe('foo');
    expect(listSwitch.customFilters).toEqual({ k: 'v' });

    const boardFromAll = buildNextDealListFilterState({
      query: { view: 'board' },
      currentFilters: {
        ...createDefaultDealListFilters(),
        pipelineId: 'all',
      },
      currentPresentation: 'list',
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });

    expect(boardFromAll.presentation).toBe('board');
    expect(boardFromAll.pipelineId).toBe('1');
  });
});
