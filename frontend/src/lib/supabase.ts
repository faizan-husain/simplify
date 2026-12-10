import { createClient } from '@supabase/supabase-js';

function resolveSupabaseUrl(): string {
  const configured = import.meta.env.VITE_SUPABASE_URL || 'http://127.0.0.1:54321';
  if (typeof window === 'undefined') return configured;
  try {
    const parsed = new URL(configured);
    const isLocalTarget = parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost';
    const currentHost = window.location.hostname;
    const isCurrentLocal = currentHost === '127.0.0.1' || currentHost === 'localhost';
    if (isLocalTarget && currentHost && !isCurrentLocal) {
      parsed.hostname = currentHost;
      return parsed.toString().replace(/\/$/, '');
    }
  } catch {
    // Fallback to configured URL
  }
  return configured;
}

export const supabaseUrl = resolveSupabaseUrl();
const supabaseAnonKey = import.meta.env.VITE_SUPABASE_ANON_KEY || 'anon_key_placeholder';

// Session-based storage: Session is cleared as soon as the browser tab/window is closed.
// This enforces mandatory login upon reopening the browser while allowing page reloads (F5).
const safeSessionStorage = typeof window !== 'undefined' && window.sessionStorage ? window.sessionStorage : undefined;

export const supabase = createClient(supabaseUrl, supabaseAnonKey, {
  auth: {
    storage: safeSessionStorage,
    persistSession: true,
    autoRefreshToken: true,
    detectSessionInUrl: false,
  },
});

