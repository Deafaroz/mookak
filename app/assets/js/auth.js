// auth.js — semua urusan sesi: masuk, keluar, dan halaman tujuan per peran.

import {
  isConfigured, SUPABASE_URL, SUPABASE_ANON_KEY, ACTIVATE_ENDPOINT, REGISTER_ENDPOINT,
} from './config.js';
import { getClient } from './supabase.js';

// Halaman rekap & persetujuan belum dibuat. Sementara HR, admin perusahaan,
// dan supervisor diarahkan ke halaman yang sudah ada supaya tidak 404.
export const HOME_BY_ROLE = {
  employee: 'beranda.html',
  supervisor: 'beranda.html',
  hr_admin: 'admin/karyawan.html',
  company_admin: 'admin/karyawan.html',
};

/** Sesi aktif, atau null. */
export async function getSession() {
  const db = await getClient();
  if (!db) return null;
  const { data } = await db.auth.getSession();
  return data?.session ?? null;
}

/** Baris karyawan milik pengguna yang sedang login. */
export async function getEmployee(db, userId) {
  const { data, error } = await db
    .from('employees')
    .select('id, full_name, role, is_active, is_field_worker, company_id')
    .eq('user_id', userId)
    .maybeSingle();

  if (error) {
    console.error('Gagal membaca data karyawan:', error);
    return null;
  }
  return data ?? null;
}

/** Superadmin platform memakai halaman owner/*, bukan employees.role. */
async function isSuperadmin(db, userId) {
  const { data } = await db
    .from('platform_admins')
    .select('user_id')
    .eq('user_id', userId)
    .maybeSingle();
  return Boolean(data);
}

/**
 * Halaman tujuan untuk pengguna yang sedang login.
 * Mengembalikan { home } atau { error } bila akun tidak layak dipakai.
 */
export async function landingForSession(db, session) {
  const userId = session.user.id;

  if (await isSuperadmin(db, userId)) {
    return { home: 'owner/dasbor.html' };
  }

  const employee = await getEmployee(db, userId);
  if (!employee || !employee.is_active) {
    return { error: 'Akun ini tidak terhubung ke karyawan aktif. Hubungi admin.' };
  }

  return { home: HOME_BY_ROLE[employee.role] ?? 'beranda.html', employee };
}

/** Masuk dengan email + password. */
export async function signIn(email, password) {
  if (!isConfigured) return { ok: true, demo: true };

  const db = await getClient();
  if (!db) {
    return { ok: false, message: 'Tidak bisa menghubungi server. Periksa koneksi internet.' };
  }

  const { data, error } = await db.auth.signInWithPassword({ email, password });

  if (error) {
    const raw = (error.message || '').toLowerCase();
    let message = 'Gagal masuk. Coba lagi sebentar.';
    if (raw.includes('invalid login credentials')) message = 'Email atau password salah.';
    else if (raw.includes('email not confirmed')) message = 'Email belum dikonfirmasi. Hubungi admin.';
    else if (raw.includes('too many')) message = 'Terlalu banyak percobaan. Tunggu sebentar lalu coba lagi.';
    return { ok: false, message };
  }

  const landing = await landingForSession(db, data.session);
  if (landing.error) {
    await db.auth.signOut();
    return { ok: false, message: landing.error };
  }

  return { ok: true, home: landing.home };
}

/** Keluar dan kembali ke halaman masuk. */
export async function signOut(redirectTo = 'login.html') {
  const db = await getClient();
  if (db) await db.auth.signOut();
  location.replace(redirectTo);
}

/**
 * Penjaga halaman: dipanggil di awal halaman yang butuh login.
 * Mengembalikan sesi bila boleh lanjut; bila tidak, pengguna sudah dialihkan.
 */
export async function requireSession(basePath = '') {
  if (!isConfigured) return { demo: true, session: null };

  const db = await getClient();
  if (!db) {
    location.replace(`${basePath}login.html?pesan=offline`);
    return null;
  }

  const { data } = await db.auth.getSession();
  if (!data?.session) {
    location.replace(`${basePath}login.html`);
    return null;
  }

  const landing = await landingForSession(db, data.session);
  if (landing.error) {
    await db.auth.signOut();
    location.replace(`${basePath}login.html?pesan=nonaktif`);
    return null;
  }

  return { session: data.session, employee: landing.employee ?? null };
}

/** Kirim tautan pemulihan password. Pesannya selalu netral. */
export async function sendPasswordReset(email) {
  if (!isConfigured) return { ok: true, demo: true };

  const db = await getClient();
  if (!db) return { ok: false, message: 'Tidak bisa menghubungi server. Periksa koneksi internet.' };

  const redirectTo = new URL('atur-ulang-sandi.html', location.href).href;

  // Kesalahan "email tidak terdaftar" sengaja tidak dibedakan di layar.
  await db.auth.resetPasswordForEmail(email, { redirectTo });
  return { ok: true };
}

/** Simpan password baru (dipakai halaman atur-ulang-sandi). */
export async function updatePassword(password) {
  if (!isConfigured) return { ok: true, demo: true };

  const db = await getClient();
  if (!db) return { ok: false, message: 'Tidak bisa menghubungi server. Periksa koneksi internet.' };

  const { error } = await db.auth.updateUser({ password });
  if (error) {
    const raw = (error.message || '').toLowerCase();
    const message = raw.includes('should be different')
      ? 'Password baru harus berbeda dari password lama.'
      : raw.includes('weak password')
        ? 'Password terlalu lemah. Gunakan minimal 10 karakter.'
        : 'Gagal menyimpan password. Minta tautan baru lalu coba lagi.';
    return { ok: false, message };
  }
  return { ok: true };
}

/**
 * Pendaftaran perusahaan baru: data perusahaan + akun admin dikirim ke Edge
 * Function. Server yang membuat tenant, karyawan admin pertama, dan langganan
 * percobaan — bukan halaman ini.
 *
 * Balasan: { ok } | { ok:false, message }.
 */
export async function registerCompany({ company, admin, plan = 'standard', billingCycle = 'monthly' }) {
  if (!isConfigured) return { ok: true, demo: true };

  const endpoint =
    REGISTER_ENDPOINT || `${SUPABASE_URL.replace(/\/$/, '')}/functions/v1/register-company`;

  let res;
  try {
    res = await fetch(endpoint, {
      method: 'POST',
      // "apikey" wajib ada: gerbang Supabase menolak permintaan tanpa kunci ini.
      headers: {
        'Content-Type': 'application/json',
        ...(SUPABASE_ANON_KEY ? { apikey: SUPABASE_ANON_KEY } : {}),
      },
      body: JSON.stringify({ company, admin, plan, billing_cycle: billingCycle }),
    });
  } catch (err) {
    console.error('Gagal menghubungi register-company:', err);
    return { ok: false, message: 'Tidak bisa menghubungi server. Periksa koneksi internet.' };
  }

  let body = {};
  try {
    body = await res.json();
  } catch {
    body = {};
  }

  if (!res.ok) {
    const raw = (body.message || '').toLowerCase();
    let message = body.message;

    if (!message) {
      if (res.status === 409 || body.code === 45009) {
        message = 'Email atau nama perusahaan ini sudah terdaftar.';
      } else if (res.status === 400 || body.code === 22023) {
        message = 'Data yang dikirim belum lengkap atau tidak valid.';
      } else {
        message = 'Pendaftaran gagal dikirim. Coba lagi sebentar lagi.';
      }
    } else if (raw.includes('already') || raw.includes('sudah')) {
      message = 'Email atau nama perusahaan ini sudah terdaftar.';
    }

    return { ok: false, message };
  }

  // Perusahaan langsung aktif (masa percobaan). Sesi dari server dipakai
  // supaya admin tidak perlu mengetik email dan password sekali lagi.
  if (body.access_token && body.refresh_token) {
    const db = await getClient();
    if (db) {
      await db.auth.setSession({
        access_token: body.access_token,
        refresh_token: body.refresh_token,
      });
    }
  }

  return {
    ok: true,
    message: body.message || '',
    companyName: body.company_name || company.name,
    // Perusahaan baru belum punya cabang. Absen butuh titik cabang, jadi admin
    // diarahkan menyiapkan lokasi kantor dulu sebelum menambah karyawan.
    home: body.access_token ? 'admin/perusahaan.html' : 'login.html',
  };
}

/**
 * Aktivasi akun: kode + email + password dikirim ke Edge Function.
 * Edge Function yang membuat pengguna Auth dan menandai undangan terpakai.
 *
 * Balasan: { ok } | { ok:false, message, step } — step 1 berarti kode bermasalah.
 */
export async function activateAccount({ code, email, password }) {
  if (!isConfigured) return { ok: true, demo: true };

  const endpoint =
    ACTIVATE_ENDPOINT || `${SUPABASE_URL.replace(/\/$/, '')}/functions/v1/activate-account`;

  let res;
  try {
    res = await fetch(endpoint, {
      method: 'POST',
      // "apikey" wajib ada: gerbang Supabase menolak permintaan tanpa kunci ini,
      // walaupun fungsi ini sendiri tidak mengharuskan pengguna login.
      headers: {
        'Content-Type': 'application/json',
        ...(SUPABASE_ANON_KEY ? { apikey: SUPABASE_ANON_KEY } : {}),
      },
      body: JSON.stringify({ code, email, password }),
    });
  } catch (err) {
    console.error('Gagal menghubungi activate-account:', err);
    return { ok: false, message: 'Tidak bisa menghubungi server. Periksa koneksi internet.' };
  }

  let body = {};
  try {
    body = await res.json();
  } catch {
    body = {};
  }

  if (!res.ok) {
    const status = body.code ?? res.status;
    if (status === 45006 || status === 45009) {
      return {
        ok: false,
        step: 1,
        message: body.message || 'Kode tidak cocok, kedaluwarsa, atau sudah terpakai.',
      };
    }
    return {
      ok: false,
      step: 2,
      message: body.message || 'Aktivasi gagal. Coba lagi atau hubungi admin.',
    };
  }

  // Sesi dari server (bila dikirim) langsung dipakai supaya tidak login ulang.
  if (body.access_token && body.refresh_token) {
    const db = await getClient();
    if (db) {
      await db.auth.setSession({
        access_token: body.access_token,
        refresh_token: body.refresh_token,
      });
    }
  }

  // employee_id dipakai langkah 3 untuk mendaftarkan sidik jari.
  return { ok: true, employeeId: body.employee_id ?? null };
}
