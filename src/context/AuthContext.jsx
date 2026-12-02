import React, { createContext, useContext, useState } from 'react';
import mascot1 from '../assets/mascot_1.png';

// Sign-in for the channel-partner workspace, against the accounts in the database (app_users, see
// database/postgres/007_app_users.sql). The browser sends email + password to POST /api/db/rpc/app_login;
// the database checks the salted hash and answers {ok, name, email, role} — it never returns the hash.
//   - no default signed-in user: protected pages need a session created by login() (QA C-04);
//   - one generic error for a wrong email or password (QA C-03);
//   - a session lasts 12 hours and carries the role; 5 wrong attempts lock this form for 60 seconds,
//     and the database locks the account for 15 minutes after 5 wrong passwords;
//   - sign-out ends the session; each account's look (avatar, agency, display name) is kept in this browser.
// Still browser-held: the session is not a server cookie, so the data API itself is not yet tied to it
// (docs/qa-fixes.md, C-01 / H-02).

const AuthContext = createContext(null);

export const useAuth = () => useContext(AuthContext);

const PROFILES_KEY = 'pucho_user_profiles';   // { [email]: { name, agency, avatar, phone } }
const SESSION_KEY = 'pucho_session';
const LOCK_KEY = 'pucho_login_lock';
const LOGIN_URL = '/api/db/rpc/app_login';
const CHANGE_PASSWORD_URL = '/api/db/rpc/app_change_password';
const LIST_USERS_URL = '/api/db/rpc/app_list_users';
const LOGOUT_URL = '/api/db/rpc/app_logout';
const SESSION_MS = 12 * 60 * 60 * 1000;
const MAX_FAILS = 5;
const LOCK_MS = 60 * 1000;
export const LOGIN_ERROR = 'Email or password is incorrect.';

// The login page's "Use Demo Credentials" button (kept by the owner's decision, 19 Nov 2026) signs in as
// the admin seed account. Test-level password: change it in the database before real use.
export const DEMO_LOGIN = { email: 'admin@pucho.ai', password: 'admin123' };

const DEFAULT_LOOK = { agency: 'Pucho Code Suite', avatar: mascot1 };

const read = (key) => {
  try { const v = localStorage.getItem(key); return v ? JSON.parse(v) : null; } catch { return null; }
};
const write = (key, value) => {
  try { if (value == null) localStorage.removeItem(key); else localStorage.setItem(key, JSON.stringify(value)); } catch { /* private mode */ }
};

// A session from before database sign-in (no role or no database token) is not accepted: everyone signs in once more.
function readSession() {
  const s = read(SESSION_KEY);
  if (!s || !s.expiresAt || !s.role || !s.token || Date.now() > s.expiresAt) { write(SESSION_KEY, null); return null; }
  return s;
}

async function callRpc(url, body) {
  let res;
  try {
    res = await fetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify(body)
    });
  } catch {
    return { status: 0, data: null };
  }
  let data = null;
  try { data = await res.json(); } catch { /* not JSON */ }
  return { status: res.status, data };
}

export function AuthProvider({ children }) {
  const [profiles, setProfiles] = useState(() => read(PROFILES_KEY) || {});
  const [session, setSession] = useState(readSession);

  // Signed in only with a live session — never a default user (QA C-04). The role comes from the database.
  const user = session && Date.now() < session.expiresAt
    ? { ...DEFAULT_LOOK, name: session.name, ...(profiles[session.email] || {}), email: session.email, role: session.role }
    : null;

  const login = async (email, password) => {
    const lock = read(LOCK_KEY) || { fails: 0, until: 0 };
    if (lock.until && Date.now() < lock.until) {
      const secs = Math.ceil((lock.until - Date.now()) / 1000);
      return { success: false, message: `Too many attempts. Try again in ${secs} seconds.` };
    }

    const inputEmail = (email || '').trim().toLowerCase();
    const inputPass = password || '';
    if (!inputEmail || !inputPass) return { success: false, message: 'Enter your email and password.' };

    const { status, data } = await callRpc(LOGIN_URL, { email: inputEmail, password: inputPass });

    if (status === 429) return { success: false, message: 'Too many sign-in attempts. Wait a minute and try again.' };
    if (status === 404) return { success: false, message: 'Sign-in is not set up on the server yet (app_login is missing in the database).' };
    if (status !== 200 || !data) return { success: false, message: 'Sign-in is not available right now. Try again in a minute.' };

    if (!data.ok) {
      const fails = (lock.fails || 0) + 1;
      write(LOCK_KEY, fails >= MAX_FAILS ? { fails: 0, until: Date.now() + LOCK_MS } : { fails, until: 0 });
      if (data.locked) {
        const mins = Math.max(1, Math.ceil((data.retry_after_seconds || 900) / 60));
        return { success: false, message: `This account is locked after too many wrong passwords. Try again in ${mins} minute${mins === 1 ? '' : 's'}.` };
      }
      return { success: false, message: LOGIN_ERROR };   // generic: never echo a secret (QA C-03)
    }

    write(LOCK_KEY, null);
    const next = {
      email: data.email,
      name: data.name || data.email,
      role: data.role,
      token: data.token,   // the database session (app_sessions keeps only its hash)
      startedAt: Date.now(),
      expiresAt: Date.now() + SESSION_MS
    };
    write(SESSION_KEY, next);
    setSession(next);
    return { success: true };
  };

  // Changes the signed-in account's password in the database
  const changePassword = async (currentPass, newPass) => {
    if (!session) return { success: false, message: 'Sign in again to change your password.' };
    if (!newPass || newPass.length < 6) {
      return { success: false, message: 'New password must be at least 6 characters long.' };
    }
    const { status, data } = await callRpc(CHANGE_PASSWORD_URL, {
      email: session.email,
      current_password: currentPass || '',
      new_password: newPass
    });
    if (status === 429) return { success: false, message: 'Too many attempts. Wait a minute and try again.' };
    if (status !== 200 || !data) return { success: false, message: 'Password change is not available right now. Try again in a minute.' };
    return data.ok ? { success: true } : { success: false, message: data.reason || 'Password update failed.' };
  };

  // Display details only (name, agency, avatar, phone), per account, in this browser. The sign-in email and
  // the role live in the database and are not changed here.
  const updateProfile = (profileData) => {
    if (!session) return;
    const { email: _email, role: _role, ...look } = profileData || {};
    setProfiles((prev) => {
      const updated = { ...prev, [session.email]: { ...(prev[session.email] || {}), ...look } };
      write(PROFILES_KEY, updated);
      return updated;
    });
  };

  // The accounts in the database (name, email, role, status, last sign-in) for Settings → Team & roles.
  // Needs the live database session; never returns a password hash.
  const listUsers = async () => {
    if (!session?.token) return { success: false, message: 'Sign in again to see the team.' };
    const { status, data } = await callRpc(LIST_USERS_URL, { token: session.token });
    if (status !== 200 || !data) return { success: false, message: 'The team list is not available right now.' };
    if (!data.ok) return { success: false, expired: true, message: 'Your session has ended. Sign in again to see the team.' };
    return { success: true, users: Array.isArray(data.users) ? data.users : [] };
  };

  const logout = () => {
    if (session?.token) callRpc(LOGOUT_URL, { token: session.token });   // end it in the database too
    write(SESSION_KEY, null);
    setSession(null);
    try { sessionStorage.clear(); } catch { /* ignore */ }
  };

  return (
    <AuthContext.Provider value={{ user, login, logout, updateProfile, changePassword, listUsers }}>
      {children}
    </AuthContext.Provider>
  );
}
