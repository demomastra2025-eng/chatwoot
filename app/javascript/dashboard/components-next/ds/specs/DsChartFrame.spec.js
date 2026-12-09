import { nextTick } from 'vue';
import { mount } from '@vue/test-utils';
import DsChartFrame from '../DsChartFrame.vue';
import { PAD_LEFT, xPosition } from '../chartGeometry';

const labels = ['Mon', 'Tue', 'Wed', 'Thu'];
const answered = {
  key: 'answered',
  label: 'Answered',
  values: [212, 198, 240, 225],
};
const previous = {
  key: 'previous',
  label: 'Previous',
  values: [200, 180, 210, 205],
};
const missed = { key: 'missed', label: 'Missed', values: [18, 22, 15, 20] };

const mountLine = (props = {}, options = {}) =>
  mount(DsChartFrame, {
    props: { title: 'Calls', labels, series: [answered], ...props },
    ...options,
  });

describe('DsChartFrame', () => {
  describe('line', () => {
    it('draws a 2px accent line over three hairline grid levels', () => {
      const wrapper = mountLine();
      const line = wrapper.find('[data-test-id="ds-chart-line-0"]');
      const grid = wrapper.findAll('[data-test-id="ds-chart-grid"] line');

      expect(line.attributes('stroke-width')).toBe('2');
      expect(line.classes()).toContain('stroke-n-brand');
      expect(grid).toHaveLength(3);
      grid.forEach(gridLine => {
        expect(gridLine.attributes('stroke-width')).toBe('1');
        expect(gridLine.attributes('stroke-dasharray')).toBeUndefined();
      });
    });

    it('has no legend for a single series', () => {
      const wrapper = mountLine();
      expect(wrapper.find('[data-test-id="ds-chart-legend"]').exists()).toBe(
        false
      );
    });

    it('shows a legend for two series on one axis', () => {
      const wrapper = mountLine({ series: [answered, previous] });
      const legend = wrapper.find('[data-test-id="ds-chart-legend"]');

      expect(legend.findAll('li').map(item => item.text())).toEqual([
        'Answered',
        'Previous',
      ]);
      expect(legend.attributes('aria-label')).toBe('Legend');
      expect(
        wrapper.find('[data-test-id="ds-chart-line-1"]').classes()
      ).toContain('stroke-n-slate-9');
      expect(
        wrapper.findAll('[data-test-id="ds-chart-grid"] text')
      ).toHaveLength(3);
    });

    it('puts the secondary metric in a separate panel, never a second axis', () => {
      const wrapper = mountLine({ secondary: missed });
      const main = wrapper.find('[data-test-id="ds-chart-main"]');
      const panel = wrapper.find('[data-test-id="ds-chart-secondary"]');

      expect(panel.exists()).toBe(true);
      expect(panel.text()).toContain('Missed');
      expect(panel.findAll('path')).toHaveLength(4);
      // the main plot keeps a single set of y ticks
      expect(main.findAll('[data-test-id="ds-chart-grid"] text')).toHaveLength(
        3
      );
      expect(main.findAll('path')).toHaveLength(1);
      expect(
        wrapper.findAll('[data-test-id="ds-chart-legend"] li')
      ).toHaveLength(2);
    });

    it('shows a tooltip with every series when moving by keyboard', async () => {
      const wrapper = mountLine({ secondary: missed });
      const plot = wrapper.find('[role="group"]');

      await plot.trigger('focus');
      await plot.trigger('keydown', { key: 'ArrowLeft' });

      const tooltip = wrapper.find('[data-test-id="ds-chart-tooltip"]');
      expect(tooltip.text()).toContain('Wed');
      expect(tooltip.text()).toContain('Answered');
      expect(tooltip.text()).toContain('240');
      expect(tooltip.text()).toContain('Missed');
      expect(tooltip.text()).toContain('15');
      expect(wrapper.emitted('hover')).toEqual([[3], [2]]);

      await plot.trigger('blur');
      expect(wrapper.find('[data-test-id="ds-chart-tooltip"]').exists()).toBe(
        false
      );
    });

    describe('pointer hover', () => {
      // The hover overlay is the plot area only (668 of 720 viewBox units).
      // A pointer exactly over a data point must pick that point, on every
      // part of the plot, for a 30 day range and a 4 day range.
      const OVERLAY_UNITS = 668;
      const BOX_LEFT = 100;
      const BOX_WIDTH = 334;

      const longLabels = Array.from({ length: 30 }, (_, i) => `D${i + 1}`);
      const longSeries = {
        key: 'answered',
        label: 'Answered',
        values: longLabels.map((_, i) => 10 + i),
      };
      const longMissed = {
        key: 'missed',
        label: 'Missed',
        values: longLabels.map((_, i) => 1 + (i % 4)),
      };

      const clientXOverPoint = (index, count) =>
        BOX_LEFT +
        ((xPosition(index, count) - PAD_LEFT) / OVERLAY_UNITS) * BOX_WIDTH;

      const mockBox = overlay => {
        overlay.element.getBoundingClientRect = () => ({
          left: BOX_LEFT,
          top: 0,
          width: BOX_WIDTH,
          height: 100,
          right: BOX_LEFT + BOX_WIDTH,
          bottom: 100,
        });
      };

      // VTU's trigger() cannot set clientX (read-only in jsdom), so dispatch a
      // real MouseEvent with the pointermove type. The handler runs
      // synchronously; the DOM catches up after a tick.
      const movePointer = (overlay, clientX) =>
        overlay.element.dispatchEvent(
          new MouseEvent('pointermove', { clientX, bubbles: true })
        );

      const hoverEach = (overlay, indexes, count) =>
        indexes.forEach(index =>
          movePointer(overlay, clientXOverPoint(index, count))
        );

      it('picks the data point under the cursor on the main plot', async () => {
        const wrapper = mountLine({
          labels: longLabels,
          series: [longSeries],
        });
        const overlay = wrapper.find(
          '[data-test-id="ds-chart-main"] rect.fill-transparent'
        );
        mockBox(overlay);

        const indexes = [0, 1, 2, 5, 10, 15, 20, 29];
        hoverEach(overlay, indexes, 30);
        await nextTick();

        expect(wrapper.emitted('hover').map(([index]) => index)).toEqual(
          indexes
        );
        expect(
          wrapper.find('[data-test-id="ds-chart-tooltip"]').text()
        ).toContain('D30');
      });

      it('picks the data point under the cursor for a short range', async () => {
        const wrapper = mountLine();
        const overlay = wrapper.find(
          '[data-test-id="ds-chart-main"] rect.fill-transparent'
        );
        mockBox(overlay);

        const indexes = [0, 1, 2, 3];
        hoverEach(overlay, indexes, 4);
        await nextTick();

        expect(wrapper.emitted('hover').map(([index]) => index)).toEqual(
          indexes
        );
      });

      it('picks the data point under the cursor on the secondary panel', async () => {
        const wrapper = mountLine({
          labels: longLabels,
          series: [longSeries],
          secondary: longMissed,
        });
        const overlay = wrapper.find(
          '[data-test-id="ds-chart-secondary"] rect.fill-transparent'
        );
        mockBox(overlay);

        const indexes = [0, 1, 2, 5, 10, 15, 20, 29];
        hoverEach(overlay, indexes, 30);
        await nextTick();

        expect(wrapper.emitted('hover').map(([index]) => index)).toEqual(
          indexes
        );
      });

      it('clears the tooltip when the pointer leaves', async () => {
        const wrapper = mountLine();
        const overlay = wrapper.find(
          '[data-test-id="ds-chart-main"] rect.fill-transparent'
        );
        mockBox(overlay);

        movePointer(overlay, clientXOverPoint(1, 4));
        await nextTick();
        expect(wrapper.find('[data-test-id="ds-chart-tooltip"]').exists()).toBe(
          true
        );
        await overlay.trigger('pointerleave');
        expect(wrapper.find('[data-test-id="ds-chart-tooltip"]').exists()).toBe(
          false
        );
      });
    });

    it('exposes the tooltip through a scoped slot', async () => {
      const wrapper = mountLine(
        {},
        {
          slots: {
            tooltip:
              '<template #tooltip="{ label, rows }">{{ label }}={{ rows[0].value }}</template>',
          },
        }
      );

      await wrapper.find('[role="group"]').trigger('focus');
      expect(wrapper.find('[data-test-id="ds-chart-tooltip"]').text()).toBe(
        'Thu=225'
      );
    });

    it('switches to a table view of the same data', async () => {
      const wrapper = mountLine({ secondary: missed, categoryLabel: 'Day' });
      const toggle = wrapper.find('[data-test-id="ds-chart-table-toggle"]');

      expect(toggle.text()).toBe('Show as table');
      await toggle.trigger('click');

      const table = wrapper.find('[data-test-id="ds-chart-table"]');
      expect(table.findAll('th').map(th => th.text())).toEqual([
        'Day',
        'Answered',
        'Missed',
      ]);
      expect(table.findAll('tbody tr')).toHaveLength(4);
      expect(table.find('tbody tr').text()).toContain('212');
      expect(wrapper.find('[data-test-id="ds-chart-main"]').exists()).toBe(
        false
      );
      expect(toggle.text()).toBe('Show as chart');
      expect(toggle.attributes('aria-pressed')).toBe('true');
    });
  });

  describe('bars', () => {
    const funnel = {
      key: 'leads',
      label: 'Clients',
      values: [420, 318, 207, 164, 121],
    };
    const stages = ['New', 'In progress', 'Booked', 'Visited', 'Paid'];

    it('uses one accent hue, the strongest step for the earliest stage', () => {
      const wrapper = mount(DsChartFrame, {
        props: { kind: 'bars', labels: stages, series: [funnel] },
      });
      const bars = wrapper.findAll('[data-test-id="ds-chart-bar"]');

      expect(
        bars.map(bar => bar.classes().find(c => c.startsWith('bg-')))
      ).toEqual([
        'bg-n-chart-1',
        'bg-n-chart-2',
        'bg-n-chart-3',
        'bg-n-chart-4',
        'bg-n-chart-5',
      ]);
      expect(bars[0].attributes('style')).toContain('width: 100%');
      expect(wrapper.text()).toContain('29%');
      expect(wrapper.find('[data-test-id="ds-chart-legend"]').exists()).toBe(
        false
      );
    });

    it('offers a table with value and share', async () => {
      const wrapper = mount(DsChartFrame, {
        props: { kind: 'bars', labels: stages, series: [funnel] },
      });

      await wrapper
        .find('[data-test-id="ds-chart-table-toggle"]')
        .trigger('click');
      const header = wrapper.findAll('[data-test-id="ds-chart-table"] th');
      expect(header.map(th => th.text())).toEqual([
        'Stage',
        'Clients',
        'Share of the first stage',
      ]);
    });

    it('renders step-to-step conversion % on funnel bars, tooltip and table when stepConversion is enabled', async () => {
      const wrapper = mount(DsChartFrame, {
        props: {
          kind: 'bars',
          labels: ['Leads', 'Booked', 'Visited'],
          series: [{ key: 'funnel', label: 'Count', values: [100, 40, 30] }],
          stepConversion: true,
        },
      });

      const metas = wrapper
        .findAll('[data-test-id="ds-chart-bar-meta"]')
        .map(node => node.text());
      expect(metas).toEqual(['· 100%', '→ 40% · 40%', '→ 75% · 30%']);

      await wrapper
        .findAll('[data-test-id="ds-chart-bars"] > div')[2]
        .trigger('focus');
      const tooltipText = wrapper
        .find('[data-test-id="ds-chart-tooltip"]')
        .text();
      expect(tooltipText).toContain('Conversion from previous stage');
      expect(tooltipText).toContain('75%');

      await wrapper
        .find('[data-test-id="ds-chart-table-toggle"]')
        .trigger('click');
      const header = wrapper.findAll('[data-test-id="ds-chart-table"] th');
      expect(header.map(th => th.text())).toEqual([
        'Stage',
        'Count',
        'Conversion from previous stage',
        'Share of the first stage',
      ]);
    });
    it('reserves identical fixed 192px outer frame height across loading, empty, and error states', () => {
      const loading = mount(DsChartFrame, {
        props: { kind: 'bars', loading: true },
      });
      const empty = mount(DsChartFrame, {
        props: { kind: 'bars', labels: [], series: [] },
      });
      const error = mount(DsChartFrame, {
        props: { kind: 'bars', error: true, labels: stages, series: [funnel] },
      });

      expect(
        loading.get('[data-test-id="ds-chart-state-frame"]').attributes('style')
      ).toContain('height: 192px');
      expect(
        empty.get('[data-test-id="ds-chart-state-frame"]').attributes('style')
      ).toContain('height: 192px');
      expect(
        error.get('[data-test-id="ds-chart-state-frame"]').attributes('style')
      ).toContain('height: 192px');
    });

    it.each([1, 8, 20])(
      'reserves fixed 192px outer frame height in data and table views for %i bars (CLS = 0)',
      async barCount => {
        const barLabels = Array.from(
          { length: barCount },
          (_, index) => `Agent ${index + 1}`
        );
        const barValues = Array.from(
          { length: barCount },
          (_, index) => (barCount - index) * 10
        );
        const dataWrapper = mount(DsChartFrame, {
          props: {
            kind: 'bars',
            labels: barLabels,
            series: [{ key: 'sla', label: 'SLA', values: barValues }],
          },
        });

        expect(
          dataWrapper
            .get('[data-test-id="ds-chart-data-frame"]')
            .attributes('style')
        ).toContain('height: 192px');
        expect(
          dataWrapper.get('[data-test-id="ds-chart-bars-viewport"]').classes()
        ).toContain('overflow-y-auto');
        expect(
          dataWrapper.findAll('[data-test-id="ds-chart-bar"]')
        ).toHaveLength(barCount);

        await dataWrapper
          .get('[data-test-id="ds-chart-table-toggle"]')
          .trigger('click');
        expect(
          dataWrapper
            .get('[data-test-id="ds-chart-data-frame"]')
            .attributes('style')
        ).toContain('height: 192px');
      }
    );
  });

  describe('states', () => {
    it('shows empty, loading and error states', async () => {
      const empty = mount(DsChartFrame, { props: { labels: [], series: [] } });
      const loading = mount(DsChartFrame, { props: { loading: true } });
      const error = mount(DsChartFrame, {
        props: { error: true, labels, series: [answered] },
      });

      expect(empty.find('[data-state="empty"]').exists()).toBe(true);
      expect(loading.find('[data-state="loading"]').exists()).toBe(true);
      expect(error.find('[data-state="error"]').exists()).toBe(true);

      await error.find('[data-state="error"] button').trigger('click');
      expect(error.emitted('retry')).toHaveLength(1);
    });

    it('keeps the previous render dimmed while refetching', () => {
      const wrapper = mountLine({ loading: true });

      expect(wrapper.find('[data-test-id="ds-chart-main"]').exists()).toBe(
        true
      );
      expect(wrapper.find('[aria-busy="true"]').classes()).toContain(
        'opacity-60'
      );
    });
  });
});

describe('async chart layout reservations', () => {
  it('keeps the table action in the header before data arrives', async () => {
    const wrapper = mount(DsChartFrame, { props: { loading: true } });
    const toggle = wrapper.get('[data-test-id="ds-chart-table-toggle"]');
    expect(toggle.attributes('disabled')).toBeDefined();
    const text = toggle.text();
    await wrapper.setProps({
      labels: ['Day'],
      series: [{ key: 'a', label: 'A', values: [1] }],
      loading: false,
    });
    expect(wrapper.get('[data-test-id="ds-chart-table-toggle"]').text()).toBe(
      text
    );
    expect(
      wrapper
        .get('[data-test-id="ds-chart-table-toggle"]')
        .attributes('disabled')
    ).toBeUndefined();
  });

  it.each([null, { key: 'b', label: 'Messages', values: [] }])(
    'reserves the exact SVG pixel height while loading',
    async secondary => {
      const wrapper = mount(DsChartFrame, {
        props: { loading: true, secondary },
      });
      const reservation = wrapper.get('[data-test-id="ds-chart-reservation"]');
      const reservedMainHeight =
        reservation.element.firstElementChild.style.height;
      await wrapper.setProps({
        labels: ['Day'],
        series: [{ key: 'a', label: 'A', values: [1] }],
        loading: false,
      });
      const svgMainHeight = wrapper.get('[data-test-id="ds-chart-main"]')
        .element.style.height;
      expect(reservedMainHeight).toBe(svgMainHeight);
    }
  );
});

it('keeps initial zero-valued bars behind the loading reservation until all data arrives', async () => {
  const wrapper = mount(DsChartFrame, {
    props: {
      kind: 'bars',
      labels: ['Inquiries'],
      series: [{ key: 'a', label: 'A', values: [0] }],
      loading: true,
      initialLoading: true,
    },
  });
  expect(wrapper.find('[data-test-id="ds-chart-data-frame"]').exists()).toBe(
    false
  );
  expect(wrapper.find('[data-state="loading"]').exists()).toBe(true);
  await wrapper.setProps({
    initialLoading: false,
    loading: false,
    series: [{ key: 'a', label: 'A', values: [6] }],
  });
  expect(wrapper.find('[data-test-id="ds-chart-data-frame"]').exists()).toBe(
    true
  );
});

describe('normalized chart scale and strict integer ticks', () => {
  it('never renders duplicate 1 / 1 Y-axis ticks when all values are zero', () => {
    const wrapper = mount(DsChartFrame, {
      props: {
        labels: ['20.11', '21.11', '22.11'],
        series: [
          { key: 'resolved', label: 'Закрыто ИИ', values: [0, 0, 0] },
          { key: 'handoff', label: 'Передано оператору', values: [0, 0, 0] },
        ],
      },
    });
    const yLabels = wrapper
      .get('[data-test-id="ds-chart-main"]')
      .findAll('text[text-anchor="end"]')
      .map(node => node.text());

    expect(yLabels).toEqual(['0', '1', '2']);
    expect(new Set(yLabels).size).toBe(yLabels.length);
  });

  it('keeps crisp 1:1 CSS pixel height and proportional 11px labels on both desktop (1440px) and mobile (390px)', async () => {
    let resizeCallback = null;
    const OriginalResizeObserver = global.ResizeObserver;
    global.ResizeObserver = function MockResizeObserver(cb) {
      resizeCallback = cb;
      this.observe = () => {};
      this.disconnect = () => {};
    };

    try {
      const dayLabels = Array.from({ length: 14 }, (_, idx) => `Д${idx + 1}`);
      const wrapper = mount(DsChartFrame, {
        props: {
          labels: dayLabels,
          series: [{ key: 'a', label: 'A', values: dayLabels.map(() => 0) }],
        },
      });

      resizeCallback?.([{ contentRect: { width: 1080 } }]);
      await wrapper.vm.$nextTick();

      const desktopSvg = wrapper.get('[data-test-id="ds-chart-main"]');
      expect(desktopSvg.attributes('viewBox')).toBe('0 0 1080 200');
      expect(desktopSvg.element.style.height).toBe('200px');
      const desktopAxisLabel = desktopSvg.get('text[text-anchor="end"]');
      expect(desktopAxisLabel.classes()).toContain('text-[11px]');
      const desktopXTicks = desktopSvg.findAll('text[text-anchor="middle"]');
      expect(desktopXTicks.length).toBe(5);

      resizeCallback?.([{ contentRect: { width: 342 } }]);
      await wrapper.vm.$nextTick();

      const mobileSvg = wrapper.get('[data-test-id="ds-chart-main"]');
      expect(mobileSvg.attributes('viewBox')).toBe('0 0 342 200');
      expect(mobileSvg.element.style.height).toBe('200px');
      const mobileXTicks = mobileSvg.findAll('text[text-anchor="middle"]');
      expect(mobileXTicks.length).toBe(4);
    } finally {
      global.ResizeObserver = OriginalResizeObserver;
    }
  });

  it('renders kind="executive-bars" with dashed baseline, overlay bars, dark hover tooltip, and hides table toggle when showTableToggle=false', async () => {
    const wrapper = mountLine({
      title: 'Динамика обращений',
      kind: 'executive-bars',
      showTableToggle: false,
      labels: ['1 мая', '2 мая', '3 мая'],
      series: [{ key: 'cur', label: 'Обращения', values: [10, 20, 15] }],
      overlay: { key: 'ov', label: 'Записи', values: [4, 8, 6] },
      baseline: { key: 'prev', label: 'Прошлый период', values: [8, 16, 12] },
    });

    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test-id="ds-chart-baseline"]').exists()).toBe(
      true
    );
    expect(wrapper.findAll('[data-test-id="ds-chart-bar"]')).toHaveLength(3);

    const execGroup = wrapper.get('[data-test-id="ds-chart-executive-bars"]');
    await execGroup.trigger('focus');
    const tooltip = wrapper.get('[data-test-id="ds-chart-tooltip"]');
    expect(tooltip.text()).toContain('3 мая');
    expect(tooltip.text()).toContain('15');
  });

  it('renders kind="funnel" with unclipped full labels, clamped step conversions <= 100%, and bottom summary', () => {
    const wrapper = mountLine({
      title: 'Воронка записей',
      kind: 'funnel',
      stepConversion: true,
      showTableToggle: false,
      labels: ['Обращения', 'Записи', 'Состоявшиеся визиты'],
      series: [{ key: 'funnel', label: 'Этап', values: [10, 80, 5] }],
      summaryLabel: 'Итоговая конверсия',
      summaryValue: '50%',
    });

    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    const funnel = wrapper.get('[data-test-id="ds-chart-funnel"]');
    expect(funnel.text()).toContain('Состоявшиеся визиты');
    expect(funnel.text()).not.toContain('800%');
    expect(funnel.text()).toContain('Итоговая конверсия');
    expect(funnel.text()).toContain('50%');
    const pcts = funnel
      .findAll(
        '[data-test-id="ds-funnel-step-conv"], [data-test-id="ds-funnel-pct"], [data-test-id="ds-funnel-summary"] strong'
      )
      .flatMap(node =>
        [...node.text().matchAll(/(\d+(?:[.,]\d+)?)%/g)].map(m =>
          Number(m[1].replace(',', '.'))
        )
      );
    expect(pcts.length).toBeGreaterThan(0);
    pcts.forEach(p => {
      expect(p).toBeLessThanOrEqual(100);
      expect(p).toBeGreaterThanOrEqual(0);
    });
  });

  it('QA R2 #13: resets hover index when data shrinks and normalizes non-finite inputs without NaN', async () => {
    const wrapper = mountLine({
      kind: 'executive-bars',
      labels: ['Day 1', 'Day 2'],
      series: [{ key: 'count', label: 'Count', values: [10, 20] }],
    });

    const execGroup = wrapper.get('[data-test-id="ds-chart-executive-bars"]');
    await execGroup.trigger('focus');
    expect(wrapper.get('[data-test-id="ds-chart-tooltip"]').text()).toContain(
      '20'
    );

    await wrapper.setProps({
      labels: ['Day 1'],
      series: [{ key: 'count', label: 'Count', values: [10] }],
    });
    expect(wrapper.find('[data-test-id="ds-chart-tooltip"]').exists()).toBe(
      false
    );

    const badFunnel = mountLine({
      kind: 'funnel',
      stepConversion: true,
      labels: ['A', 'B', 'C'],
      series: [{ key: 'f', label: 'Stage', values: [10, 'bad', 3] }],
    });
    expect(badFunnel.text()).not.toContain('NaN');
  });
});
