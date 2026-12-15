import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { ToastProvider } from '../../components/ui/Toast';
import { SettingsPage } from '../SettingsPage';

const { rpcMock, fromMock, refreshProfileMock, authState } = vi.hoisted(() => ({
  rpcMock: vi.fn(),
  fromMock: vi.fn(),
  refreshProfileMock: vi.fn().mockResolvedValue(undefined),
  authState: {
    business: {
      id: 'biz-1',
      name: 'Simplify Shop',
      owner_name: 'Faizan',
      mobile: '9876543210',
      email: 'owner@simplify.local',
      address: 'Main Road',
      upi_id: 'shop@upi',
      default_bank_account_id: null as string | null,
      invoice_prefix: 'INV-',
      numbering_mode: 'CONTINUOUS',
      default_terms_days: 0,
      default_notes: '',
      footer_text: '',
      thermal_width: 80,
      receipt_header: '',
      receipt_footer: '',
      job_management_enabled: true,
      yellow_days: 5,
      red_days: 3,
    },
    member: { id: 'mem-1', role: 'OWNER', name: 'Faizan' },
    role: 'OWNER' as const,
    refreshProfile: undefined as any,
  },
}));

authState.refreshProfile = refreshProfileMock;

vi.mock('../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
    from: fromMock,
  },
}));

vi.mock('../../context/AuthContext', () => ({
  useAuth: () => authState,
  useOptionalAuth: () => authState,
}));

vi.mock('../../context/PwaContext', () => ({
  usePwa: () => ({
    isInstalled: false,
    installStatus: 'AVAILABLE',
    promptInstall: vi.fn(),
    openInstallModal: vi.fn(),
  }),
}));

vi.mock('../../hooks/useRealtimeSync', () => ({
  useOnSync: vi.fn(),
}));

vi.mock('../../components/settings/WhatsAppTemplatesModal', () => ({
  WhatsAppTemplatesModal: () => null,
}));
vi.mock('../../components/privacy/PrivacyPinModal', () => ({
  PrivacyPinModal: () => null,
}));
vi.mock('../../components/settings/TeamMembersSection', () => ({
  TeamMembersSection: () => null,
}));
vi.mock('../../components/settings/ChangePasswordCard', () => ({
  ChangePasswordCard: () => null,
}));

describe('SettingsPage Default Bank Account', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    authState.business.default_bank_account_id = null;
    rpcMock.mockResolvedValue({ data: {}, error: null });
  });

  const mockBanks = (banks: any[]) => {
    fromMock.mockImplementation((table: string) => {
      if (table === 'bank_accounts') {
        return {
          select: vi.fn().mockReturnValue({
            eq: vi.fn().mockReturnValue({
              is: vi.fn().mockReturnValue({
                order: vi.fn().mockResolvedValue({ data: banks, error: null }),
              }),
            }),
          }),
        };
      }
      if (table === 'members') {
        return {
          update: vi.fn().mockReturnValue({
            eq: vi.fn().mockResolvedValue({ error: null }),
          }),
        };
      }
      return { select: vi.fn() };
    });
  };

  it('auto-locks single active bank as default and shows auto-default hint', async () => {
    mockBanks([
      { id: 'bank-1', bank_name: 'HDFC Bank', account_name: 'Primary', active: true },
    ]);

    render(
      <MemoryRouter>
        <ToastProvider>
          <SettingsPage />
        </ToastProvider>
      </MemoryRouter>
    );

    expect(
      await screen.findByText(/Only 1 bank account added — automatically selected as default/i)
    ).toBeInTheDocument();
  });

  it('allows Owner to select and save a Default Bank when multiple banks exist', async () => {
    authState.business.default_bank_account_id = 'bank-2';
    mockBanks([
      { id: 'bank-1', bank_name: 'HDFC Bank', account_name: 'Current', active: true },
      { id: 'bank-2', bank_name: 'State Bank of India', account_name: 'Main', active: true },
    ]);

    render(
      <MemoryRouter>
        <ToastProvider>
          <SettingsPage />
        </ToastProvider>
      </MemoryRouter>
    );

    expect(
      await screen.findByText(/Pre-selected automatically whenever you record UPI/i)
    ).toBeInTheDocument();
    expect(screen.getByText('Default Bank for Online Transactions')).toBeInTheDocument();
    expect(screen.getAllByText('State Bank of India - Main').length).toBeGreaterThan(0);

    fireEvent.click(screen.getByRole('button', { name: /Save All Settings/i }));

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith(
        'update_business',
        expect.objectContaining({
          payload: expect.objectContaining({
            default_bank_account_id: 'bank-2',
          }),
        })
      );
    });
    expect(refreshProfileMock).toHaveBeenCalled();
  });
});
