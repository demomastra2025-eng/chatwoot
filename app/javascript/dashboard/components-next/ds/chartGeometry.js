// Pure geometry helpers for DsChartFrame (kept separate so they are testable).

export const CHART_WIDTH = 720;
export const PAD_LEFT = 40;
export const PAD_RIGHT = 12;
export const PAD_TOP = 8;
export const AXIS_BAND = 22;
export const MAX_BAR_WIDTH = 14;
export const RAMP_STEPS = 5;

const NICE_CANDIDATES = [1, 1.5, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20];

// Round an axis maximum up to a clean integer divisible by `intervals` (default
// 2 intervals = 3 grid lines at 0, max/2, max), so integer-count charts never
// produce fractional midpoints or duplicate rounded labels like "0 / 1 / 1".
export const niceMax = (value, intervals = 2) => {
  const minDomain = Math.max(1, Math.ceil(intervals));
  if (!value || !Number.isFinite(value) || value <= 0) return minDomain;
  const power = 10 ** Math.floor(Math.log10(value));
  const matched = NICE_CANDIDATES.map(candidate => candidate * power).find(
    domain =>
      domain >= value &&
      domain >= minDomain &&
      Number.isInteger(domain) &&
      domain % minDomain === 0
  );
  if (matched !== undefined) return matched;
  return Math.ceil(value / minDomain) * minDomain;
};

export const yAxisTicks = maxValue => {
  const domain = niceMax(maxValue, 2);
  return [0, domain / 2, domain];
};

export const xPosition = (index, count, width = CHART_WIDTH) => {
  const inner = Math.max(1, width - PAD_LEFT - PAD_RIGHT);
  if (count <= 1) return PAD_LEFT + inner / 2;
  return PAD_LEFT + (inner * index) / (count - 1);
};

// The hover overlay covers only the plot area (PAD_LEFT .. width - PAD_RIGHT),
// so a pointer inside its box maps onto that range, not onto the whole viewBox.
export const pointerToX = (clientX, box, width = CHART_WIDTH) => {
  const inner = Math.max(1, width - PAD_LEFT - PAD_RIGHT);
  return PAD_LEFT + ((clientX - box.left) / box.width) * inner;
};

export const nearestIndex = (x, count, width = CHART_WIDTH) => {
  if (count <= 1) return 0;
  const inner = Math.max(1, width - PAD_LEFT - PAD_RIGHT);
  const index = Math.round(((x - PAD_LEFT) / inner) * (count - 1));
  return Math.min(count - 1, Math.max(0, index));
};

// A line path that breaks at missing (null / undefined) values.
export const linePath = (values, toX, toY) => {
  let pen = 'M';
  return values
    .map((value, index) => {
      const numeric =
        value === null || value === undefined || value === ''
          ? NaN
          : Number(value);
      if (!Number.isFinite(numeric)) {
        pen = 'M';
        return '';
      }
      const segment = `${pen}${toX(index).toFixed(1)} ${toY(numeric).toFixed(1)}`;
      pen = 'L';
      return segment;
    })
    .filter(Boolean)
    .join(' ');
};

// Column with a rounded data end (top) and a square baseline.
export const columnPath = (x, y, width, height) => {
  if (height <= 0) return '';
  const radius = Math.min(4, width / 2, height);
  const right = x + width;
  const bottom = y + height;
  return [
    `M${x} ${bottom}`,
    `V${y + radius}`,
    `Q${x} ${y} ${x + radius} ${y}`,
    `H${right - radius}`,
    `Q${right} ${y} ${right} ${y + radius}`,
    `V${bottom}`,
    'Z',
  ].join(' ');
};

// Which x labels to print so they never collide: about six on desktop, fewer on
// narrow viewports, and always the last.
export const visibleTickIndexes = (count, maxTicks = 6) => {
  if (!count) return [];
  const step = Math.max(1, Math.ceil(count / maxTicks));
  const indexes = [];
  for (let index = 0; index < count; index += step) {
    if (count - 1 - index >= step / 2 || index === count - 1) {
      indexes.push(index);
    }
  }
  if (indexes[indexes.length - 1] !== count - 1) indexes.push(count - 1);
  return indexes;
};

// Ordinal ramp step (1 = strongest) for stage `index` of `count`: earlier
// stages get stronger steps, spread over the whole ramp. Past five stages
// neighbours may share a step; the labels and values still tell them apart.
export const rampStep = (index, count) => {
  if (count <= 1) return 1;
  return 1 + Math.round((index * (RAMP_STEPS - 1)) / (count - 1));
};
