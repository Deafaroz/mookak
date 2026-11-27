// supabase.js — satu klien untuk seluruh halaman.
//
// Pustaka Supabase dimuat saat benar-benar dipakai (dynamic import), supaya
// halaman tetap tampil walaupun sedang offline atau kunci belum diisi.

import { SUPABASE_URL, SUPABASE_ANON_KEY, isConfigured } from './config.js';

let clientPromise = null;

export function getClient() {
  if (!isConfigured) return Promise.resolve(null);

  if (!clientPromise) {
    clientPromise = import('https://esm.sh/@supabase/supabase-js@2')
      .then(({ createClient }) =>
        createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
          auth: {
            persistSession: true,
            autoRefreshToken: true,
            detectSessionInUrl: true,
            flowType: 'pkce',
          },
        })
      )
      .catch((err) => {
        console.error('Gagal memuat pustaka Supabase:', err);
        return null;
      });
  }

  return clientPromise;
}
