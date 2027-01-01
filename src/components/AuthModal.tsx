import React, { useState } from 'react';
import { X, Mail, Smartphone, Loader2, LogIn, UserPlus, ShieldCheck, ArrowRight } from 'lucide-react';
import { useAuth } from '../context/AuthContext';
import { useStore } from '../context/StoreContext';

type EmailMode = 'signin' | 'signup';
type PhoneStep = 'phone' | 'otp';

export const AuthModal: React.FC = () => {
  const { lang } = useStore();
  const {
    isAuthModalOpen,
    setIsAuthModalOpen,
    signInWithPassword,
    signUpWithEmail,
    sendPhoneOtp,
    verifyPhoneOtp,
  } = useAuth();

  const [tab, setTab] = useState<'email' | 'phone'>('email');
  const [emailMode, setEmailMode] = useState<EmailMode>('signin');
  const [phoneStep, setPhoneStep] = useState<PhoneStep>('phone');

  const [fullName, setFullName] = useState('');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [phone, setPhone] = useState('+20');
  const [otpCode, setOtpCode] = useState('');

  const [isLoading, setIsLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  if (!isAuthModalOpen) return null;

  const close = () => {
    setIsAuthModalOpen(false);
    setError(null);
    setNotice(null);
  };

  const handleEmailSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setNotice(null);
    setIsLoading(true);
    try {
      if (emailMode === 'signin') {
        const err = await signInWithPassword(email.trim(), password);
        if (err) setError(err);
        else close();
      } else {
        const { error: err, needsConfirmation } = await signUpWithEmail(
          email.trim(),
          password,
          fullName.trim()
        );
        if (err) {
          setError(err);
        } else if (needsConfirmation) {
          setNotice(
            lang === 'ar'
              ? 'تم إنشاء الحساب! تحقق من بريدك الإلكتروني لتفعيل الحساب.'
              : 'Account created! Check your email to confirm your account.'
          );
        } else {
          close();
        }
      }
    } finally {
      setIsLoading(false);
    }
  };

  const handleSendOtp = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setNotice(null);
    setIsLoading(true);
    try {
      const err = await sendPhoneOtp(phone.trim());
      if (err) setError(err);
      else {
        setPhoneStep('otp');
        setNotice(
          lang === 'ar'
            ? 'تم إرسال رمز التحقق إلى هاتفك.'
            : 'Verification code sent to your phone.'
        );
      }
    } finally {
      setIsLoading(false);
    }
  };

  const handleVerifyOtp = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setIsLoading(true);
    try {
      const err = await verifyPhoneOtp(phone.trim(), otpCode.trim());
      if (err) setError(err);
      else close();
    } finally {
      setIsLoading(false);
    }
  };

  const inputCls =
    'w-full bg-slate-900 border border-slate-700 rounded-xl px-3.5 py-2.5 text-sm text-white placeholder-slate-500 focus:outline-none focus:border-cyan-500 transition-colors';
  const labelCls = 'block text-xs font-semibold text-slate-300 mb-1.5';

  return (
    <div className="fixed inset-0 z-[90] flex items-center justify-center p-4">
      <div className="absolute inset-0 bg-slate-950/80 backdrop-blur-sm" onClick={close} />

      <div className="relative w-full max-w-md bg-slate-900 border border-slate-800 rounded-3xl shadow-2xl overflow-hidden">
        {/* Header */}
        <div className="flex items-center justify-between px-6 py-4 border-b border-slate-800">
          <div className="flex items-center gap-2.5">
            <div className="w-8 h-8 rounded-lg bg-gradient-to-tr from-cyan-400 to-blue-600 flex items-center justify-center text-slate-950 font-black text-sm">
              Z
            </div>
            <div>
              <h3 className="text-sm font-bold text-white">
                {lang === 'ar' ? 'حسابك في ZOOS' : 'Your ZOOS Account'}
              </h3>
              <p className="text-[10px] text-slate-400 flex items-center gap-1">
                <ShieldCheck className="w-3 h-3 text-emerald-400" />
                {lang === 'ar' ? 'دخول آمن ومشفر' : 'Secure sign-in'}
              </p>
            </div>
          </div>
          <button
            onClick={close}
            className="p-1.5 text-slate-400 hover:text-white hover:bg-slate-800 rounded-lg transition-colors"
            aria-label="Close"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Method tabs */}
        <div className="flex gap-1 p-1.5 mx-6 mt-4 bg-slate-950 border border-slate-800 rounded-xl">
          <button
            type="button"
            onClick={() => { setTab('email'); setError(null); setNotice(null); }}
            className={`flex-1 flex items-center justify-center gap-1.5 py-2 rounded-lg text-xs font-bold transition-colors ${
              tab === 'email'
                ? 'bg-cyan-500 text-slate-950'
                : 'text-slate-400 hover:text-white'
            }`}
          >
            <Mail className="w-3.5 h-3.5" />
            {lang === 'ar' ? 'البريد الإلكتروني' : 'Email'}
          </button>
          <button
            type="button"
            onClick={() => { setTab('phone'); setError(null); setNotice(null); setPhoneStep('phone'); }}
            className={`flex-1 flex items-center justify-center gap-1.5 py-2 rounded-lg text-xs font-bold transition-colors ${
              tab === 'phone'
                ? 'bg-cyan-500 text-slate-950'
                : 'text-slate-400 hover:text-white'
            }`}
          >
            <Smartphone className="w-3.5 h-3.5" />
            {lang === 'ar' ? 'رقم الهاتف (OTP)' : 'Phone OTP'}
          </button>
        </div>

        <div className="p-6 space-y-4">
          {error && (
            <div className="p-3 rounded-xl bg-rose-500/10 border border-rose-500/30 text-rose-400 text-xs font-medium">
              {error}
            </div>
          )}
          {notice && (
            <div className="p-3 rounded-xl bg-emerald-500/10 border border-emerald-500/30 text-emerald-400 text-xs font-medium">
              {notice}
            </div>
          )}

          {tab === 'email' ? (
            <form onSubmit={handleEmailSubmit} className="space-y-4">
              {/* Sign in / Sign up toggle */}
              <div className="flex gap-1 p-1 bg-slate-950 border border-slate-800 rounded-xl">
                <button
                  type="button"
                  onClick={() => { setEmailMode('signin'); setError(null); }}
                  className={`flex-1 py-1.5 rounded-lg text-[11px] font-bold transition-colors flex items-center justify-center gap-1 ${
                    emailMode === 'signin' ? 'bg-slate-800 text-white' : 'text-slate-400'
                  }`}
                >
                  <LogIn className="w-3 h-3" />
                  {lang === 'ar' ? 'تسجيل الدخول' : 'Sign In'}
                </button>
                <button
                  type="button"
                  onClick={() => { setEmailMode('signup'); setError(null); }}
                  className={`flex-1 py-1.5 rounded-lg text-[11px] font-bold transition-colors flex items-center justify-center gap-1 ${
                    emailMode === 'signup' ? 'bg-slate-800 text-white' : 'text-slate-400'
                  }`}
                >
                  <UserPlus className="w-3 h-3" />
                  {lang === 'ar' ? 'حساب جديد' : 'Create Account'}
                </button>
              </div>

              {emailMode === 'signup' && (
                <div>
                  <label className={labelCls}>{lang === 'ar' ? 'الاسم الكامل' : 'Full name'}</label>
                  <input
                    type="text"
                    required
                    value={fullName}
                    onChange={(e) => setFullName(e.target.value)}
                    placeholder={lang === 'ar' ? 'مثال: أحمد محمد' : 'e.g. Ahmed Mohamed'}
                    className={inputCls}
                  />
                </div>
              )}

              <div>
                <label className={labelCls}>{lang === 'ar' ? 'البريد الإلكتروني' : 'Email'}</label>
                <input
                  type="email"
                  required
                  dir="ltr"
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  placeholder="you@example.com"
                  className={inputCls}
                />
              </div>

              <div>
                <label className={labelCls}>{lang === 'ar' ? 'كلمة المرور' : 'Password'}</label>
                <input
                  type="password"
                  required
                  minLength={6}
                  dir="ltr"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  placeholder="••••••••"
                  className={inputCls}
                />
              </div>

              <button
                type="submit"
                disabled={isLoading}
                className="w-full py-3 rounded-xl font-bold text-sm bg-gradient-to-r from-cyan-500 to-blue-600 hover:from-cyan-400 hover:to-blue-500 text-slate-950 transition-all flex items-center justify-center gap-2 disabled:opacity-60"
              >
                {isLoading ? (
                  <Loader2 className="w-4 h-4 animate-spin" />
                ) : emailMode === 'signin' ? (
                  <LogIn className="w-4 h-4" />
                ) : (
                  <UserPlus className="w-4 h-4" />
                )}
                {emailMode === 'signin'
                  ? lang === 'ar' ? 'تسجيل الدخول' : 'Sign In'
                  : lang === 'ar' ? 'إنشاء الحساب' : 'Create Account'}
              </button>
            </form>
          ) : phoneStep === 'phone' ? (
            <form onSubmit={handleSendOtp} className="space-y-4">
              <div>
                <label className={labelCls}>{lang === 'ar' ? 'رقم الهاتف' : 'Phone number'}</label>
                <input
                  type="tel"
                  required
                  dir="ltr"
                  value={phone}
                  onChange={(e) => setPhone(e.target.value)}
                  placeholder="+201001234567"
                  className={inputCls}
                />
                <p className="text-[10px] text-slate-500 mt-1.5">
                  {lang === 'ar'
                    ? 'أدخل الرقم بالصيغة الدولية (+20...)'
                    : 'Enter in international format (+20...)'}
                </p>
              </div>
              <button
                type="submit"
                disabled={isLoading}
                className="w-full py-3 rounded-xl font-bold text-sm bg-gradient-to-r from-cyan-500 to-blue-600 hover:from-cyan-400 hover:to-blue-500 text-slate-950 transition-all flex items-center justify-center gap-2 disabled:opacity-60"
              >
                {isLoading ? <Loader2 className="w-4 h-4 animate-spin" /> : <ArrowRight className="w-4 h-4" />}
                {lang === 'ar' ? 'إرسال رمز التحقق' : 'Send verification code'}
              </button>
            </form>
          ) : (
            <form onSubmit={handleVerifyOtp} className="space-y-4">
              <div>
                <label className={labelCls}>{lang === 'ar' ? 'رمز التحقق (OTP)' : 'Verification code'}</label>
                <input
                  type="text"
                  required
                  inputMode="numeric"
                  dir="ltr"
                  maxLength={8}
                  value={otpCode}
                  onChange={(e) => setOtpCode(e.target.value.replace(/\D/g, ''))}
                  placeholder="123456"
                  className={`${inputCls} text-center text-lg tracking-[0.5em] font-bold`}
                />
              </div>
              <button
                type="submit"
                disabled={isLoading || otpCode.length < 4}
                className="w-full py-3 rounded-xl font-bold text-sm bg-gradient-to-r from-cyan-500 to-blue-600 hover:from-cyan-400 hover:to-blue-500 text-slate-950 transition-all flex items-center justify-center gap-2 disabled:opacity-60"
              >
                {isLoading ? <Loader2 className="w-4 h-4 animate-spin" /> : <ShieldCheck className="w-4 h-4" />}
                {lang === 'ar' ? 'تأكيد وتسجيل الدخول' : 'Verify & Sign In'}
              </button>
              <button
                type="button"
                onClick={() => { setPhoneStep('phone'); setOtpCode(''); setError(null); setNotice(null); }}
                className="w-full text-xs text-slate-400 hover:text-white transition-colors"
              >
                {lang === 'ar' ? '← تغيير رقم الهاتف' : '← Change phone number'}
              </button>
            </form>
          )}
        </div>
      </div>
    </div>
  );
};
