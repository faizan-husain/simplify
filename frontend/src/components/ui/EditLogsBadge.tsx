import React, { useEffect, useState } from 'react';
import { clsx } from 'clsx';
import { Clock, History, User } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { getErrorMessage } from '../../i18n';
import { Dialog } from './Dialog';
import { useToast } from './Toast';

export type AuditEntityType = 'INVOICE' | 'VENDOR_BILL' | 'VENDOR_PAYMENT' | 'RECEIPT';

export interface EditLogEntry {
  id: string;
  entity_type: AuditEntityType;
  entity_id: string;
  editor_member_id: string | null;
  editor_name: string;
  edited_at: string;
  summary: string;
  changes?: Record<string, any>;
}

export function formatEditDateTime(iso: string | Date): string {
  try {
    const dt = typeof iso === 'string' ? new Date(iso) : iso;
    if (Number.isNaN(dt.getTime())) return String(iso);
    return new Intl.DateTimeFormat('en-IN', {
      day: '2-digit',
      month: 'short',
      year: 'numeric',
      hour: 'numeric',
      minute: '2-digit',
      hour12: true,
    }).format(dt);
  } catch {
    return String(iso);
  }
}

export interface EditHistoryModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  entityType: AuditEntityType;
  entityId: string | null;
  recordLabel?: string;
}

export const EditHistoryModal: React.FC<EditHistoryModalProps> = ({
  open,
  onOpenChange,
  entityType,
  entityId,
  recordLabel,
}) => {
  const { showToast } = useToast();
  const [logs, setLogs] = useState<EditLogEntry[]>([]);
  const [loading, setLoading] = useState(false);

  useEffect(() => {
    if (!open || !entityId) return;
    let active = true;
    const loadLogs = async () => {
      setLoading(true);
      try {
        const { data, error } = await supabase.rpc('get_record_edit_logs', {
          p_entity_type: entityType,
          p_entity_id: entityId,
        });
        if (!active) return;
        if (error) {
          showToast(getErrorMessage(error.message || error.code), 'error');
          setLogs([]);
        } else {
          setLogs(Array.isArray(data) ? (data as unknown as EditLogEntry[]) : []);
        }
      } catch (err: any) {
        if (!active) return;
        showToast(getErrorMessage(err?.message || ''), 'error');
        setLogs([]);
      } finally {
        if (active) setLoading(false);
      }
    };
    void loadLogs();
    return () => {
      active = false;
    };
  }, [open, entityType, entityId, showToast]);

  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      title="Edit History"
      description={recordLabel || 'Chronological change log'}
      className="sm:max-w-[420px]"
    >
      <div className="space-y-2.5 max-h-[60dvh] overflow-y-auto pr-0.5">
        {loading ? (
          <div className="py-8 text-center text-xs text-slate-500">Loading edit logs...</div>
        ) : logs.length === 0 ? (
          <div className="py-6 text-center text-xs text-slate-600 bg-[#EEF0F3] border-0 rounded-xl">
            No detailed edit entries recorded yet.
          </div>
        ) : (
          logs.map((log, idx) => {
            const editNo = logs.length - idx;
            return (
              <div
                key={log.id}
                className="p-3 rounded-xl bg-[#EEF0F3] border-0 space-y-1.5 text-xs"
              >
                <div className="flex items-center justify-between gap-2">
                  <div className="flex items-center gap-1.5 min-w-0">
                    <span className="inline-flex items-center justify-center px-1.5 py-0.5 rounded-md bg-white text-[10px] font-bold text-[#0F766E] border-0 shadow-2xs shrink-0 tabular-nums">
                      #{editNo}
                    </span>
                    <span className="inline-flex items-center gap-1 font-semibold text-slate-900 truncate">
                      <User className="w-3 h-3 text-slate-500 shrink-0" />
                      <span className="truncate">{log.editor_name || 'User'}</span>
                    </span>
                  </div>
                  <span className="inline-flex items-center gap-1 text-[11px] text-slate-500 whitespace-nowrap shrink-0 tabular-nums">
                    <Clock className="w-3 h-3 text-slate-400 shrink-0" />
                    {formatEditDateTime(log.edited_at)}
                  </span>
                </div>
                <p className="text-[11.5px] text-slate-600 leading-relaxed pl-0.5 break-words">
                  {log.summary}
                </p>
              </div>
            );
          })
        )}
      </div>
    </Dialog>
  );
};

export interface EditedIndicatorButtonProps {
  editCount?: number | null;
  entityType: AuditEntityType;
  entityId: string;
  recordLabel?: string;
  className?: string;
  /** Optional external handler instead of self-managed modal (prevents nested modal flicker inside cards) */
  onOpenLogs?: () => void;
}

export const EditedIndicatorButton: React.FC<EditedIndicatorButtonProps> = ({
  editCount,
  entityType,
  entityId,
  recordLabel,
  className,
  onOpenLogs,
}) => {
  const [open, setOpen] = useState(false);

  if (!editCount || Number(editCount) <= 0) return null;

  return (
    <>
      <button
        type="button"
        onClick={(e) => {
          e.stopPropagation();
          if (onOpenLogs) {
            onOpenLogs();
          } else {
            setOpen(true);
          }
        }}
        title="View edit history"
        className={clsx(
          'inline-flex items-center gap-0.5 text-[11px] font-medium text-slate-400 hover:text-[#0F766E] underline decoration-dotted underline-offset-2 transition-colors cursor-pointer shrink-0',
          className
        )}
      >
        <History className="w-2.5 h-2.5 shrink-0" />
        <span>Edited</span>
      </button>

      {!onOpenLogs && open && (
        <EditHistoryModal
          open={open}
          onOpenChange={setOpen}
          entityType={entityType}
          entityId={entityId}
          recordLabel={recordLabel}
        />
      )}
    </>
  );
};
