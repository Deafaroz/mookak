// api.js — pembungkus pemanggilan database.
//
// Penulisan data lewat RPC SECURITY DEFINER; halaman tidak menulis tabel
// langsung. Pembacaan daftar memakai tabel + RLS (yang menyaring baris).
// Kode error dari database diterjemahkan di sini.

import { getClient } from './supabase.js';

const ERROR_TEXT = {
  45002: 'Lokasi kamu di luar area kantor.',
  45003: 'Akurasi GPS terlalu rendah. Coba di tempat terbuka.',
  45004: 'Sidik jari belum terdaftar di HP ini.',
  45005: 'Absensi sebelumnya belum lengkap.',
  45006: 'Data tidak ditemukan.',
  45007: 'Saldo cuti tidak cukup.',
  45008: 'Atasan langsung belum ditentukan. Hubungi admin.',
  45009: 'Status tidak sesuai atau data sudah ada.',
  45010: 'Aturan lembur belum diatur perusahaan.',
  45011: 'Langganan perusahaan tidak aktif.',
  42501: 'Kamu tidak punya akses untuk tindakan ini.',
  22023: 'Data yang dikirim tidak valid.',
};

export const errorText = (code, fallback) => ERROR_TEXT[code] ?? fallback ?? 'Terjadi kesalahan.';

/** Memanggil RPC dan mengubah error menjadi { ok, data } / { ok:false, message }. */
export async function rpc(name, params = {}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db.rpc(name, params);
  if (error) {
    console.error(`RPC ${name} gagal:`, error);
    return { ok: false, code: error.code, message: errorText(error.code, error.message) };
  }
  return { ok: true, data };
}

/* --------------------------------------------------------------------------
   Karyawan
   -------------------------------------------------------------------------- */

/** Daftar karyawan perusahaan sendiri. RLS yang menentukan siapa boleh lihat. */
export async function listEmployees() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('employees')
    .select('id, full_name, email, phone, position, role, is_active, employment_status, user_id, branch_id')
    .order('full_name', { ascending: true });

  if (error) {
    console.error('Gagal membaca daftar karyawan:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Menambah karyawan (belum punya akun login). */
export async function createEmployee({ fullName, email, phone, position, role, branchId }) {
  return rpc('rpc_create_employee', {
    p_employee: {
      full_name: fullName,
      email,
      phone,
      position,
      role,
      branch_id: branchId || null,
    },
  });
}

/* --------------------------------------------------------------------------
   Cabang (lokasi kantor)
   -------------------------------------------------------------------------- */

/** Data perusahaan sendiri (nama, status langganan). */
export async function getCompany() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('companies')
    .select('id, name, status, timezone')
    .limit(1)
    .maybeSingle();

  if (error) {
    console.error('Gagal membaca data perusahaan:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? null };
}

/** Semua cabang perusahaan. RLS menyaring milik perusahaan sendiri. */
export async function listBranches() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('branches')
    .select('id, name, code, address, latitude, longitude, geofence_radius_m, timezone, is_head_office, is_active, created_at')
    .order('is_head_office', { ascending: false })
    .order('name', { ascending: true });

  if (error) {
    console.error('Gagal membaca daftar cabang:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menyimpan cabang (baru atau perubahan).
 * Tanpa id = cabang baru; dengan id = mengubah cabang itu.
 */
export async function saveBranch({
  id = null, name, address = '', latitude = null, longitude = null,
  radius = 100, timezone = 'Asia/Jakarta', isHeadOffice = false, isActive = true,
}) {
  return rpc('rpc_save_branch', {
    p_branch: {
      id,
      name,
      address,
      latitude,
      longitude,
      geofence_radius_m: radius,
      timezone,
      is_head_office: isHeadOffice,
      is_active: isActive,
    },
  });
}

/* --------------------------------------------------------------------------
   Kode aktivasi 6 angka
   -------------------------------------------------------------------------- */

/** Kode aktivasi untuk seorang karyawan. Kode asli hanya muncul sekali. */
export async function createInvite(employeeId) {
  return rpc('rpc_create_invite', { p_employee_id: employeeId });
}

/** Membatalkan kode aktivasi yang salah kirim. */
export async function revokeInvite(inviteId) {
  return rpc('rpc_revoke_invite', { p_invite_id: inviteId });
}

/** Kode aktivasi yang masih berlaku (belum dipakai, belum dibatalkan). */
export async function listActiveInvites() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('employee_invites')
    .select('id, employee_id, expires_at, created_at')
    .is('used_at', null)
    .is('revoked_at', null);

  if (error) {
    console.error('Gagal membaca kode aktivasi:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}
