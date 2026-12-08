import { useState, useId, useMemo } from 'react';
import { twMerge } from 'tailwind-merge';
import { formatINR } from '../../lib/money';

export interface ChartDataPoint {
  label: string;
  income: number;
  outgoing: number;
  fullDate?: string;
}

export interface QuietChartProps {
  data: ChartDataPoint[];
  height?: number;
  className?: string;
  showLegend?: boolean;
  period?: 'TODAY' | 'THIS_MONTH' | 'THIS_YEAR';
}

/** Generate a top-rounded, flat-bottom SVG bar path sitting flush on baselineY */
function createTopRoundedBarPath(
  x: number,
  y: number,
  width: number,
  height: number,
  radius: number
): string {
  if (height <= 0 || width <= 0) return '';
  const r = Math.min(radius, width / 2, height);
  const right = x + width;
  const bottom = y + height;
  return [
    `M ${x.toFixed(1)} ${bottom.toFixed(1)}`,
    `L ${x.toFixed(1)} ${(y + r).toFixed(1)}`,
    `Q ${x.toFixed(1)} ${y.toFixed(1)} ${(x + r).toFixed(1)} ${y.toFixed(1)}`,
    `L ${(right - r).toFixed(1)} ${y.toFixed(1)}`,
    `Q ${right.toFixed(1)} ${y.toFixed(1)} ${right.toFixed(1)} ${(y + r).toFixed(1)}`,
    `L ${right.toFixed(1)} ${bottom.toFixed(1)}`,
    'Z',
  ].join(' ');
}

/** Compute clean financial Y-axis max and 4 equal-interval ticks (5 gridlines) */
export function computeNiceYScale(rawMax: number): { maxVal: number; ticks: number[] } {
  const safeMax = Math.max(rawMax * 1.15, 100);
  const roughStep = safeMax / 4;
  const magnitude = Math.pow(10, Math.floor(Math.log10(roughStep)));
  const residual = roughStep / magnitude;

  let niceNormalized: number;
  if (residual <= 1) niceNormalized = 1;
  else if (residual <= 1.25) niceNormalized = 1.25;
  else if (residual <= 2) niceNormalized = 2;
  else if (residual <= 2.5) niceNormalized = 2.5;
  else if (residual <= 5) niceNormalized = 5;
  else niceNormalized = 10;

  const step = Math.max(25, Math.round(niceNormalized * magnitude));
  const maxVal = step * 4;
  return {
    maxVal,
    ticks: [0, step, step * 2, step * 3, maxVal],
  };
}

/** Format tooltip header date cleanly: converts ISO dates/timestamps to dd/mm/yyyy with no time/offset */
export function formatChartTooltipDate(raw?: string, fallbackLabel?: string): string {
  const val = String(raw || '').trim();
  if (!val) return String(fallbackLabel || '');

  const isoMatch = val.match(/^(\d{4})-(\d{2})-(\d{2})(?:[T\s].*)?$/);
  if (isoMatch) {
    const [, yyyy, mm, dd] = isoMatch;
    return `${dd}/${mm}/${yyyy}`;
  }

  return val;
}

/** Compact X-axis label formatter so dense monthly/daily timelines never collide */
export function formatCompactAxisLabel(
  label: string,
  index: number,
  prevLabel?: string
): string {
  const monthYearMatch = String(label || '').trim().match(/^([A-Za-z]{3,})\s+(\d{4})$/);
  if (monthYearMatch) {
    const mon = monthYearMatch[1].slice(0, 3);
    const yr = monthYearMatch[2];
    const prevMatch = prevLabel?.trim().match(/^([A-Za-z]{3,})\s+(\d{4})$/);
    const showYear = index === 0 || (prevMatch && prevMatch[2] !== yr);
    return showYear ? `${mon} '${yr.slice(-2)}` : mon;
  }
  return label;
}

export const QuietChart: React.FC<QuietChartProps> = ({
  data,
  height = 250,
  className,
  showLegend = true,
  period: _period = 'THIS_MONTH',
}) => {
  const uid = useId();
  const incomeGradId = `${uid}-income-bar`;
  const incomeHoverGradId = `${uid}-income-bar-hover`;
  const outgoingGradId = `${uid}-outgoing-bar`;
  const [hoverIndex, setHoverIndex] = useState<number | null>(null);

  if (!data || data.length === 0) {
    return (
      <div className="flex items-center justify-center h-48 text-[13px] text-text-muted">
        No chart data available
      </div>
    );
  }

  // Wider 680px SVG viewBox ensures crisp, compact typography without bloated scaling on desktop
  const svgWidth = 680;
  const svgHeight = height;
  const padding = { top: 20, right: 20, bottom: 32, left: 46 };
  const chartWidth = svgWidth - padding.left - padding.right;
  const chartHeight = svgHeight - padding.top - padding.bottom;
  const baselineY = padding.top + chartHeight;

  const rawMax = Math.max(...data.map((d) => Math.max(d.income, d.outgoing, 0)), 100);
  const { maxVal, ticks: yTicks } = useMemo(() => computeNiceYScale(rawMax), [rawMax]);

  const slotWidth = chartWidth / data.length;
  const getSlotCenter = (index: number) => padding.left + (index + 0.5) * slotWidth;

  const getY = (val: number) => {
    if (val <= 0) return baselineY;
    return padding.top + chartHeight - (val / maxVal) * chartHeight;
  };

  // Paired bar geometry calibrated for both 7-12 points (FY/Week) and 28-31 points (Month)
  const barGap = data.length > 16 ? 1.5 : 3;
  const maxBarW = data.length <= 8 ? 20 : data.length <= 14 ? 15 : 8;
  const barWidth = Math.max(2.5, Math.min(maxBarW, (slotWidth * 0.68 - barGap) / 2));
  const pairWidth = barWidth * 2 + barGap;
  const cornerRadius = Math.min(4.5, barWidth / 2);

  const hoveredData = hoverIndex !== null ? data[hoverIndex] : null;

  const formatYLabel = (val: number) => {
    if (val === 0) return '0';
    if (val >= 10000000) {
      const n = val / 10000000;
      return `${Number.isInteger(n) ? n : n.toFixed(1)}Cr`;
    }
    if (val >= 100000) {
      const n = val / 100000;
      return `${Number.isInteger(n) ? n : n.toFixed(1)}L`;
    }
    if (val >= 1000) {
      const n = val / 1000;
      return `${Number.isInteger(n) ? n : n.toFixed(1)}k`;
    }
    return `${val}`;
  };

  // Smart X-axis tick distribution
  const timelineTicks = useMemo(() => {
    const total = data.length;
    if (total === 0) return [];

    if (total <= 12) {
      return data.map((d, i) => ({
        index: i,
        x: getSlotCenter(i),
        label: formatCompactAxisLabel(d.label, i, i > 0 ? data[i - 1].label : undefined),
        isMajor: true,
      }));
    }

    const step = total > 22 ? Math.round(total / 6) : Math.round(total / 5);
    const majorSet = new Set<number>([0]);
    for (let i = step; i < total - 1; i += step) {
      majorSet.add(i);
    }
    const lastIndex = total - 1;
    const prevMajor = Array.from(majorSet).pop() || 0;
    if (lastIndex - prevMajor < Math.max(2, Math.floor(step * 0.6))) {
      majorSet.delete(prevMajor);
    }
    majorSet.add(lastIndex);

    return data.map((d, i) => ({
      index: i,
      x: getSlotCenter(i),
      label: formatCompactAxisLabel(d.label, i, i > 0 ? data[i - 1].label : undefined),
      isMajor: majorSet.has(i),
    }));
  }, [data, slotWidth, padding.left]);

  return (
    <div className={twMerge('relative flex flex-col w-full select-none', className)}>
      {showLegend && (
        <div className="flex items-center justify-end gap-5 mb-2 text-[12px] font-medium text-text-muted">
          <div className="flex items-center gap-1.5">
            <span className="w-2.5 h-2.5 rounded-full bg-[#0F766E]" />
            <span className="text-[#374151]">Income</span>
          </div>
          <div className="flex items-center gap-1.5">
            <span className="w-2.5 h-2.5 rounded-full bg-[#94A3B8]" />
            <span className="text-[#6B7280]">Outgoing</span>
          </div>
        </div>
      )}

      <div className="relative w-full">
        <svg
          viewBox={`0 0 ${svgWidth} ${svgHeight}`}
          className="w-full h-auto overflow-visible"
          onMouseLeave={() => setHoverIndex(null)}
        >
          <defs>
            <linearGradient id={incomeGradId} x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stopColor="#0D9488" />
              <stop offset="100%" stopColor="#0F766E" stopOpacity="0.86" />
            </linearGradient>
            <linearGradient id={incomeHoverGradId} x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stopColor="#14B8A6" />
              <stop offset="100%" stopColor="#0F766E" />
            </linearGradient>
            <linearGradient id={outgoingGradId} x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stopColor="#94A3B8" stopOpacity="0.92" />
              <stop offset="100%" stopColor="#CBD5E1" stopOpacity="0.82" />
            </linearGradient>
          </defs>

          {/* Horizontal Gridlines and Clean Y-Axis Ticks */}
          {yTicks.map((val, i) => {
            const y = getY(val);
            const isBase = i === 0;
            return (
              <g key={`y-${val}-${i}`}>
                <text
                  x={padding.left - 10}
                  y={y + 3}
                  textAnchor="end"
                  className="fill-[#94A3B8] text-[9.5px] font-medium tabular-nums"
                >
                  {formatYLabel(val)}
                </text>
                <line
                  x1={padding.left}
                  y1={y}
                  x2={svgWidth - padding.right}
                  y2={y}
                  stroke={isBase ? '#CBD5E1' : '#EDF2F7'}
                  strokeWidth={isBase ? '1.1' : '1'}
                  strokeDasharray={!isBase ? '3 3' : undefined}
                />
              </g>
            );
          })}

          {/* Grouped Luxury Pill-Top Bars per Slot */}
          {data.map((d, i) => {
            const cx = getSlotCenter(i);
            const isHovered = hoverIndex === i;
            const anyHovered = hoverIndex !== null;
            const dimOpacity = anyHovered && !isHovered ? 0.45 : 1;

            const startX = cx - pairWidth / 2;
            const incomeX = startX;
            const outgoingX = startX + barWidth + barGap;

            const rawIncomeH = d.income > 0 ? Math.max(3, baselineY - getY(d.income)) : 0;
            const rawOutgoingH = d.outgoing > 0 ? Math.max(3, baselineY - getY(d.outgoing)) : 0;

            const incomeY = baselineY - rawIncomeH;
            const outgoingY = baselineY - rawOutgoingH;

            return (
              <g key={`slot-${i}`}>
                {/* Subtle Luxury Column Spotlight on Hover */}
                {isHovered && (
                  <rect
                    x={cx - Math.min(slotWidth * 0.46, pairWidth / 2 + 8)}
                    y={padding.top - 4}
                    width={Math.min(slotWidth * 0.92, pairWidth + 16)}
                    height={chartHeight + 4}
                    rx={8}
                    fill="#F1F5F9"
                    opacity={0.75}
                  />
                )}

                <g style={{ opacity: dimOpacity, transition: 'opacity 150ms ease' }}>
                  {/* Income Bar or Micro-Zero Anchor */}
                  {rawIncomeH > 0 ? (
                    <path
                      d={createTopRoundedBarPath(
                        incomeX,
                        incomeY,
                        barWidth,
                        rawIncomeH,
                        cornerRadius
                      )}
                      fill={`url(#${isHovered ? incomeHoverGradId : incomeGradId})`}
                    />
                  ) : (
                    <rect
                      x={incomeX}
                      y={baselineY - 2}
                      width={barWidth}
                      height={2}
                      rx={1}
                      fill="#CCFBF1"
                    />
                  )}

                  {/* Outgoing Bar or Micro-Zero Anchor */}
                  {rawOutgoingH > 0 ? (
                    <path
                      d={createTopRoundedBarPath(
                        outgoingX,
                        outgoingY,
                        barWidth,
                        rawOutgoingH,
                        cornerRadius
                      )}
                      fill={`url(#${outgoingGradId})`}
                    />
                  ) : (
                    <rect
                      x={outgoingX}
                      y={baselineY - 2}
                      width={barWidth}
                      height={2}
                      rx={1}
                      fill="#E2E8F0"
                    />
                  )}
                </g>
              </g>
            );
          })}

          {/* Crisp X-Axis Ticks & Decreased-Font Labels */}
          {timelineTicks.map((tick) => {
            const isHovered = hoverIndex === tick.index;
            return (
              <g key={`tick-${tick.index}`}>
                {tick.isMajor && (
                  <line
                    x1={tick.x}
                    y1={baselineY}
                    x2={tick.x}
                    y2={baselineY + 4}
                    stroke={isHovered ? '#0F766E' : '#CBD5E1'}
                    strokeWidth={isHovered ? '1.3' : '1'}
                  />
                )}
                {tick.isMajor && (
                  <text
                    x={tick.x}
                    y={baselineY + 17}
                    textAnchor="middle"
                    className={`transition-colors ${
                      isHovered
                        ? 'fill-[#0F766E] font-bold text-[9.5px]'
                        : 'fill-[#64748B] font-medium text-[9px]'
                    }`}
                  >
                    {tick.label}
                  </text>
                )}
              </g>
            );
          })}

          {/* Transparent Interactive Columns for Hover & Tap */}
          {data.map((_, i) => {
            const x = padding.left + i * slotWidth;
            return (
              <rect
                key={`hit-${i}`}
                x={x}
                y={padding.top - 4}
                width={slotWidth}
                height={chartHeight + 32}
                fill="transparent"
                className="cursor-pointer"
                onMouseEnter={() => setHoverIndex(i)}
                onClick={() => setHoverIndex((prev) => (prev === i ? null : i))}
              />
            );
          })}
        </svg>

        {/* Floating Luxury Ink Tooltip */}
        {hoverIndex !== null && hoveredData && (() => {
          const cx = getSlotCenter(hoverIndex);
          const xPct = (cx / svgWidth) * 100;
          const barTopY = Math.min(getY(hoveredData.income), getY(hoveredData.outgoing));
          const isNearTop = barTopY < 75;
          const topPosition = isNearTop ? Math.max(barTopY + 18, padding.top + 14) : barTopY - 12;
          const translateYClass = isNearTop ? 'translate-y-0' : '-translate-y-full';

          let translateXClass = '-translate-x-1/2';
          let leftPercent = xPct;
          if (xPct < 18) {
            translateXClass = 'translate-x-0';
            leftPercent = Math.max(2, xPct - 2);
          } else if (xPct > 82) {
            translateXClass = '-translate-x-full';
            leftPercent = Math.min(98, xPct + 2);
          }

          const net = hoveredData.income - hoveredData.outgoing;

          return (
            <div
              className={`absolute pointer-events-none z-30 bg-[#0F172A]/95 backdrop-blur-xs text-white rounded-xl px-3.5 py-2.5 shadow-[0_12px_28px_rgba(15,23,42,0.28)] text-[12px] min-w-[152px] border border-white/10 transform ${translateXClass} ${translateYClass} transition-all duration-75`}
              style={{
                left: `${leftPercent}%`,
                top: `${(topPosition / svgHeight) * 100}%`,
              }}
            >
              <div className="text-[11px] font-semibold text-slate-300 mb-1.5 pb-1 border-b border-white/10">
                {formatChartTooltipDate(hoveredData.fullDate, hoveredData.label)}
              </div>
              <div className="font-bold text-white tabular-nums text-[12px] flex items-center justify-between gap-4">
                <span className="flex items-center gap-1.5 font-normal text-slate-300 text-[11px]">
                  <span className="w-2 h-2 rounded-full bg-[#14B8A6]" />
                  Income
                </span>
                <span className="text-emerald-400">{formatINR(hoveredData.income)}</span>
              </div>
              <div className="text-[12px] font-bold text-white tabular-nums mt-1 flex items-center justify-between gap-4">
                <span className="flex items-center gap-1.5 font-normal text-slate-300 text-[11px]">
                  <span className="w-2 h-2 rounded-full bg-[#94A3B8]" />
                  Outgoing
                </span>
                <span className="text-slate-200">{formatINR(hoveredData.outgoing)}</span>
              </div>
              <div className="text-[11px] font-semibold tabular-nums mt-1.5 pt-1 border-t border-white/10 flex items-center justify-between gap-4">
                <span className="text-slate-400 font-normal text-[10.5px]">Net</span>
                <span className={net >= 0 ? 'text-emerald-400' : 'text-rose-400'}>
                  {net >= 0 ? '+' : ''}
                  {formatINR(net)}
                </span>
              </div>
            </div>
          );
        })()}
      </div>
    </div>
  );
};
