import React, { createContext, useContext, useState, useCallback } from 'react';
import { API } from '../config.js';
import { resetSessionEnded } from '../lib/sessionEnd.js';
import { clearProfileCache } from '../lib/profileCache.js';
import { clearPendingPurchase } from '../lib/pendingPurchase.js';
import { clearPendingInvite, clearPendingExplore } from '../lib/pendingInvite.js';
import { clearOnSignOut } from '../lib/noteStore.js';

const AuthContext = createContext(null);

function getStoredUser() {
  try {
    const s = JSON.parse(sessionStorage.getItem('user') || 'null');
    if (s) return s;
    const l = JSON.parse(localStorage.getItem('fs_user') || 'null');
    if (l) { sessionStorage.setItem('user', JSON.stringify(l)); return l; }
  } catch {}
  return null;
}

export function AuthProvider({ children }) {
  const [user, setUser] = useState(() => getStoredUser());

  const signIn = useCallback((userData) => {
    sessionStorage.setItem('user', JSON.stringify(userData));
    localStorage.setItem('fs_user', JSON.stringify(userData));
    resetSessionEnded();
    setUser(userData);
  }, []);

  const signOut = useCallback(() => {
    // End the server-side session too — the cookie is httponly, so this is
    // the only way to actually invalidate it (clearing local state alone
    // would leave the session live and reusable).
    fetch(`${API}/logout`, { method: 'POST', credentials: 'include' }).catch(() => {});
    clearOnSignOut(getStoredUser()?.user_id);
    sessionStorage.removeItem('user');
    localStorage.removeItem('fs_user');
    localStorage.removeItem('last_page');
    clearPendingInvite();
    clearPendingExplore();
    resetSessionEnded();
    clearProfileCache();
    clearPendingPurchase();
    setUser(null);
  }, []);

  const updateUser = useCallback((patch) => {
    setUser(prev => {
      const updated = { ...prev, ...patch };
      sessionStorage.setItem('user', JSON.stringify(updated));
      localStorage.setItem('fs_user', JSON.stringify(updated));
      return updated;
    });
  }, []);

  return (
    <AuthContext.Provider value={{ user, signIn, signOut, updateUser }}>
      {children}
    </AuthContext.Provider>
  );
}

export function useAuth() {
  return useContext(AuthContext);
}
