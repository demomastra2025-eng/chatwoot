import { describe, expect, it, vi } from 'vitest';
import { buildTaskTypeResolver } from './taskTypeMetadata';

const t = key => key;

describe('task type metadata', () => {
  it('uses the full catalogue, including renamed inactive types, before stale task summaries', () => {
    const resolve = buildTaskTypeResolver(
      [
        {
          id: 7,
          code: 'call',
          name: 'Renamed',
          icon: 'i-lucide-star',
          active: false,
        },
      ],
      t
    );
    const task = {
      taskTypeId: 7,
      activityType: 'call',
      taskType: { id: 7, name: 'Old', icon: 'i-lucide-phone' },
    };
    expect(resolve(task)).toEqual({
      color: '#D97706',
      colorClass: 'text-n-amber-11',
      label: 'Renamed',
      icon: 'i-lucide-star',
    });
    expect(resolve(task)).toBe(resolve({ activityType: 'call' }));
  });

  it('falls back to a historical summary, then to translated legacy metadata', () => {
    const resolve = buildTaskTypeResolver([], t);
    expect(
      resolve({ taskType: { name: 'Historical', icon: 'i-lucide-mail' } })
    ).toEqual({
      color: '#0D9488',
      colorClass: 'text-n-teal-11',
      label: 'Historical',
      icon: 'i-lucide-mail',
    });
    expect(resolve({ activityType: 'call' })).toEqual({
      color: '#D97706',
      colorClass: 'text-n-amber-11',
      label: 'CRM.TASKS.ACTIVITY_TYPE.call',
      icon: 'i-lucide-phone',
    });
    expect(resolve({})).toEqual({
      color: '#0D9488',
      colorClass: 'text-n-teal-11',
      label: 'CRM.TASKS.ACTIVITY_TYPE.task',
      icon: 'i-lucide-list-todo',
    });
    expect(resolve({ activityType: 'custom' })).toMatchObject({
      colorClass: 'text-n-slate-11',
      label: 'custom',
    });
  });

  it('shows system types by code through i18n, not the seeded database name', () => {
    const resolve = buildTaskTypeResolver(
      [
        { id: 1, code: 'touch', name: 'Touch' },
        { id: 2, code: 'call', name: 'Звонок' },
        { id: 3, code: 'meeting', name: 'Visit to the client' },
      ],
      t
    );
    expect(resolve({ taskTypeId: 1 }).label).toBe(
      'CRM.TASKS.ACTIVITY_TYPE.touch'
    );
    expect(resolve({ taskTypeId: 2 }).label).toBe(
      'CRM.TASKS.ACTIVITY_TYPE.call'
    );
    expect(resolve({ taskTypeId: 3 }).label).toBe('Visit to the client');
    expect(
      resolve({
        taskType: { code: 'touch', name: 'Touch', icon: 'i-lucide-x' },
      }).label
    ).toBe('CRM.TASKS.ACTIVITY_TYPE.touch');
  });

  it('does not accept arbitrary CSS classes from historical metadata', () => {
    const resolve = buildTaskTypeResolver([], t);
    expect(
      resolve({ taskType: { name: 'Bad icon', icon: 'fixed hidden' } }).icon
    ).toBe('i-lucide-list-todo');
  });

  it('indexes once rather than scanning the catalogue per task', () => {
    const types = [{ id: 7, code: 'task', name: 'Indexed' }];
    const scan = vi.spyOn(types, 'forEach');
    const resolve = buildTaskTypeResolver(types, t);
    Array.from({ length: 1000 }, () => resolve({ taskTypeId: 7 }));
    expect(scan).toHaveBeenCalledTimes(1);
  });

  it('uses configured hex color and ignores invalid color values', () => {
    const resolve = buildTaskTypeResolver(
      [
        {
          id: 11,
          code: 'vip',
          name: 'VIP',
          icon: 'i-lucide-star',
          color: '#7c3aed',
        },
        {
          id: 12,
          code: 'bad',
          name: 'Bad',
          icon: 'i-lucide-flag',
          color: 'not-a-hex-color',
        },
      ],
      t
    );
    expect(resolve({ taskTypeId: 11 }).color).toBe('#7C3AED');
    expect(resolve({ taskTypeId: 12 }).color).toBe('#0D9488');
  });
});
