import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { ToastProvider } from '../../ui/Toast';
import { RightShortcutBar } from '../RightShortcutBar';

const {
  navigateMock,
  openInstallModalMock,
  setShortcutsHelpOpenMock,
  authState,
} = vi.hoisted(() => ({
  navigateMock: vi.fn(),
  openInstallModalMock: vi.fn(),
  setShortcutsHelpOpenMock: vi.fn(),
  authState: {
    business: { id: 'biz-1', name: 'Simplify Shop' },
    member: { id: 'mem-1', role: 'OWNER', name: 'Owner' },
  },
}));

vi.mock('react-router-dom', async () => {
  const actual = await vi.importActual<typeof import('react-router-dom')>('react-router-dom');
  return {
    ...actual,
    useNavigate: () => navigateMock,
  };
});

vi.mock('../../../context/AuthContext', () => ({
  useAuth: () => authState,
}));

vi.mock('../../../context/PwaContext', () => ({
  usePwa: () => ({
    isInstalled: false,
    openInstallModal: openInstallModalMock,
  }),
}));

vi.mock('../../../context/KeyboardShortcutContext', () => ({
  useKeyboardShortcuts: () => ({
    isShortcutsHelpOpen: false,
    setShortcutsHelpOpen: setShortcutsHelpOpenMock,
  }),
}));

vi.mock('../../receipts/ReceivePaymentSheet', () => ({
  ReceivePaymentSheet: ({ open }: { open: boolean }) =>
    open ? <div data-testid="receive-payment-sheet" /> : null,
}));

vi.mock('../../receipts/ReceiptDetailModal', () => ({
  ReceiptDetailModal: () => null,
}));

vi.mock('../../payments/PayVendorSheet', () => ({
  PayVendorSheet: ({ open }: { open: boolean }) =>
    open ? <div data-testid="pay-vendor-sheet" /> : null,
}));

describe('RightShortcutBar', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    localStorage.clear();
    authState.member = { id: 'mem-1', role: 'OWNER', name: 'Owner' };
  });

  const renderBar = (initialPath = '/') =>
    render(
      <MemoryRouter initialEntries={[initialPath]}>
        <ToastProvider>
          <RightShortcutBar />
        </ToastProvider>
      </MemoryRouter>
    );

  it('renders all 7 icon-only shortcuts with no visible text and Recently Deleted in red', () => {
    renderBar('/');

    const bar = screen.getByLabelText('Quick shortcuts bar');
    expect(bar).toHaveAttribute('data-collapsed', 'false');

    const labels = [
      'New Bill',
      'Refresh',
      'Receive Payment',
      'Pay Vendor',
      'Install Simplify App',
      'Keyboard Shortcuts',
      'Recently Deleted',
    ];

    labels.forEach((label) => {
      const btn = screen.getByRole('button', { name: label });
      expect(btn).toBeInTheDocument();
      // Icons-only requirement: no visible text inside any button
      expect(btn.textContent?.trim()).toBe('');
    });

    const deletedBtn = screen.getByRole('button', { name: 'Recently Deleted' });
    expect(deletedBtn.className).toContain('text-rose-600');
  });

  it('wires New Bill, Refresh, Receive Payment, Pay Vendor, Install App, Keyboard Shortcuts & Recently Deleted actions', async () => {
    const syncSpy = vi.fn();
    window.addEventListener('simplify:sync', syncSpy);

    renderBar('/');

    fireEvent.click(screen.getByRole('button', { name: 'New Bill' }));
    expect(navigateMock).toHaveBeenCalledWith('/bills/new');

    fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
    expect(syncSpy).toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Receive Payment' }));
    expect(await screen.findByTestId('receive-payment-sheet')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Pay Vendor' }));
    expect(await screen.findByTestId('pay-vendor-sheet')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Install Simplify App' }));
    expect(openInstallModalMock).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Keyboard Shortcuts' }));
    expect(setShortcutsHelpOpenMock).toHaveBeenCalledWith(true);

    fireEvent.click(screen.getByRole('button', { name: 'Recently Deleted' }));
    expect(navigateMock).toHaveBeenCalledWith('/recently-deleted');

    window.removeEventListener('simplify:sync', syncSpy);
  });

  it('collapses completely inside and re-opens cleanly via bottom icon', () => {
    renderBar('/');

    const bar = screen.getByLabelText('Quick shortcuts bar');
    expect(bar.className).toContain('w-[56px]');

    // Click bottom collapse icon
    fireEvent.click(screen.getByRole('button', { name: 'Hide shortcut bar' }));
    expect(bar).toHaveAttribute('data-collapsed', 'true');
    expect(bar.className).toContain('w-0');
    expect(localStorage.getItem('simplify_right_bar_collapsed')).toBe('true');

    // Bottom floating re-open icon appears
    const reopenBtn = screen.getByRole('button', { name: 'Show shortcut bar' });
    expect(reopenBtn).toBeInTheDocument();
    fireEvent.click(reopenBtn);

    expect(bar).toHaveAttribute('data-collapsed', 'false');
    expect(bar.className).toContain('w-[56px]');
    expect(localStorage.getItem('simplify_right_bar_collapsed')).toBe('false');
  });

  it('hides Pay Vendor and Recently Deleted for STAFF role', () => {
    authState.member = { id: 'mem-staff', role: 'STAFF', name: 'Staff' };
    renderBar('/');

    expect(screen.getByRole('button', { name: 'New Bill' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Receive Payment' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Pay Vendor' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Recently Deleted' })).not.toBeInTheDocument();
  });
});
