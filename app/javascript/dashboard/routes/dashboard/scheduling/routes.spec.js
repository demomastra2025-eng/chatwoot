import { describe, expect, it } from 'vitest';

import { routes } from './routes';

const routeByName = name => routes.find(route => route.name === name);

describe('scheduling routes backwards compatibility', () => {
  it('preserves calendar, appointment, specialists, exceptions, services, and redirects reminders to automation_list', () => {
    expect(routeByName('scheduling_calendar')?.path).toContain(
      '/scheduling/calendar'
    );
    expect(routeByName('scheduling_appointment_show')?.path).toContain(
      '/scheduling/appointments/:appointmentId'
    );
    expect(routeByName('scheduling_resources')?.path).toContain(
      '/scheduling/resources'
    );
    expect(routeByName('scheduling_exceptions')?.path).toContain(
      '/scheduling/exceptions'
    );
    expect(routeByName('scheduling_services')?.path).toContain(
      '/scheduling/services'
    );

    const remindersRoute = routes.find(route =>
      route.path.endsWith('/scheduling/reminders')
    );
    expect(remindersRoute.redirect({ params: { accountId: '7' } })).toEqual({
      name: 'automation_list',
      params: { accountId: '7' },
    });
  });

  it('redirects scheduling_notifications deep link cleanly to automation_list', () => {
    const notificationsRoute = routeByName('scheduling_notifications');
    expect(notificationsRoute.path).toContain('/scheduling/notifications');
    expect(notificationsRoute.redirect({ params: { accountId: '7' } })).toEqual(
      {
        name: 'automation_list',
        params: { accountId: '7' },
      }
    );
  });
});
