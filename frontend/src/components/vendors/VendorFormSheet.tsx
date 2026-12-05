import React, { useEffect, useRef, useState } from 'react';
import { UserCheck, User } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { Sheet } from '../ui/Sheet';
import { Input } from '../ui/Input';
import { Button } from '../ui/Button';
import { getErrorMessage, t } from '../../i18n';
import { normalizeIndianMobile } from '../../lib/phone';
import { DuplicateVendorModal, MatchingVendor } from './DuplicateVendorModal';

export interface VendorRecord {
  id: string;
  business_id?: string;
  type?: 'REGULAR' | 'WALK_IN';
  name: string;
  mobile: string | null;
  whatsapp?: string | null;
  email?: string | null;
  address?: string | null;
  city?: string | null;
  notes?: string | null;
  possible_duplicate?: boolean;
}

export interface VendorFormSheetProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  vendor?: VendorRecord | null;
  defaultType?: 'REGULAR' | 'WALK_IN';
  onSaved: (savedVendor: VendorRecord) => void;
  onUseExisting?: (existingVendor: MatchingVendor) => void;
}

export const VendorFormSheet: React.FC<VendorFormSheetProps> = ({
  open,
  onOpenChange,
  vendor,
  defaultType = 'REGULAR',
  onSaved,
  onUseExisting,
}) => {
  const [vendorType, setVendorType] = useState<'REGULAR' | 'WALK_IN'>(defaultType);
  const [name, setName] = useState('');
  const [mobile, setMobile] = useState('');
  const [whatsapp, setWhatsapp] = useState('');
  const [email, setEmail] = useState('');
  const [address, setAddress] = useState('');
  const [city, setCity] = useState('');
  const [notes, setNotes] = useState('');

  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [duplicateMatches, setDuplicateMatches] = useState<MatchingVendor[]>([]);
  const [isDuplicateModalOpen, setIsDuplicateModalOpen] = useState(false);
  const prevOpenRef = useRef(false);
  const lastVendorIdRef = useRef<string | null>(null);

  useEffect(() => {
    if (!open) {
      prevOpenRef.current = false;
      lastVendorIdRef.current = null;
      return;
    }
    const vId = vendor?.id || null;
    const isFreshOpen = !prevOpenRef.current || lastVendorIdRef.current !== vId;
    prevOpenRef.current = true;
    lastVendorIdRef.current = vId;
    if (!isFreshOpen) return;

    setFormError(null);
    setDuplicateMatches([]);
    setIsDuplicateModalOpen(false);
    if (vendor) {
      setVendorType(vendor.type === 'WALK_IN' ? 'WALK_IN' : 'REGULAR');
      setName(vendor.name || '');
      setMobile(vendor.mobile || '');
      setWhatsapp(vendor.whatsapp || '');
      setEmail(vendor.email || '');
      setAddress(vendor.address || '');
      setCity(vendor.city || '');
      setNotes(vendor.notes || '');
    } else {
      setVendorType(defaultType);
      setName('');
      setMobile('');
      setWhatsapp('');
      setEmail('');
      setAddress('');
      setCity('');
      setNotes('');
    }
  }, [open, vendor, defaultType]);

  const checkMobileDuplicate = async (normMobile: string): Promise<MatchingVendor[]> => {
    if (!normMobile) return [];
    const { data, error } = await supabase.rpc('check_vendor_mobile', {
      mobile: normMobile,
      exclude_vendor_id: vendor?.id || null,
    });
    if (error || !Array.isArray(data)) return [];
    return data as unknown as MatchingVendor[];
  };

  const handleMobileBlur = async () => {
    const norm = normalizeIndianMobile(mobile);
    if (norm && norm.length === 10) {
      if (!whatsapp.trim()) {
        setWhatsapp(norm);
      }
      const matches = await checkMobileDuplicate(norm);
      if (matches.length > 0) {
        setDuplicateMatches(matches);
        setIsDuplicateModalOpen(true);
      }
    }
  };

  const handleSave = async (forceDuplicate = false) => {
    setFormError(null);
    const trimmedName = name.trim();
    if (!trimmedName) {
      setFormError('Vendor name is required.');
      return;
    }

    const normMobile = normalizeIndianMobile(mobile);
    if (normMobile === null) {
      setFormError('Enter a valid 10-digit mobile number.');
      return;
    }

    let normWhatsapp: string | null = null;
    if (whatsapp.trim()) {
      const w = normalizeIndianMobile(whatsapp);
      if (w === null) {
        setFormError('Enter a valid 10-digit WhatsApp number.');
        return;
      }
      normWhatsapp = w || null;
    } else if (normMobile) {
      normWhatsapp = normMobile;
    }

    setSaving(true);
    try {
      let possibleDup = vendor?.possible_duplicate || false;
      if (!forceDuplicate && normMobile) {
        const matches = await checkMobileDuplicate(normMobile);
        if (matches.length > 0) {
          setDuplicateMatches(matches);
          setIsDuplicateModalOpen(true);
          setSaving(false);
          return;
        }
      } else if (forceDuplicate) {
        possibleDup = true;
      }

      const payload = {
        type: vendorType,
        name: trimmedName,
        mobile: normMobile || null,
        whatsapp: normWhatsapp,
        email: email.trim() || null,
        address: address.trim() || null,
        city: city.trim() || null,
        notes: notes.trim() || null,
        possible_duplicate: possibleDup,
      };

      if (vendor) {
        const { data, error } = await supabase
          .from('vendors')
          .update(payload)
          .eq('id', vendor.id)
          .select()
          .single();
        if (error) throw error;
        onSaved(data as VendorRecord);
      } else {
        const { data, error } = await supabase
          .from('vendors')
          .insert(payload)
          .select()
          .single();
        if (error) throw error;
        onSaved(data as VendorRecord);
      }

      onOpenChange(false);
    } catch (err: any) {
      setFormError(getErrorMessage(err.message || err.code));
    } finally {
      setSaving(false);
    }
  };

  return (
    <>
      <Sheet
        open={open}
        onOpenChange={onOpenChange}
        title={vendor ? t('vendors.edit_vendor') : t('vendors.add_vendor')}
        className="border-0 shadow-[0_8px_30px_rgba(0,0,0,0.1)]"
      >
        <form
          onSubmit={(e) => {
            e.preventDefault();
            handleSave(false);
          }}
          className="space-y-4"
        >
          {/* Vendor Type Selector (Regular vs Walk-in) */}
          <div>
            <label className="text-[12.5px] font-semibold text-slate-500 block mb-1.5">
              Vendor Type
            </label>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2 bg-[#F1F5F9] p-1.5 rounded-2xl border-0 shadow-2xs">
              <button
                type="button"
                onClick={() => setVendorType('REGULAR')}
                className={`py-2 px-3 rounded-xl text-xs sm:text-[13px] font-semibold transition-all cursor-pointer flex items-center justify-center gap-1.5 border-0 whitespace-nowrap ${
                  vendorType === 'REGULAR'
                    ? 'bg-white text-slate-900 shadow-xs'
                    : 'text-slate-500 hover:text-slate-900 hover:bg-white/50'
                }`}
              >
                <UserCheck className="w-4 h-4 text-[#0F766E] shrink-0" />
                <span>Regular Vendor</span>
              </button>
              <button
                type="button"
                onClick={() => setVendorType('WALK_IN')}
                className={`py-2 px-3 rounded-xl text-xs sm:text-[13px] font-semibold transition-all cursor-pointer flex items-center justify-center gap-1.5 border-0 whitespace-nowrap ${
                  vendorType === 'WALK_IN'
                    ? 'bg-white text-slate-900 shadow-xs'
                    : 'text-slate-500 hover:text-slate-900 hover:bg-white/50'
                }`}
              >
                <User className="w-4 h-4 text-amber-600 shrink-0" />
                <span>Walk-in Vendor</span>
              </button>
            </div>
          </div>

          <Input
            label={t('vendors.name')}
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="e.g. Kamal Vcard"
            disabled={saving}
            required
          />

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <Input
              label={t('vendors.mobile')}
              type="tel"
              inputMode="tel"
              value={mobile}
              onChange={(e) => setMobile(e.target.value)}
              onBlur={handleMobileBlur}
              placeholder="10-digit mobile"
              disabled={saving}
            />
            <Input
              label={t('vendors.whatsapp')}
              type="tel"
              inputMode="tel"
              value={whatsapp}
              onChange={(e) => setWhatsapp(e.target.value)}
              placeholder="Same as mobile if blank"
              disabled={saving}
            />
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <Input
              label={t('vendors.city')}
              value={city}
              onChange={(e) => setCity(e.target.value)}
              placeholder="e.g. Surat"
              disabled={saving}
            />
            <Input
              label={t('vendors.email')}
              type="email"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              placeholder="Optional email"
              disabled={saving}
            />
          </div>

          <Input
            label={t('vendors.address')}
            value={address}
            onChange={(e) => setAddress(e.target.value)}
            placeholder="Shop / office address"
            disabled={saving}
          />

          <Input
            label={t('vendors.notes')}
            value={notes}
            onChange={(e) => setNotes(e.target.value)}
            placeholder="Items supplied, payment terms, bank info..."
            disabled={saving}
          />

          {formError && <div className="text-xs text-rose-600 font-medium">{formError}</div>}

          <div className="pt-2">
            <Button
              type="submit"
              variant="primary"
              size="md"
              className="w-full h-11 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-sm font-semibold shadow-xs"
              loading={saving}
            >
              {vendor ? 'Update Vendor' : 'Save Vendor'}
            </Button>
          </div>
        </form>
      </Sheet>

      <DuplicateVendorModal
        open={isDuplicateModalOpen}
        onOpenChange={setIsDuplicateModalOpen}
        matches={duplicateMatches}
        onUseExisting={(match) => {
          onOpenChange(false);
          if (onUseExisting) {
            onUseExisting(match);
          } else {
            onSaved({
              id: match.id,
              name: match.name,
              mobile: match.mobile,
              whatsapp: match.whatsapp,
              type: match.type === 'WALK_IN' ? 'WALK_IN' : 'REGULAR',
              city: match.city,
            });
          }
        }}
        onCreateAnyway={() => {
          handleSave(true);
        }}
      />
    </>
  );
};
