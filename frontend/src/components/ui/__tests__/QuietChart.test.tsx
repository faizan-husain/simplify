import { describe, it, expect } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { QuietChart, computeNiceYScale, formatCompactAxisLabel } from '../QuietChart';

describe('QuietChart Luxury SaaS Bars & Axis Formatting', () => {
  it('computes clean human-friendly Y-axis ticks without ugly values like 660', () => {
    const scale800 = computeNiceYScale(800);
    expect(scale800.ticks).toEqual([0, 250, 500, 750, 1000]);

    const scale1400 = computeNiceYScale(1400);
    expect(scale1400.ticks).toEqual([0, 500, 1000, 1500, 2000]);
  });

  it('formats FY month labels compactly so adjacent months never overlap', () => {
    const raw = ['Apr 2026', 'May 2026', 'Jun 2026', 'Dec 2026', 'Jan 2027'];
    const formatted = raw.map((lbl, idx) =>
      formatCompactAxisLabel(lbl, idx, idx > 0 ? raw[idx - 1] : undefined)
    );
    expect(formatted).toEqual(["Apr '26", 'May', 'Jun', 'Dec', "Jan '27"]);
  });

  it('renders paired pill bars and displays full month label in hover tooltip', () => {
    const { container } = render(
      <QuietChart
        data={[
          { label: 'Apr 2026', income: 0, outgoing: 0 },
          { label: 'Nov 2026', income: 850, outgoing: 200 },
          { label: 'Dec 2026', income: 1200, outgoing: 400 },
        ]}
      />
    );

    expect(screen.getByText("Apr '26")).toBeDefined();
    expect(screen.getByText('Nov')).toBeDefined();
    expect(screen.getByText('Dec')).toBeDefined();

    const hitTargets = container.querySelectorAll('rect.cursor-pointer');
    expect(hitTargets.length).toBe(3);

    fireEvent.mouseEnter(hitTargets[1]);
    expect(screen.getByText('Nov 2026')).toBeDefined();
    expect(screen.getByText('₹850')).toBeDefined();
    expect(screen.getByText('₹200')).toBeDefined();
  });
});
