import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { Layout } from '../Layout';

const { authState } = vi.hoisted(() => ({
  authState: {
    user: { id: 'u-1' },
    loading: false,
    signOut: vi.fn(),
    business: { id: 'biz-1', name: 'Simplify Shop', job_management_enabled: true },
    member: { id: 'mem-1', business_id: 'biz-1', role: 'OWNER', name: 'Owner' },
  },
}));

vi.mock('../../../context/AuthContext', () => ({
  useAuth: () => authState,
}));

vi.mock('../../../hooks/useRealtimeSync', () => ({
  useRealtimeSync: vi.fn(),
}));

vi.mock('../../../context/KeyboardShortcutContext', () => ({
  useKeyboardShortcuts: () => ({
    isCommandPaletteOpen: false,
    setCommandPaletteOpen: vi.fn(),
    isShortcutsHelpOpen: false,
    setShortcutsHelpOpen: vi.fn(),
  }),
}));

vi.mock('../../../context/PwaContext', () => ({
  usePwa: () => ({
    isInstalled: false,
    openInstallModal: vi.fn(),
  }),
}));

vi.mock('../../ui/Toast', () => ({
  useToast: () => ({ showToast: vi.fn() }),
}));

vi.mock('../CommandPalette', () => ({
  CommandPalette: () => null,
}));

vi.mock('../KeyboardShortcutsModal', () => ({
  KeyboardShortcutsModal: () => null,
}));

vi.mock('../RightShortcutBar', () => ({
  RightShortcutBar: () => null,
}));

vi.mock('../../mobile/MobileProfileSheet', () => ({
  MobileProfileSheet: () => null,
}));

describe('Desktop Sidebar Submenus (Zoho Books style)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    localStorage.setItem('simplify_sidebar_collapsed', 'false');
  });

  const renderLayout = (initialEntry = '/') =>
    render(
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route path="/" element={<Layout />}>
            <Route index element={<div data-testid="page-outlet">Home</div>} />
            <Route path="*" element={<div data-testid="page-outlet">Page</div>} />
          </Route>
        </Routes>
      </MemoryRouter>
    );

  it('expands Money (6 tabs), Jobs (5 tabs), Reports (11 tabs), and More (excluding Settings) in desktop sidebar while keeping mobile nav untouched', () => {
    const { container } = renderLayout('/');
    const aside = container.querySelector('aside')!;

    // 0. New Bill standalone nav item is removed; Bills row has hover '+' New Bill button
    expect(aside).not.toHaveTextContent('New Bill');
    const quickNewBillBtn = aside.querySelector('button[aria-label="New Bill"]')!;
    expect(quickNewBillBtn).toBeInTheDocument();

    // 1. Money -> expands 6 tabs ONLY without navigating away from Home
    const moneyToggle = aside.querySelector('button[aria-expanded]')!;
    expect(moneyToggle).toHaveTextContent('Money');
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'false');

    fireEvent.click(moneyToggle);
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'true');
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Home');
    ['Dues', 'Receipts (IN)', 'Payments (OUT)', 'Cash & Bank', 'Expenses', 'Loans'].forEach((label) => {
      expect(aside).toHaveTextContent(label);
    });

    // 2. Jobs -> 5 tabs (still stays on Home until submenu clicked)
    const jobsToggle = Array.from(aside.querySelectorAll('button[aria-expanded]')).find((b) =>
      b.textContent?.includes('Jobs')
    )!;
    fireEvent.click(jobsToggle);
    expect(jobsToggle).toHaveAttribute('aria-expanded', 'true');
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Home');
    ['Current Queue', 'Late Jobs', 'Yellow Box', 'Red Box', 'Completed'].forEach((label) => {
      expect(aside).toHaveTextContent(label);
    });

    // 3. Reports -> 11 tabs
    const reportsToggle = Array.from(aside.querySelectorAll('button[aria-expanded]')).find((b) =>
      b.textContent?.includes('Reports')
    )!;
    fireEvent.click(reportsToggle);
    expect(reportsToggle).toHaveAttribute('aria-expanded', 'true');
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Home');
    [
      'P&L',
      'Ledgers',
      'Cash & Bank',
      'Bills',
      'Receipts',
      'Payments',
      'Expenses',
      'Dues',
      'Loans',
      'Jobs',
      'Commission',
    ].forEach((label) => {
      expect(aside).toHaveTextContent(label);
    });

    // 4. More -> Customers, Vendors, Services & Job Types, Staff & Commission, Recently Deleted (no Settings inside More submenu)
    const moreToggle = Array.from(aside.querySelectorAll('button[aria-expanded]')).find((b) =>
      b.textContent?.includes('More')
    )!;
    fireEvent.click(moreToggle);
    expect(moreToggle).toHaveAttribute('aria-expanded', 'true');

    const moreGroupWrapper = moreToggle.parentElement!;
    ['Customers', 'Vendors', 'Services & Job Types', 'Staff & Commission', 'Recently Deleted'].forEach((label) => {
      expect(moreGroupWrapper).toHaveTextContent(label);
    });
    expect(moreGroupWrapper).not.toHaveTextContent('Settings');

    // Mobile bottom navigation stays unchanged (flat links, no accordion toggles)
    const mobileNav = container.querySelector('nav.md\\:hidden')!;
    expect(mobileNav.querySelectorAll('button[aria-expanded]')).toHaveLength(0);
    expect(screen.getAllByRole('link').length).toBeGreaterThan(0);

    // Clicking a submenu item or Bills / Dashboard closes any previously expanded submenu
    fireEvent.click(moneyToggle);
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'true');
    const billsLink = Array.from(aside.querySelectorAll('a')).find((a) => a.textContent === 'Bills')!;
    fireEvent.click(billsLink);
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'false');

    fireEvent.click(moneyToggle);
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'true');
    const dashboardLink = Array.from(aside.querySelectorAll('a')).find((a) => a.getAttribute('href') === '/')!;
    fireEvent.click(dashboardLink);
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'false');

    fireEvent.click(moneyToggle);
    fireEvent.click(screen.getByRole('button', { name: 'Payments (OUT)' }));
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Page');
    fireEvent.click(quickNewBillBtn);
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Page');
    expect(moneyToggle).toHaveAttribute('aria-expanded', 'false');
  });

  it('transitions safely from loading=true to loading=false without hook-order mismatch', () => {
    authState.loading = true;
    const { rerender } = renderLayout('/');
    expect(screen.getByAltText('SIMPLIFY')).toBeInTheDocument();

    authState.loading = false;
    rerender(
      <MemoryRouter initialEntries={['/']}>
        <Routes>
          <Route path="/" element={<Layout />}>
            <Route index element={<div data-testid="page-outlet">Home</div>} />
          </Route>
        </Routes>
      </MemoryRouter>
    );
    expect(screen.getByTestId('page-outlet')).toHaveTextContent('Home');
  });

  it('opens hover flyout submenus when desktop sidebar is collapsed (including Bills + New Bill)', () => {
    localStorage.setItem('simplify_sidebar_collapsed', 'true');
    const { container } = renderLayout('/');
    const aside = container.querySelector('aside')!;

    // Hover collapsed Money icon -> has small corner submenu indicator and opens flyout flush outside 72px sidebar
    const collapsedMoneyBtn = aside.querySelector('button[aria-label="Money"]')!;
    expect(collapsedMoneyBtn.querySelector('[data-submenu-arrow="true"]')).toBeInTheDocument();
    fireEvent.mouseEnter(collapsedMoneyBtn);
    const moneyFlyout = screen.getByRole('menu', { name: 'Money submenu' });
    expect(parseFloat(moneyFlyout.style.left)).toBeGreaterThanOrEqual(72);
    ['Dues', 'Receipts (IN)', 'Payments (OUT)', 'Cash & Bank', 'Expenses', 'Loans'].forEach((label) => {
      expect(moneyFlyout).toHaveTextContent(label);
    });

    // Hover collapsed Bills icon -> opens Bills + '+' quick New Bill action
    const collapsedBillsBtn = aside.querySelector('button[aria-label="Bills"]')!;
    fireEvent.mouseEnter(collapsedBillsBtn);
    const billsFlyout = screen.getByRole('menu', { name: 'Bills submenu' });
    expect(billsFlyout).toHaveTextContent('Bills');
    expect(billsFlyout.querySelector('button[aria-label="New Bill"]')).toBeInTheDocument();

    // Hover collapsed Reports icon -> opens 11 report tabs
    const collapsedReportsBtn = aside.querySelector('button[aria-label="Reports"]')!;
    fireEvent.mouseEnter(collapsedReportsBtn);
    const reportsFlyout = screen.getByRole('menu', { name: 'Reports submenu' });
    expect(reportsFlyout).toHaveTextContent('P&L');
    expect(reportsFlyout).toHaveTextContent('Commission');
  });
});
