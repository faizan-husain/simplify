import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { ToastProvider } from '../../ui/Toast';
import { JobsPage } from '../../../pages/JobsPage';
import { CompactJobCard } from '../CompactJobCard';

const { navigateMock, rpcMock, fromMock, authState } = vi.hoisted(() => ({
  navigateMock: vi.fn(),
  rpcMock: vi.fn(),
  fromMock: vi.fn(),
  authState: {
    business: { id: 'biz-1', name: 'Simplify Shop', job_management_enabled: true },
    member: { id: 'mem-1', role: 'OWNER', name: 'Owner' },
    role: 'OWNER' as 'OWNER' | 'STAFF',
    refreshProfile: vi.fn(),
  },
}));

vi.mock('react-router-dom', async () => {
  const actual = await vi.importActual<typeof import('react-router-dom')>('react-router-dom');
  return {
    ...actual,
    useNavigate: () => navigateMock,
  };
});

vi.mock('../../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
    from: fromMock,
  },
}));

vi.mock('../../../context/AuthContext', () => ({
  useAuth: () => authState,
}));

vi.mock('../../../hooks/useRealtimeSync', () => ({
  useOnSync: vi.fn(),
}));

vi.mock('../JobDetailModal', () => ({
  JobDetailModal: ({ open, jobId }: { open: boolean; jobId: string | null }) =>
    open ? <div data-testid="job-detail-modal">Job {jobId}</div> : null,
}));

describe('Job Card One-Click Bill Edit', () => {
  const sampleJob = {
    id: 'job-1',
    invoice_id: 'inv-42',
    invoice_number: 'INV-0042',
    job_type_name: 'Passport Seva',
    party_name: 'Rohan Sharma',
    party_mobile: '9876543210',
    applicant_name: 'Rohan Sharma',
    created_by_name: 'Owner',
    quantity: 2,
    amount: 1500,
    invoice_total: 1500,
    invoice_paid_amount: 1000,
    invoice_due_amount: 500,
    status: 'IN_PROGRESS',
    days_left: 2,
    deadline_bucket: 'RED',
    total_steps: 3,
    ticked_steps: 1,
    next_step_name: 'Verification',
    assigned_staff_name: 'Amit',
  };

  beforeEach(() => {
    vi.clearAllMocks();
    authState.role = 'OWNER';
    authState.member = { id: 'mem-1', role: 'OWNER', name: 'Owner' };

    const chain: any = {
      select: vi.fn().mockReturnThis(),
      eq: vi.fn().mockReturnThis(),
      is: vi.fn().mockReturnThis(),
      order: vi.fn().mockResolvedValue({ data: [], error: null }),
    };
    fromMock.mockImplementation(() => chain);

    rpcMock.mockImplementation((fn: string) => {
      if (fn === 'list_jobs') {
        return Promise.resolve({
          data: {
            jobs: [sampleJob],
            tab_counts: { current: 1, completed: 0, due: 0, yellow: 0, red: 1 },
          },
          error: null,
        });
      }
      return Promise.resolve({ data: null, error: null });
    });
  });

  it('renders Edit Bill icon on JobsPage job card for Owner and navigates in one click without opening JobDetailModal', async () => {
    render(
      <MemoryRouter>
        <ToastProvider>
          <JobsPage />
        </ToastProvider>
      </MemoryRouter>
    );

    const editBtn = await screen.findByRole('button', { name: 'Edit Bill INV-0042' });
    expect(editBtn).toBeInTheDocument();

    fireEvent.click(editBtn);

    expect(navigateMock).toHaveBeenCalledTimes(1);
    expect(navigateMock).toHaveBeenCalledWith('/bills/inv-42/edit');
    expect(screen.queryByTestId('job-detail-modal')).not.toBeInTheDocument();
  });

  it('hides Edit Bill icon on JobsPage job card for STAFF role', async () => {
    authState.role = 'STAFF';
    authState.member = { id: 'mem-staff', role: 'STAFF', name: 'Staff' };

    render(
      <MemoryRouter>
        <ToastProvider>
          <JobsPage />
        </ToastProvider>
      </MemoryRouter>
    );

    expect((await screen.findAllByText('Rohan Sharma')).length).toBeGreaterThan(0);
    expect(screen.queryByRole('button', { name: /Edit Bill/i })).not.toBeInTheDocument();
  });

  it('supports one-click Edit Bill action on CompactJobCard without firing card onClick', () => {
    const onCardClick = vi.fn();
    const onEditBill = vi.fn();

    render(
      <CompactJobCard
        job={sampleJob}
        rankIndex={0}
        onClick={onCardClick}
        onEditBill={onEditBill}
      />
    );

    const editBtn = screen.getByRole('button', { name: 'Edit Bill INV-0042' });
    fireEvent.click(editBtn);

    expect(onEditBill).toHaveBeenCalledTimes(1);
    expect(onCardClick).not.toHaveBeenCalled();
  });

  it('displays Qty and compact Paid / Due breakdown below Total amount on both JobsPage and CompactJobCard', async () => {
    render(
      <MemoryRouter>
        <ToastProvider>
          <JobsPage />
        </ToastProvider>
      </MemoryRouter>
    );

    expect(await screen.findByText('Qty: 2')).toBeInTheDocument();
    expect(screen.getByText('Paid ₹1,000')).toBeInTheDocument();
    expect(screen.getByText('Due ₹500')).toBeInTheDocument();

    render(
      <CompactJobCard
        job={{ ...sampleJob, quantity: 3, invoice_paid_amount: 0, invoice_due_amount: 1500 }}
        rankIndex={0}
        onClick={vi.fn()}
      />
    );

    expect(screen.getByText('Qty: 3')).toBeInTheDocument();
    expect(screen.getByText('Paid ₹0')).toBeInTheDocument();
    expect(screen.getByText('Due ₹1,500')).toBeInTheDocument();
  });
});
