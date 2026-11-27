// config.js — satu-satunya tempat menyimpan alamat & kunci Supabase.
//
// Kunci "publishable" (dulu disebut "anon") memang dirancang untuk publik
// (dipakai di browser); yang melindungi data adalah RLS di database. Yang
// TIDAK boleh pernah ada di file ini: kunci service_role / secret. Kunci itu
// hanya dipakai di Edge Function.

export const APP_NAME = 'Absen';

// Alamat proyek Supabase (db-absen).
export const SUPABASE_URL = 'https://mrgkjfpqdcrfpzvygrzo.supabase.co';

// Kunci publik proyek (aman dipakai di browser, dilindungi RLS).
// Jangan pernah menaruh kunci "sb_secret_..." di file ini.
export const SUPABASE_ANON_KEY = 'sb_publishable_jhYCdCOvDkFxhdCALwAcNQ_yB3omnkJ';

// Kosongkan untuk memakai bawaan: <SUPABASE_URL>/functions/v1/activate-account
export const ACTIVATE_ENDPOINT = '';

// Kosongkan untuk memakai bawaan: <SUPABASE_URL>/functions/v1/register-company
export const REGISTER_ENDPOINT = '';

// Selama dua nilai di atas belum diisi, aplikasi berjalan dalam "mode tampilan":
// semua layar bisa dilihat, tetapi belum ada data yang dikirim ke server.
export const isConfigured = Boolean(SUPABASE_URL && SUPABASE_ANON_KEY);
