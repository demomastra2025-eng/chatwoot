<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import DsCard from './DsCard.vue';
import DsState from './DsState.vue';
import DsTable from './DsTable.vue';
import {
  AXIS_BAND,
  CHART_WIDTH,
  MAX_BAR_WIDTH,
  PAD_LEFT,
  PAD_RIGHT,
  PAD_TOP,
  columnPath,
  linePath,
  nearestIndex,
  niceMax,
  pointerToX,
  rampStep,
  visibleTickIndexes,
  xPosition,
  yAxisTicks,
} from './chartGeometry';

// Chart card with line, bars, executive-bars (Deloitte dynamics bar+overlay+
// dashed baseline), and funnel (Deloitte unclipped horizontal funnel) views.
const props = defineProps({
  title: { type: String, default: '' },
  subtitle: { type: String, default: '' },
  kind: {
    type: String,
    default: 'line',
    validator: value =>
      ['line', 'bars', 'executive-bars', 'funnel'].includes(value),
  },
  labels: { type: Array, default: () => [] },
  series: {
    type: Array,
    default: () => [],
    validator: series =>
      series.length <= 2 &&
      series.every(
        item => item.key && item.label && Array.isArray(item.values)
      ),
  },
  secondary: { type: Object, default: null },
  overlay: { type: Object, default: null },
  baseline: { type: Object, default: null },
  categoryLabel: { type: String, default: '' },
  formatValue: { type: Function, default: null },
  height: { type: Number, default: 170 },
  stepConversion: { type: Boolean, default: false },
  stepPercents: { type: Array, default: null },
  showTableToggle: { type: Boolean, default: true },
  summaryLabel: { type: String, default: '' },
  summaryValue: { type: String, default: '' },
  emptyTitle: { type: String, default: '' },
  emptyDescription: { type: String, default: '' },
  loading: { type: Boolean, default: false },
  initialLoading: { type: Boolean, default: false },
  error: { type: Boolean, default: false },
});

const emit = defineEmits(['hover', 'retry']);

const { t, locale } = useI18n();

const showTable = ref(false);
const hoverIndex = ref(null);
const barTooltipTop = ref(0);
const barsScrollRef = ref(null);
const frameRef = ref(null);
const chartWidth = ref(CHART_WIDTH);
let resizeObserver = null;

const syncChartWidth = entryWidth => {
  const measured = Math.round(entryWidth || frameRef.value?.clientWidth || 0);
  if (measured > 0) {
    chartWidth.value = Math.max(240, measured);
  }
};

onMounted(() => {
  syncChartWidth();
  if (typeof ResizeObserver !== 'undefined' && frameRef.value) {
    resizeObserver = new ResizeObserver(entries => {
      syncChartWidth(entries?.[0]?.contentRect?.width);
    });
    resizeObserver.observe(frameRef.value);
  }
});

onBeforeUnmount(() => {
  resizeObserver?.disconnect();
  resizeObserver = null;
});

const SERIES_STROKES = ['stroke-n-brand', 'stroke-n-slate-9'];
const SERIES_SWATCHES = ['bg-n-brand', 'bg-n-slate-9'];
const RAMP_CLASSES = [
  'bg-n-chart-1',
  'bg-n-chart-2',
  'bg-n-chart-3',
  'bg-n-chart-4',
  'bg-n-chart-5',
];
const FUNNEL_FILL_CLASSES = [
  'bg-n-slate-12',
  'bg-n-slate-11',
  'bg-n-brand/80',
  'bg-n-brand',
];

const numberFormat = computed(() => new Intl.NumberFormat(locale.value));
const decimalPercentFormat = computed(
  () => new Intl.NumberFormat(locale.value, { maximumFractionDigits: 1 })
);
const toFiniteNumber = value => {
  if (value === null || value === undefined || value === '') return null;
  const num = Number(value);
  return Number.isFinite(num) ? num : null;
};
const toSafeNonNegative = value => Math.max(0, toFiniteNumber(value) ?? 0);

const format = value => {
  const num = toFiniteNumber(value);
  if (num === null) return '—';
  return props.formatValue
    ? props.formatValue(num)
    : numberFormat.value.format(num);
};
const formatPctDecimal = value => {
  const parsed = toFiniteNumber(value) ?? 0;
  const clamped = Math.min(100, Math.max(0, Math.round(parsed * 10) / 10));
  return `${decimalPercentFormat.value.format(clamped)}%`;
};

const isLine = computed(() => props.kind === 'line');
const isExecutiveBars = computed(() => props.kind === 'executive-bars');
const isFunnel = computed(() => props.kind === 'funnel');
const isCartesian = computed(() => isLine.value || isExecutiveBars.value);
const count = computed(() => props.labels.length);
const hasData = computed(
  () =>
    count.value > 0 &&
    props.series.some(item =>
      item.values.some(value => toFiniteNumber(value) !== null)
    )
);

const legendItems = computed(() => {
  if (isExecutiveBars.value) {
    const items = [];
    if (props.series[0]) {
      items.push({
        key: props.series[0].key,
        label: props.series[0].label,
        swatch: 'bg-n-slate-6',
        mark: 'bar',
      });
    }
    if (props.overlay) {
      items.push({
        key: props.overlay.key,
        label: props.overlay.label,
        swatch: 'bg-n-brand',
        mark: 'bar',
      });
    }
    if (props.baseline) {
      items.push({
        key: props.baseline.key,
        label: props.baseline.label,
        swatch: 'bg-n-slate-7',
        mark: 'dashed',
      });
    }
    return items.length >= 2 ? items : [];
  }
  if (!isLine.value) return [];
  const items = props.series.map((item, index) => ({
    key: item.key,
    label: item.label,
    swatch: SERIES_SWATCHES[index],
    mark: 'line',
  }));
  if (props.secondary) {
    items.push({
      key: props.secondary.key,
      label: props.secondary.label,
      swatch: 'bg-n-slate-11',
      mark: 'bar',
    });
  }
  return items.length >= 2 ? items : [];
});

// ---- cartesian chart geometry (line & executive-bars) ----------------------
const plotBottom = computed(() => PAD_TOP + props.height);
const mainHeight = computed(
  () => plotBottom.value + (isLine.value && props.secondary ? 6 : AXIS_BAND)
);
const barsFrameHeight = computed(() => props.height + AXIS_BAND);
const stateFrameStyle = computed(() => {
  if (isLine.value) return undefined;
  if (isFunnel.value) return { minHeight: `${barsFrameHeight.value}px` };
  return { height: `${barsFrameHeight.value}px` };
});
const dataFrameStyle = computed(() => {
  if (isLine.value || isFunnel.value) return undefined;
  return { height: `${barsFrameHeight.value}px` };
});

const yMax = computed(() => {
  const extractFinite = list =>
    (Array.isArray(list) ? list : [])
      .map(toFiniteNumber)
      .filter(val => val !== null);
  const allValues = [
    ...props.series.flatMap(item => extractFinite(item.values)),
    ...extractFinite(props.overlay?.values),
    ...extractFinite(props.baseline?.values),
  ];
  return niceMax(Math.max(0, ...allValues), 2);
});
const toX = index => xPosition(index, count.value, chartWidth.value);
const toY = value => PAD_TOP + props.height * (1 - value / yMax.value);
const gridLines = computed(() => {
  const seenLabels = new Set();
  return yAxisTicks(yMax.value).reduce((acc, tickValue) => {
    const label = format(tickValue);
    if (seenLabels.has(label)) return acc;
    seenLabels.add(label);
    acc.push({
      value: tickValue,
      y: toY(tickValue),
      label,
    });
    return acc;
  }, []);
});
const paths = computed(() =>
  props.series.map((item, index) => ({
    key: item.key,
    d: linePath(item.values, toX, toY),
    stroke: SERIES_STROKES[index],
  }))
);
const endPoint = computed(() => {
  const values = props.series[0]?.values || [];
  for (let index = values.length - 1; index >= 0; index -= 1) {
    const num = toFiniteNumber(values[index]);
    if (num !== null) {
      return { x: toX(index), y: toY(num) };
    }
  }
  return null;
});
const maxVisibleTicks = computed(() => (chartWidth.value < 480 ? 4 : 6));
const ticks = computed(() =>
  visibleTickIndexes(count.value, maxVisibleTicks.value).map(index => ({
    index,
    x: toX(index),
    label: props.labels[index],
  }))
);

// ---- executive-bars geometry ----------------------------------------------
const execBarWidth = computed(() => {
  const span = Math.max(1, chartWidth.value - PAD_LEFT - PAD_RIGHT);
  const slot = span / Math.max(1, count.value);
  return Math.max(4, Math.min(20, Math.round(slot * 0.56)));
});

const executiveBarItems = computed(() => {
  const primaryValues = props.series[0]?.values || [];
  const overlayValues = props.overlay?.values || [];
  return props.labels.map((label, index) => {
    const rawPrimary = toSafeNonNegative(primaryValues[index]);
    const rawOverlay = toSafeNonNegative(overlayValues[index]);
    const clampedOverlay = props.overlay ? Math.min(rawOverlay, yMax.value) : 0;
    const primaryH = (props.height * rawPrimary) / yMax.value;
    const overlayH = (props.height * clampedOverlay) / yMax.value;
    const cx = toX(index);
    const x = cx - execBarWidth.value / 2;
    return {
      index,
      label,
      x,
      cx,
      width: execBarWidth.value,
      primaryY: plotBottom.value - primaryH,
      primaryH,
      overlayY: plotBottom.value - overlayH,
      overlayH,
    };
  });
});

const baselinePath = computed(() => {
  const vals = props.baseline?.values;
  if (!Array.isArray(vals) || !vals.length) return '';
  return linePath(vals, toX, toY);
});

// ---- secondary line panel geometry ----------------------------------------
const SECONDARY_HEIGHT = 52;
const secondaryMax = computed(() =>
  niceMax(
    Math.max(
      0,
      ...(props.secondary?.values || [])
        .map(toFiniteNumber)
        .filter(val => val !== null)
    ),
    1
  )
);
const secondaryBottom = PAD_TOP + SECONDARY_HEIGHT;
const secondaryFrameHeight = secondaryBottom + AXIS_BAND;
const columnWidth = computed(() =>
  Math.min(
    MAX_BAR_WIDTH,
    (Math.max(1, chartWidth.value - PAD_LEFT - PAD_RIGHT) /
      Math.max(1, count.value)) *
      0.5
  )
);
const columns = computed(() =>
  (props.secondary?.values || []).map((value, index) => {
    const num = toFiniteNumber(value);
    const height =
      num !== null && num > 0
        ? (SECONDARY_HEIGHT * num) / secondaryMax.value
        : 0;
    return {
      index,
      d: columnPath(
        toX(index) - columnWidth.value / 2,
        secondaryBottom - height,
        columnWidth.value,
        height
      ),
    };
  })
);

// ---- hover / keyboard ------------------------------------------------------
const safeHoverIndex = computed(() => {
  if (hoverIndex.value === null) return null;
  if (hoverIndex.value < 0 || hoverIndex.value >= count.value) return null;
  return hoverIndex.value;
});

const setHover = index => {
  const normalized =
    index === null || index === undefined || count.value <= 0
      ? null
      : Math.min(count.value - 1, Math.max(0, index));
  if (hoverIndex.value === normalized) return;
  hoverIndex.value = normalized;
  emit('hover', normalized);
};

watch(count, nextCount => {
  if (
    hoverIndex.value !== null &&
    (nextCount <= 0 || hoverIndex.value >= nextCount)
  ) {
    hoverIndex.value = null;
    emit('hover', null);
  }
});

const onPointerMove = event => {
  const box = event.currentTarget.getBoundingClientRect();
  if (!box.width) return;
  setHover(
    nearestIndex(
      pointerToX(event.clientX, box, chartWidth.value),
      count.value,
      chartWidth.value
    )
  );
};

const onKeydown = event => {
  const step = { ArrowRight: 1, ArrowLeft: -1 }[event.key];
  if (!step || !count.value) return;
  event.preventDefault();
  const current = hoverIndex.value ?? count.value - 1;
  setHover(Math.min(count.value - 1, Math.max(0, current + step)));
};

const clampPercent0to100 = value => {
  if (!Number.isFinite(value)) return 0;
  return Math.min(100, Math.max(0, value));
};

const computeStepPercent = (values, index) => {
  if (index <= 0) return null;
  const explicit = toFiniteNumber(props.stepPercents?.[index]);
  if (explicit !== null) {
    return clampPercent0to100(Math.round(explicit * 10) / 10);
  }
  const prev = toSafeNonNegative(values[index - 1]);
  const cur = toSafeNonNegative(values[index]);
  if (prev <= 0) return 0;
  return clampPercent0to100(Math.round((cur / prev) * 1000) / 10);
};

const computeSharePercent = (value, first) => {
  const base = toSafeNonNegative(first);
  const cur = toSafeNonNegative(value);
  if (base <= 0) return 0;
  return clampPercent0to100(Math.round((cur / base) * 1000) / 10);
};

const tooltipRows = computed(() => {
  const index = safeHoverIndex.value;
  if (index === null) return [];
  if (isExecutiveBars.value) {
    const primary = props.series[0];
    const rows = [];
    if (primary) {
      const curVal = toFiniteNumber(primary.values[index]);
      const baseVal = toFiniteNumber(props.baseline?.values?.[index]);
      let formatted = format(curVal);
      if (curVal !== null && baseVal !== null && baseVal > 0) {
        const diffPct = Math.round(((curVal - baseVal) / baseVal) * 100);
        const sign = diffPct > 0 ? '+' : '';
        formatted = `${formatted} (${sign}${diffPct}%)`;
      }
      rows.push({
        key: primary.key,
        label: primary.label,
        value: formatted,
        swatch: 'bg-n-slate-4',
        mark: 'bar',
      });
    }
    if (props.overlay) {
      rows.push({
        key: props.overlay.key,
        label: props.overlay.label,
        value: format(props.overlay.values[index]),
        swatch: 'bg-n-brand',
        mark: 'bar',
      });
    }
    if (props.baseline) {
      rows.push({
        key: props.baseline.key,
        label: props.baseline.label,
        value: format(props.baseline.values[index]),
        swatch: 'bg-n-slate-7',
        mark: 'line',
      });
    }
    return rows;
  }
  if (!isLine.value) {
    const values = props.series[0]?.values || [];
    const first = values[0];
    const value = values[index];
    const rows = [
      {
        key: props.series[0].key,
        label: props.series[0].label,
        value: format(value),
        swatch: RAMP_CLASSES[rampStep(index, count.value) - 1],
        mark: 'bar',
      },
    ];
    if (props.stepConversion && index > 0) {
      const stepPct = computeStepPercent(values, index);
      rows.push({
        key: 'stepShare',
        label: t('DESIGN_SYSTEM.CHART.STEP_SHARE'),
        value: `${Math.round(stepPct)}%`,
        swatch: '',
        mark: 'none',
      });
    }
    if (index > 0 && first) {
      rows.push({
        key: 'share',
        label: t('DESIGN_SYSTEM.CHART.SHARE'),
        value: `${Math.round(computeSharePercent(value, first))}%`,
        swatch: '',
        mark: 'none',
      });
    }
    return rows;
  }
  const rows = props.series.map((item, seriesIndex) => ({
    key: item.key,
    label: item.label,
    value: format(item.values[index]),
    swatch: SERIES_SWATCHES[seriesIndex],
    mark: 'line',
  }));
  if (props.secondary) {
    rows.push({
      key: props.secondary.key,
      label: props.secondary.label,
      value: format(props.secondary.values[index]),
      swatch: 'bg-n-slate-11',
      mark: 'bar',
    });
  }
  return rows;
});

const tooltipStyle = computed(() => {
  if (!isCartesian.value)
    return { top: `${barTooltipTop.value}px`, right: '0px' };
  const idx = safeHoverIndex.value ?? 0;
  const percent = (toX(idx) / chartWidth.value) * 100;
  return percent > 60
    ? { top: '8px', right: `calc(${100 - percent}% + 12px)` }
    : { top: '8px', left: `calc(${percent}% + 12px)` };
});

// ---- bars & funnel ---------------------------------------------------------
const bars = computed(() => {
  const rawValues = props.series[0]?.values || [];
  const values = rawValues.map(toSafeNonNegative);
  const max = Math.max(0, ...values);
  const first = values[0] ?? 0;
  return values.map((value, index) => {
    const sharePct = first > 0 ? computeSharePercent(value, first) : null;
    const share = sharePct !== null ? `${Math.round(sharePct)}%` : '';
    const stepPct = computeStepPercent(values, index);
    const stepShare = stepPct !== null ? `${Math.round(stepPct)}%` : '—';
    let meta = share ? `· ${share}` : '';
    if (props.stepConversion && index > 0) {
      meta = share ? `→ ${stepShare} · ${share}` : `→ ${stepShare}`;
    }
    const funnelColorIdx = Math.min(
      FUNNEL_FILL_CLASSES.length - 1,
      Math.floor(
        (index / Math.max(1, values.length - 1)) *
          (FUNNEL_FILL_CLASSES.length - 1)
      )
    );
    const denom = isFunnel.value ? first : max;
    const widthPct = denom > 0 ? clampPercent0to100((value / denom) * 100) : 0;
    return {
      index,
      label: props.labels[index],
      value: format(value),
      width: `${widthPct}%`,
      share,
      shareDecimal: sharePct !== null ? formatPctDecimal(sharePct) : '',
      stepShare,
      stepDecimal: stepPct !== null ? formatPctDecimal(stepPct) : '—',
      stepArrowLabel: stepPct !== null ? `→ ${formatPctDecimal(stepPct)}` : '—',
      meta,
      fill: RAMP_CLASSES[rampStep(index, values.length) - 1],
      funnelFill: FUNNEL_FILL_CLASSES[funnelColorIdx],
    };
  });
});

const onBarEnter = (event, index) => {
  const scrollTop = barsScrollRef.value?.scrollTop || 0;
  barTooltipTop.value = Math.max(
    0,
    event.currentTarget.offsetTop -
      scrollTop +
      event.currentTarget.offsetHeight +
      4
  );
  setHover(index);
};

// ---- table view ------------------------------------------------------------
const tableColumns = computed(() => {
  const category = {
    key: 'category',
    label:
      props.categoryLabel ||
      (isCartesian.value
        ? t('DESIGN_SYSTEM.CHART.CATEGORY')
        : t('DESIGN_SYSTEM.CHART.STAGE')),
  };
  if (!isCartesian.value) {
    const barCols = [
      category,
      { key: 'value', label: props.series[0]?.label || '', numeric: true },
    ];
    if (props.stepConversion) {
      barCols.push({
        key: 'stepShare',
        label: t('DESIGN_SYSTEM.CHART.STEP_SHARE'),
        numeric: true,
      });
    }
    barCols.push({
      key: 'share',
      label: t('DESIGN_SYSTEM.CHART.SHARE'),
      numeric: true,
    });
    return barCols;
  }
  const columnsList = props.series.map(item => ({
    key: item.key,
    label: item.label,
    numeric: true,
  }));
  if (props.overlay) {
    columnsList.push({
      key: props.overlay.key,
      label: props.overlay.label,
      numeric: true,
    });
  }
  if (props.baseline) {
    columnsList.push({
      key: props.baseline.key,
      label: props.baseline.label,
      numeric: true,
    });
  }
  if (props.secondary) {
    columnsList.push({
      key: props.secondary.key,
      label: props.secondary.label,
      numeric: true,
    });
  }
  return [category, ...columnsList];
});

const tableRows = computed(() =>
  props.labels.map((label, index) => {
    if (!isCartesian.value) {
      return {
        id: index,
        category: label,
        value: bars.value[index]?.value,
        stepShare: bars.value[index]?.stepShare,
        share: bars.value[index]?.share,
      };
    }
    const row = { id: index, category: label };
    props.series.forEach(item => {
      row[item.key] = format(item.values[index]);
    });
    if (props.overlay) {
      row[props.overlay.key] = format(props.overlay.values[index]);
    }
    if (props.baseline) {
      row[props.baseline.key] = format(props.baseline.values[index]);
    }
    if (props.secondary) {
      row[props.secondary.key] = format(props.secondary.values[index]);
    }
    return row;
  })
);
</script>

<template>
  <DsCard as="figure" class="m-0 flex h-full flex-col">
    <template #header>
      <div
        class="flex min-w-0 basis-full flex-col gap-0.5 md:basis-auto md:flex-1"
      >
        <h3
          class="m-0 min-h-[2lh] text-[14.5px] font-semibold leading-5 tracking-[-0.01em] text-n-slate-12"
        >
          {{ title }}
        </h3>
        <div v-if="subtitle" class="text-xs leading-4 text-n-slate-11">
          {{ subtitle }}
        </div>
      </div>
    </template>
    <template #actions>
      <ul
        v-if="legendItems.length && !showTable"
        class="reset-base m-0 flex list-none flex-wrap gap-x-3.5 gap-y-1 p-0"
        :aria-label="t('DESIGN_SYSTEM.CHART.LEGEND')"
        data-test-id="ds-chart-legend"
      >
        <li
          v-for="item in legendItems"
          :key="item.key"
          class="inline-flex items-center gap-1.5 text-[11.5px] text-n-slate-11"
        >
          <span
            v-if="item.mark === 'dashed'"
            class="inline-block h-0 w-3.5 flex-shrink-0 border-0 border-t-2 border-dashed border-n-slate-7"
            aria-hidden="true"
          />
          <span
            v-else
            class="inline-block flex-shrink-0"
            :class="[
              item.swatch,
              item.mark === 'line'
                ? 'h-0.5 w-3.5 rounded-full'
                : 'size-2 rounded-[2px]',
            ]"
            aria-hidden="true"
          />
          {{ item.label }}
        </li>
      </ul>
      <button
        v-if="showTableToggle"
        type="button"
        :disabled="!hasData || error || initialLoading"
        class="m-0 rounded-ds-control bg-transparent px-1.5 py-0.5 leading-4 text-ds-caption text-n-slate-11 hover:bg-n-slate-3 hover:text-n-slate-12 focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
        :aria-pressed="showTable"
        data-test-id="ds-chart-table-toggle"
        @click="showTable = !showTable"
      >
        {{
          showTable
            ? t('DESIGN_SYSTEM.CHART.SHOW_CHART')
            : t('DESIGN_SYSTEM.CHART.SHOW_TABLE')
        }}
      </button>
    </template>

    <div ref="frameRef" class="w-full min-w-0 flex-1">
      <div
        v-if="error || !hasData || initialLoading"
        class="relative flex flex-col justify-center"
        :style="stateFrameStyle"
        data-test-id="ds-chart-state-frame"
      >
        <!-- Reserve the exact pixel height of the loaded chart (CLS = 0). -->
        <div
          v-if="isCartesian"
          aria-hidden="true"
          data-test-id="ds-chart-reservation"
        >
          <div :style="{ height: `${mainHeight}px` }" />
          <div v-if="isLine && secondary" class="mt-3">
            <div class="invisible text-ds-caption">{{ secondary.label }}</div>
            <div :style="{ height: `${secondaryFrameHeight}px` }" />
          </div>
        </div>
        <div
          :class="
            isCartesian
              ? 'absolute inset-0 flex items-center justify-center'
              : ''
          "
        >
          <DsState v-if="error" state="error" compact @retry="emit('retry')" />
          <DsState v-else-if="loading" state="loading" compact />
          <DsState
            v-else
            state="empty"
            compact
            :title="emptyTitle || undefined"
            :description="emptyDescription || undefined"
          />
        </div>
      </div>

      <div
        v-else
        class="relative transition-opacity duration-150"
        :style="dataFrameStyle"
        :class="{ 'opacity-60': loading }"
        :aria-busy="loading || undefined"
        data-test-id="ds-chart-data-frame"
      >
        <div v-if="showTable && showTableToggle" class="-mx-5">
          <DsTable
            :columns="tableColumns"
            :rows="tableRows"
            :caption="title"
            data-test-id="ds-chart-table"
          />
        </div>

        <!-- EXECUTIVE BAR + OVERLAY + DASHED BASELINE DYNAMICS CHART -->
        <div
          v-else-if="isExecutiveBars"
          class="relative rounded-sm outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
          tabindex="0"
          role="group"
          :aria-label="title || undefined"
          data-test-id="ds-chart-executive-bars"
          @keydown="onKeydown"
          @focus="setHover(count - 1)"
          @blur="setHover(null)"
        >
          <svg
            :viewBox="`0 0 ${chartWidth} ${mainHeight}`"
            :style="{ height: `${barsFrameHeight}px` }"
            class="block w-full overflow-visible"
            aria-hidden="true"
            data-test-id="ds-chart-main"
          >
            <g data-test-id="ds-chart-grid">
              <g v-for="line in gridLines" :key="line.value">
                <line
                  :x1="PAD_LEFT"
                  :x2="chartWidth - PAD_RIGHT"
                  :y1="line.y"
                  :y2="line.y"
                  class="stroke-n-weak"
                  stroke-width="1"
                  shape-rendering="crispEdges"
                />
                <text
                  :x="PAD_LEFT - 8"
                  :y="line.y + 3.5"
                  text-anchor="end"
                  class="fill-n-slate-10 text-[11px] font-normal tabular-nums"
                >
                  {{ line.label }}
                </text>
              </g>
            </g>

            <path
              v-if="baselinePath"
              :d="baselinePath"
              fill="none"
              class="stroke-n-slate-7"
              stroke-width="1.75"
              stroke-dasharray="4 4"
              stroke-linejoin="round"
              stroke-linecap="round"
              data-test-id="ds-chart-baseline"
            />

            <g data-test-id="ds-chart-exec-bars-group">
              <g v-for="bar in executiveBarItems" :key="bar.index">
                <rect
                  :x="bar.x"
                  :y="bar.primaryY"
                  :width="bar.width"
                  :height="Math.max(0, bar.primaryH)"
                  rx="2"
                  :class="
                    safeHoverIndex === bar.index
                      ? 'fill-n-slate-12'
                      : 'fill-n-slate-6'
                  "
                  class="transition-colors duration-100"
                  data-test-id="ds-chart-bar"
                />
                <rect
                  v-if="overlay && bar.overlayH > 0"
                  :x="bar.x"
                  :y="bar.overlayY"
                  :width="bar.width"
                  :height="Math.max(0, bar.overlayH)"
                  rx="2"
                  class="fill-n-brand"
                />
              </g>
            </g>

            <text
              v-for="tick in ticks"
              :key="tick.index"
              :x="tick.x"
              :y="mainHeight - 4"
              text-anchor="middle"
              :class="
                safeHoverIndex === tick.index
                  ? 'fill-n-slate-12 font-semibold'
                  : 'fill-n-slate-10 font-normal'
              "
              class="text-[11px]"
            >
              {{ tick.label }}
            </text>

            <rect
              :x="PAD_LEFT"
              y="0"
              :width="Math.max(1, chartWidth - PAD_LEFT - PAD_RIGHT)"
              :height="mainHeight"
              class="fill-transparent"
              @pointermove="onPointerMove"
              @pointerleave="setHover(null)"
            />
          </svg>
        </div>

        <!-- LINE CHART -->
        <div
          v-else-if="isLine"
          class="relative outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
          tabindex="0"
          role="group"
          :aria-label="title || undefined"
          @keydown="onKeydown"
          @focus="setHover(count - 1)"
          @blur="setHover(null)"
        >
          <svg
            :viewBox="`0 0 ${chartWidth} ${mainHeight}`"
            :style="{ height: `${mainHeight}px` }"
            class="block w-full overflow-visible"
            aria-hidden="true"
            data-test-id="ds-chart-main"
          >
            <g data-test-id="ds-chart-grid">
              <g v-for="line in gridLines" :key="line.value">
                <line
                  :x1="PAD_LEFT"
                  :x2="chartWidth - PAD_RIGHT"
                  :y1="line.y"
                  :y2="line.y"
                  class="stroke-n-weak"
                  stroke-width="1"
                  shape-rendering="crispEdges"
                />
                <text
                  :x="PAD_LEFT - 8"
                  :y="line.y + 3.5"
                  text-anchor="end"
                  class="fill-n-slate-11 text-[11px] font-normal tabular-nums"
                >
                  {{ line.label }}
                </text>
              </g>
            </g>
            <line
              v-if="safeHoverIndex !== null"
              :x1="toX(safeHoverIndex)"
              :x2="toX(safeHoverIndex)"
              :y1="PAD_TOP"
              :y2="plotBottom"
              class="stroke-n-slate-9"
              stroke-width="1"
              shape-rendering="crispEdges"
            />
            <path
              v-for="(path, index) in paths"
              :key="path.key"
              :d="path.d"
              fill="none"
              :class="path.stroke"
              stroke-width="2"
              stroke-linejoin="round"
              stroke-linecap="round"
              :data-test-id="`ds-chart-line-${index}`"
            />
            <circle
              v-if="endPoint"
              :cx="endPoint.x"
              :cy="endPoint.y"
              r="4"
              class="fill-n-brand stroke-n-solid-2"
              stroke-width="2"
            />
            <template v-if="!secondary">
              <text
                v-for="tick in ticks"
                :key="tick.index"
                :x="tick.x"
                :y="mainHeight - 4"
                text-anchor="middle"
                class="fill-n-slate-11 text-[11px] font-normal"
              >
                {{ tick.label }}
              </text>
            </template>
            <rect
              :x="PAD_LEFT"
              y="0"
              :width="Math.max(1, chartWidth - PAD_LEFT - PAD_RIGHT)"
              :height="mainHeight"
              class="fill-transparent"
              @pointermove="onPointerMove"
              @pointerleave="setHover(null)"
            />
          </svg>

          <div v-if="secondary" class="mt-3" data-test-id="ds-chart-secondary">
            <div class="text-ds-caption text-n-slate-11">
              {{ secondary.label }}
            </div>
            <svg
              :viewBox="`0 0 ${chartWidth} ${secondaryFrameHeight}`"
              :style="{ height: `${secondaryFrameHeight}px` }"
              class="block w-full overflow-visible"
              aria-hidden="true"
            >
              <text
                :x="PAD_LEFT - 8"
                :y="PAD_TOP + 3.5"
                text-anchor="end"
                class="fill-n-slate-11 text-[11px] font-normal tabular-nums"
              >
                {{ format(secondaryMax) }}
              </text>
              <line
                :x1="PAD_LEFT"
                :x2="chartWidth - PAD_RIGHT"
                :y1="secondaryBottom"
                :y2="secondaryBottom"
                class="stroke-n-weak"
                stroke-width="1"
                shape-rendering="crispEdges"
              />
              <line
                v-if="safeHoverIndex !== null"
                :x1="toX(safeHoverIndex)"
                :x2="toX(safeHoverIndex)"
                :y1="PAD_TOP"
                :y2="secondaryBottom"
                class="stroke-n-slate-9"
                stroke-width="1"
                shape-rendering="crispEdges"
              />
              <path
                v-for="column in columns"
                :key="column.index"
                :d="column.d"
                :class="
                  safeHoverIndex === column.index
                    ? 'fill-n-slate-12'
                    : 'fill-n-slate-11'
                "
              />
              <text
                v-for="tick in ticks"
                :key="tick.index"
                :x="tick.x"
                :y="secondaryFrameHeight - 4"
                text-anchor="middle"
                class="fill-n-slate-11 text-[11px] font-normal"
              >
                {{ tick.label }}
              </text>
              <rect
                :x="PAD_LEFT"
                y="0"
                :width="Math.max(1, chartWidth - PAD_LEFT - PAD_RIGHT)"
                :height="secondaryFrameHeight"
                class="fill-transparent"
                @pointermove="onPointerMove"
                @pointerleave="setHover(null)"
              />
            </svg>
          </div>
        </div>

        <!-- DELOITTE HORIZONTAL FUNNEL (UNCLIPPED FULL STAGE LABELS) -->
        <div
          v-else-if="isFunnel"
          class="flex flex-col justify-between"
          data-test-id="ds-chart-funnel"
        >
          <div class="flex flex-col gap-3.5" data-test-id="ds-chart-bars">
            <div
              v-for="bar in bars"
              :key="bar.index"
              class="flex flex-col gap-1.5"
              data-test-id="ds-funnel-row"
            >
              <div
                class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1 text-[13px]"
              >
                <span
                  class="font-medium leading-snug text-n-slate-12 break-words"
                  data-test-id="ds-funnel-stage-label"
                >
                  {{ bar.label }}
                </span>
                <span
                  class="inline-flex shrink-0 items-baseline gap-2.5 tabular-nums"
                >
                  <span
                    v-if="stepConversion && bar.index > 0"
                    class="rounded bg-n-alpha-2 px-1.5 py-0.5 text-[11px] font-medium text-n-slate-11"
                    data-test-id="ds-funnel-step-conv"
                  >
                    {{ bar.stepArrowLabel }}
                  </span>
                  <span
                    class="text-[13.5px] font-semibold text-n-slate-12"
                    data-test-id="ds-funnel-count"
                  >
                    {{ bar.value }}
                  </span>
                  <span
                    v-if="bar.shareDecimal"
                    class="min-w-[44px] text-end text-xs text-n-slate-11"
                    data-test-id="ds-funnel-pct"
                  >
                    {{ bar.shareDecimal }}
                  </span>
                </span>
              </div>
              <div
                class="h-2.5 w-full overflow-hidden rounded-[3px] bg-n-alpha-2"
              >
                <div
                  class="h-full rounded-[3px] transition-[width] duration-200 ease-out"
                  :class="bar.funnelFill"
                  :style="{ width: bar.width }"
                  data-test-id="ds-chart-bar"
                />
              </div>
            </div>
          </div>

          <div
            v-if="summaryLabel || summaryValue"
            class="mt-4 flex flex-wrap items-center justify-between gap-2 border-0 border-t border-solid border-n-weak pt-3 text-xs text-n-slate-11"
            data-test-id="ds-funnel-summary"
          >
            <span>{{ summaryLabel }}</span>
            <strong class="font-semibold text-n-slate-12 tabular-nums">
              {{ summaryValue }}
            </strong>
          </div>
        </div>

        <!-- LEGACY HORIZONTAL BARS (UNCLIPPED LABELS + CLAMPED CONVERSION) -->
        <div
          v-else
          ref="barsScrollRef"
          class="h-full overflow-y-auto"
          data-test-id="ds-chart-bars-viewport"
          @scroll="setHover(null)"
        >
          <div
            class="relative grid content-start gap-[11px]"
            data-test-id="ds-chart-bars"
          >
            <div
              v-for="bar in bars"
              :key="bar.index"
              class="grid grid-cols-[minmax(0,11rem)_minmax(0,1fr)_auto] items-center gap-3 rounded-sm outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
              tabindex="0"
              @pointerenter="onBarEnter($event, bar.index)"
              @pointerleave="setHover(null)"
              @focus="onBarEnter($event, bar.index)"
              @blur="setHover(null)"
            >
              <span class="break-words text-sm leading-snug text-n-slate-12">{{
                bar.label
              }}</span>
              <span class="block h-2.5">
                <span
                  class="block h-full rounded-e transition-opacity"
                  :class="[
                    bar.fill,
                    {
                      'opacity-70':
                        safeHoverIndex !== null && safeHoverIndex !== bar.index,
                    },
                  ]"
                  :style="{ width: bar.width }"
                  data-test-id="ds-chart-bar"
                />
              </span>
              <span
                class="whitespace-nowrap text-end text-sm font-medium tabular-nums text-n-slate-12"
              >
                {{ bar.value }}
                <span
                  v-if="bar.meta"
                  class="text-xs font-normal text-n-slate-11"
                  data-test-id="ds-chart-bar-meta"
                >
                  {{ bar.meta }}
                </span>
              </span>
            </div>
          </div>

          <div
            v-if="summaryLabel || summaryValue"
            class="mt-4 flex flex-wrap items-center justify-between gap-2 border-0 border-t border-solid border-n-weak pt-3 text-xs text-n-slate-11"
            data-test-id="ds-funnel-summary"
          >
            <span>{{ summaryLabel }}</span>
            <strong class="font-semibold text-n-slate-12 tabular-nums">
              {{ summaryValue }}
            </strong>
          </div>
        </div>

        <div
          v-if="safeHoverIndex !== null && !showTable && !isFunnel"
          class="pointer-events-none absolute z-10 min-w-[164px] rounded-lg px-3 py-2 text-xs transition-opacity duration-150 ease-out"
          :class="
            isExecutiveBars
              ? 'bg-n-slate-12 text-n-solid-1 shadow-sm'
              : 'border border-solid border-n-weak bg-n-solid-2 text-n-slate-12'
          "
          :style="tooltipStyle"
          role="status"
          aria-live="polite"
          data-test-id="ds-chart-tooltip"
        >
          <slot
            name="tooltip"
            :index="safeHoverIndex"
            :label="labels[safeHoverIndex]"
            :rows="tooltipRows"
          >
            <div
              class="mb-1 font-semibold"
              :class="isExecutiveBars ? 'text-n-solid-1' : 'text-n-slate-12'"
            >
              {{ labels[safeHoverIndex] }}
            </div>
            <div
              v-for="row in tooltipRows"
              :key="row.key"
              class="flex items-center gap-2 leading-5"
            >
              <span
                v-if="row.mark !== 'none'"
                class="inline-block flex-shrink-0"
                :class="[
                  row.swatch,
                  row.mark === 'line'
                    ? 'h-0.5 w-2.5 rounded-full'
                    : 'size-2 rounded-sm',
                ]"
                aria-hidden="true"
              />
              <span
                :class="
                  isExecutiveBars ? 'text-n-solid-1/75' : 'text-n-slate-11'
                "
              >
                {{ row.label }}
              </span>
              <span
                class="font-semibold tabular-nums ms-auto"
                :class="isExecutiveBars ? 'text-n-solid-1' : 'text-n-slate-12'"
              >
                {{ row.value }}
              </span>
            </div>
          </slot>
        </div>
      </div>
    </div>
  </DsCard>
</template>
