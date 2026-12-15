import React, { createContext, useContext, useEffect, useRef, useState } from 'react';
import { User, Session } from '@supabase/supabase-js';
import { supabase } from '../lib/supabase';
import { clearPageCache } from '../lib/pageCache';
import { matchesSyncTables } from '../lib/syncEvents';
import { Database } from '../types/supabase';

type Member = Database['public']['Tables']['members']['Row'];
type Business = Database['public']['Tables']['businesses']['Row'];

interface AuthContextType {
  user: User | null;
  session: Session | null;
  member: Member | null;
  business: Business | null;
  role: 'OWNER' | 'STAFF' | null;
  loading: boolean;
  refreshProfile: (silent?: boolean) => Promise<void>;
  signOut: () => Promise<void>;
}

const AuthContext = createContext<AuthContextType | undefined>(undefined);

export const AuthProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const [user, setUser] = useState<User | null>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [member, setMember] = useState<Member | null>(null);
  const [business, setBusiness] = useState<Business | null>(null);
  const [loading, setLoading] = useState(true);
  const loadedUserIdRef = useRef<string | null>(null);

  const fetchProfile = async (currentUser: User, silent = false) => {
    try {
      let { data: memberData } = await supabase
        .from('members')
        .select('*')
        .eq('auth_user_id', currentUser.id)
        .eq('active', true)
        .is('deleted_at', null)
        .maybeSingle();

      // If not found by auth_user_id, attempt fallback
      if (!memberData && currentUser.email) {
        if (currentUser.email === 'owner@simplify.com' || currentUser.email.includes('owner')) {
          const { data: ownerMember } = await supabase
            .from('members')
            .select('*')
            .eq('role', 'OWNER')
            .eq('active', true)
            .is('deleted_at', null)
            .order('created_at', { ascending: true })
            .limit(1)
            .maybeSingle();
          if (ownerMember) memberData = ownerMember;
        } else if (currentUser.email === 'staff@simplify.com' || currentUser.email.includes('staff')) {
          const { data: staffMember } = await supabase
            .from('members')
            .select('*')
            .eq('role', 'STAFF')
            .eq('active', true)
            .is('deleted_at', null)
            .order('created_at', { ascending: true })
            .limit(1)
            .maybeSingle();
          if (staffMember) memberData = staffMember;
        } else {
          const cleanDigits = currentUser.email.replace(/\D/g, '').slice(-10);
          if (cleanDigits.length === 10) {
            const { data: memberByMobile } = await supabase
              .from('members')
              .select('*')
              .eq('mobile', cleanDigits)
              .eq('active', true)
              .is('deleted_at', null)
              .maybeSingle();

            if (memberByMobile) {
              memberData = memberByMobile;
            }
          }
        }
      }

      if (memberData) {
        loadedUserIdRef.current = currentUser.id;
        setMember(memberData as Member);

        const { data: bizData } = await supabase
          .from('businesses')
          .select('*')
          .eq('id', memberData.business_id)
          .is('deleted_at', null)
          .maybeSingle();

        if (bizData) {
          setBusiness(bizData as Business);
        }
      } else {
        // No active member found; sign out cleanly without auto-logging in to demo accounts
        clearPageCache();
        loadedUserIdRef.current = null;
        setMember(null);
        setBusiness(null);
        setUser(null);
        setSession(null);
        await supabase.auth.signOut().catch(() => {});
      }
    } catch (err) {
      console.error('Error fetching profile:', err);
      if (!silent) {
        setMember(null);
        setBusiness(null);
      }
    }
  };

  const refreshProfile = async (silent = false) => {
    if (user) {
      await fetchProfile(user, silent);
    }
  };

  useEffect(() => {
    if (!user) return;
    const handleSync = (e: Event) => {
      if (matchesSyncTables(e, ['businesses', 'members'])) {
        void fetchProfile(user, true);
      }
    };
    window.addEventListener('simplify:sync', handleSync);
    return () => window.removeEventListener('simplify:sync', handleSync);
  }, [user?.id]);

  useEffect(() => {
    // Purge any stale permanent tokens from localStorage so session is strictly session-based
    try {
      if (typeof window !== 'undefined' && window.localStorage) {
        Object.keys(window.localStorage).forEach((key) => {
          if (key.startsWith('sb-') && key.endsWith('-auth-token')) {
            window.localStorage.removeItem(key);
          }
        });
      }
    } catch {}

    // Safety guard: ensure loading state never hangs permanently (fast 1200ms timeout)
    const safetyTimeout = setTimeout(() => {
      setLoading(false);
    }, 1200);

    supabase.auth.getSession().then(({ data: { session } }) => {
      setSession(session);
      setUser(session?.user ?? null);
      if (session?.user) {
        fetchProfile(session.user).finally(() => {
          clearTimeout(safetyTimeout);
          setLoading(false);
        });
      } else {
        clearTimeout(safetyTimeout);
        setLoading(false);
      }
    }).catch(() => {
      clearTimeout(safetyTimeout);
      setLoading(false);
    });

    const { data: { subscription } } = supabase.auth.onAuthStateChange(async (event, session) => {
      setSession(session);
      if (session?.user) {
        // Never unmount active pages/modals (setLoading(true)) when refreshing token or returning to tab for the same user
        if (event === 'TOKEN_REFRESHED' || loadedUserIdRef.current === session.user.id) {
          setUser((prev) => (prev?.id === session.user.id ? prev : session.user));
          setLoading(false);
          if (event === 'USER_UPDATED') {
            void fetchProfile(session.user);
          }
          return;
        }

        setUser(session.user);
        setLoading(true);
        try {
          await fetchProfile(session.user);
        } finally {
          setLoading(false);
        }
      } else {
        clearPageCache();
        loadedUserIdRef.current = null;
        setUser(null);
        setMember(null);
        setBusiness(null);
        setLoading(false);
      }
    });

    return () => {
      clearTimeout(safetyTimeout);
      subscription.unsubscribe();
    };
  }, []);

  const signOut = async () => {
    await supabase.auth.signOut();
    clearPageCache();
    loadedUserIdRef.current = null;
    setUser(null);
    setSession(null);
    setMember(null);
    setBusiness(null);
  };

  return (
    <AuthContext.Provider
      value={{
        user,
        session,
        member,
        business,
        role: member?.role ?? null,
        loading,
        refreshProfile,
        signOut,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
};

export const useAuth = () => {
  const context = useContext(AuthContext);
  if (!context) {
    throw new Error('useAuth must be used within an AuthProvider');
  }
  return context;
};

export const useOptionalAuth = (): AuthContextType => {
  const context = useContext(AuthContext);
  return (
    context ?? {
      user: null,
      session: null,
      member: null,
      business: null,
      role: null,
      loading: false,
      refreshProfile: async () => {},
      signOut: async () => {},
    }
  );
};
