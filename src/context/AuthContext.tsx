import React, { createContext, useCallback, useContext, useEffect, useState } from 'react';
import type { Session, User } from '@supabase/supabase-js';
import { supabase } from '../lib/supabase';

export interface AuthProfile {
  id: string;
  full_name: string | null;
  email: string | null;
  phone: string | null;
  locale: string | null;
}

interface AuthContextValue {
  user: User | null;
  session: Session | null;
  profile: AuthProfile | null;
  staffRoles: string[];
  isStaff: boolean;
  isOwnerOrAdmin: boolean;
  loading: boolean;
  isAuthModalOpen: boolean;
  setIsAuthModalOpen: (open: boolean) => void;
  signInWithPassword: (email: string, password: string) => Promise<string | null>;
  signUpWithEmail: (
    email: string,
    password: string,
    fullName: string
  ) => Promise<{ error: string | null; needsConfirmation: boolean }>;
  sendPhoneOtp: (phone: string) => Promise<string | null>;
  verifyPhoneOtp: (phone: string, token: string) => Promise<string | null>;
  signOut: () => Promise<void>;
  refreshAuthData: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | undefined>(undefined);

export const AuthProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const [user, setUser] = useState<User | null>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [profile, setProfile] = useState<AuthProfile | null>(null);
  const [staffRoles, setStaffRoles] = useState<string[]>([]);
  const [loading, setLoading] = useState(true);
  const [isAuthModalOpen, setIsAuthModalOpen] = useState(false);

  const loadUserData = useCallback(async (userId: string) => {
    if (!supabase) return;
    const [profileRes, rolesRes] = await Promise.all([
      supabase
        .from('profiles')
        .select('id, full_name, email, phone, locale')
        .eq('id', userId)
        .maybeSingle(),
      supabase.from('user_roles').select('role').eq('user_id', userId),
    ]);
    setProfile((profileRes.data as AuthProfile) ?? null);
    // Non-staff users get zero rows here — user_roles RLS only exposes rows to staff.
    setStaffRoles(((rolesRes.data as { role: string }[] | null) ?? []).map((r) => r.role));
  }, []);

  const refreshAuthData = useCallback(async () => {
    if (!supabase || !user) return;
    await loadUserData(user.id);
  }, [supabase, user, loadUserData]);

  useEffect(() => {
    if (!supabase) {
      setLoading(false);
      return;
    }

    supabase.auth.getSession().then(({ data }) => {
      setSession(data.session);
      setUser(data.session?.user ?? null);
      if (data.session?.user) {
        loadUserData(data.session.user.id).finally(() => setLoading(false));
      } else {
        setLoading(false);
      }
    });

    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((event, newSession) => {
      setSession(newSession);
      setUser(newSession?.user ?? null);
      if (newSession?.user) {
        loadUserData(newSession.user.id);
      } else {
        setProfile(null);
        setStaffRoles([]);
      }
      if (event === 'SIGNED_OUT') {
        setProfile(null);
        setStaffRoles([]);
      }
    });

    return () => subscription.unsubscribe();
  }, [loadUserData]);

  const signInWithPassword = useCallback(
    async (email: string, password: string): Promise<string | null> => {
      if (!supabase) return 'Supabase is not configured.';
      const { error } = await supabase.auth.signInWithPassword({ email, password });
      return error ? error.message : null;
    },
    []
  );

  const signUpWithEmail = useCallback(
    async (
      email: string,
      password: string,
      fullName: string
    ): Promise<{ error: string | null; needsConfirmation: boolean }> => {
      if (!supabase) return { error: 'Supabase is not configured.', needsConfirmation: false };
      const { data, error } = await supabase.auth.signUp({
        email,
        password,
        options: { data: { full_name: fullName } },
      });
      if (error) return { error: error.message, needsConfirmation: false };
      // If email confirmations are enabled, no session is returned until confirmed.
      return { error: null, needsConfirmation: !data.session };
    },
    []
  );

  const sendPhoneOtp = useCallback(async (phone: string): Promise<string | null> => {
    if (!supabase) return 'Supabase is not configured.';
    const { error } = await supabase.auth.signInWithOtp({ phone });
    return error ? error.message : null;
  }, []);

  const verifyPhoneOtp = useCallback(
    async (phone: string, token: string): Promise<string | null> => {
      if (!supabase) return 'Supabase is not configured.';
      const { error } = await supabase.auth.verifyOtp({ phone, token, type: 'sms' });
      return error ? error.message : null;
    },
    []
  );

  const signOut = useCallback(async () => {
    if (!supabase) return;
    await supabase.auth.signOut();
    setProfile(null);
    setStaffRoles([]);
  }, []);

  const isStaff = staffRoles.length > 0;
  const isOwnerOrAdmin = staffRoles.some((r) => r === 'owner' || r === 'admin');

  return (
    <AuthContext.Provider
      value={{
        user,
        session,
        profile,
        staffRoles,
        isStaff,
        isOwnerOrAdmin,
        loading,
        isAuthModalOpen,
        setIsAuthModalOpen,
        signInWithPassword,
        signUpWithEmail,
        sendPhoneOtp,
        verifyPhoneOtp,
        signOut,
        refreshAuthData,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
};

export const useAuth = (): AuthContextValue => {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error('useAuth must be used within AuthProvider');
  return ctx;
};
