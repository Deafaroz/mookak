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
  45012: 'Akun ini tidak ikut absensi. Hubungi admin perusahaan bila perlu.',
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
    .select('id, full_name, email, phone, position, role, is_active, is_attendee, employment_status, user_id, branch_id, department_id, supervisor_id, default_shift_id, schedule_type')
    .order('full_name', { ascending: true });

  if (error) {
    console.error('Gagal membaca daftar karyawan:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menambah karyawan (belum punya akun login), lengkap dengan jam kerjanya.
 * Divisi diisi nama bebas; atasan langsung diisi otomatis oleh database dari
 * supervisor divisi tersebut, jadi tidak perlu dipilih di layar.
 */
export async function createEmployee({
  fullName, email, phone, position, role, branchId, shiftId, departmentName,
}) {
  return rpc('rpc_create_employee', {
    p_employee: {
      full_name: fullName,
      email,
      phone,
      position,
      role,
      branch_id: branchId || null,
      shift_id: shiftId || null,
      department_name: departmentName || null,
    },
  });
}

/** Daftar divisi perusahaan sendiri (untuk pilihan di formulir karyawan). */
export async function listDepartments() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('departments')
    .select('id, name, head_employee_id, is_active')
    .eq('is_active', true)
    .order('name', { ascending: true });

  if (error) {
    console.error('Gagal membaca daftar divisi:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/* --------------------------------------------------------------------------
   Jam kerja (template reguler & shift)
   -------------------------------------------------------------------------- */

/** Semua template jam kerja perusahaan. RLS menyaring milik perusahaan sendiri. */
export async function listShifts() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('shifts')
    .select('id, name, code, start_time, end_time, break_minutes, late_tolerance_minutes, work_days, is_default, is_active, branch_id')
    .order('is_default', { ascending: false })
    .order('start_time', { ascending: true });

  if (error) {
    console.error('Gagal membaca jam kerja:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menyimpan template jam kerja (baru atau perubahan).
 * Tanpa id = template baru; dengan id = mengubah template itu.
 */
export async function saveShift({
  id = null, name, code = '', startTime, endTime,
  breakMinutes = 60, lateToleranceMinutes = 10, workDays = [1, 2, 3, 4, 5],
  branchId = null, isDefault = false, isActive = true,
}) {
  return rpc('rpc_save_shift', {
    p_shift: {
      id,
      name,
      code,
      start_time: startTime,
      end_time: endTime,
      break_minutes: breakMinutes,
      late_tolerance_minutes: lateToleranceMinutes,
      work_days: workDays,
      branch_id: branchId || null,
      is_default: isDefault,
      is_active: isActive,
    },
  });
}

/**
 * Menyalakan/mematikan status ikut absen (sekaligus seat berbayar).
 * Hanya admin perusahaan; HR tidak boleh mengubahnya.
 */
export async function setEmployeeAttendee(employeeId, isAttendee) {
  return rpc('rpc_set_employee_attendee', {
    p_employee_id: employeeId,
    p_is_attendee: Boolean(isAttendee),
  });
}

/** Menetapkan jam kerja seorang karyawan (HR, admin, atau supervisor). */
export async function setEmployeeShift(employeeId, shiftId) {
  return rpc('rpc_set_employee_shift', {
    p_employee_id: employeeId,
    p_shift_id: shiftId,
  });
}

/** Menyiapkan kembali template bawaan (Reguler + Shift Pagi/Siang/Malam). */
export async function seedShiftTemplates() {
  return rpc('rpc_seed_shift_templates');
}

/* --------------------------------------------------------------------------
   Jadwal shift per tanggal (penugasan)
   -------------------------------------------------------------------------- */

/**
 * Penugasan shift pada rentang tanggal (biasanya satu minggu).
 * RLS menyaring perusahaan sendiri; karyawan melihat jadwalnya.
 */
export async function listShiftAssignments(fromDate, toDate) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('shift_assignments')
    .select('id, employee_id, work_date, shift_id, is_day_off, note')
    .gte('work_date', fromDate)
    .lte('work_date', toDate);

  if (error) {
    console.error('Gagal membaca jadwal shift:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menyimpan jadwal satu karyawan pada satu tanggal.
 * reset = true menghapus pengecualian dan kembali ke jam kerja tetap.
 */
export async function saveShiftAssignment({
  employeeId, workDate, shiftId = null, isDayOff = false, reset = false, note = '',
}) {
  if (reset) return clearShiftAssignment(employeeId, workDate);

  return rpc('rpc_save_shift_assignment', {
    p_assignment: {
      employee_id: employeeId,
      work_date: workDate,
      shift_id: shiftId,
      is_day_off: isDayOff,
      note,
    },
  });
}

/** Menghapus jadwal khusus satu tanggal (karyawan kembali ke jam kerja tetap). */
export async function clearShiftAssignment(employeeId, workDate) {
  return rpc('rpc_clear_shift_assignment', {
    p_employee_id: employeeId,
    p_work_date: workDate,
  });
}

/* --------------------------------------------------------------------------
   Hari libur perusahaan
   -------------------------------------------------------------------------- */

/** Daftar hari libur perusahaan sendiri, terbaru di atas. */
export async function listHolidays() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('holidays')
    .select('id, holiday_date, name, is_joint_leave, reduces_annual_leave')
    .order('holiday_date', { ascending: false });

  if (error) {
    console.error('Gagal membaca hari libur:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menyimpan hari libur (baru atau perubahan).
 * Tanpa id = hari libur baru; dengan id = mengubah baris itu.
 */
export async function saveHoliday({
  id = null, companyId, date, name,
  isJointLeave = false, reducesAnnualLeave = false,
}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const row = {
    holiday_date: date,
    name: name.trim(),
    is_joint_leave: Boolean(isJointLeave),
    reduces_annual_leave: Boolean(reducesAnnualLeave),
  };

  const { data, error } = id
    ? await db.from('holidays').update(row).eq('id', id).select('id')
    : await db.from('holidays').insert({ ...row, company_id: companyId }).select('id');

  if (error) {
    console.error('Gagal menyimpan hari libur:', error);
    // 23505 = tanggal itu sudah dipakai baris lain di perusahaan ini.
    const message = error.code === '23505'
      ? 'Tanggal itu sudah tercatat sebagai hari libur. Pilih tanggal lain atau ubah baris yang sudah ada.'
      : errorText(error.code, error.message);
    return { ok: false, message };
  }

  return { ok: true, data: data?.[0] ?? null };
}

/** Menghapus hari libur. Hanya HR dan admin perusahaan. */
export async function deleteHoliday(id) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { error } = await db.from('holidays').delete().eq('id', id);
  if (error) {
    console.error('Gagal menghapus hari libur:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true };
}

/* --------------------------------------------------------------------------
   Gaji karyawan (riwayat kompensasi)
   -------------------------------------------------------------------------- */

/**
 * Riwayat gaji seluruh karyawan. RLS: HR/admin melihat semua, karyawan
 * hanya barisnya sendiri.
 */
export async function listCompensations() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('employee_compensations')
    .select('id, employee_id, base_salary, fixed_allowance, monthly_wage, currency, effective_from, effective_to, note')
    .order('effective_from', { ascending: false });

  if (error) {
    console.error('Gagal membaca data gaji:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Tanggal sehari sebelum tanggal ISO (dipakai menutup masa gaji lama). */
const dayBefore = (isoDate) => {
  const d = new Date(`${isoDate}T00:00:00`);
  if (Number.isNaN(d.getTime())) return null;
  d.setDate(d.getDate() - 1);
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
};

/**
 * Menyimpan gaji baru untuk seorang karyawan.
 *
 * Gaji lama tidak diubah angkanya: masa berlakunya ditutup sehari sebelum
 * tanggal berlaku yang baru, sehingga slip gaji periode lama tetap akurat.
 */
export async function saveCompensation({
  companyId, employeeId, userId = null,
  baseSalary, fixedAllowance = 0, effectiveFrom, note = '',
}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('employee_compensations')
    .insert({
      company_id: companyId,
      employee_id: employeeId,
      base_salary: baseSalary,
      fixed_allowance: fixedAllowance,
      effective_from: effectiveFrom,
      note: note.trim() || null,
      created_by: userId,
    })
    .select('id, effective_from');

  if (error) {
    console.error('Gagal menyimpan gaji:', error);
    const message = error.code === '23505'
      ? 'Karyawan ini sudah punya gaji yang berlaku mulai tanggal tersebut. Pilih tanggal lain.'
      : errorText(error.code, error.message);
    return { ok: false, message };
  }

  // Menutup masa gaji sebelumnya bersifat pelengkap: kalau gagal, gaji terbaru
  // tetap dipakai karena payroll memilih effective_from terbesar.
  const closeDate = dayBefore(effectiveFrom);
  if (closeDate) {
    const { error: closeError } = await db
      .from('employee_compensations')
      .update({ effective_to: closeDate })
      .eq('employee_id', employeeId)
      .is('effective_to', null)
      .lt('effective_from', closeDate);

    if (closeError) console.warn('Gagal menutup masa gaji sebelumnya:', closeError);
  }

  return { ok: true, data: data?.[0] ?? null };
}

/* --------------------------------------------------------------------------
   Rate potongan kehadiran (attendance_policies)
   Beda tiap perusahaan: telat, pulang lebih awal, dan tidak masuk dipotong
   sesuai angka ini saat gaji satu periode dihitung.
   -------------------------------------------------------------------------- */

const POLICY_COLUMNS = 'id, name, effective_from, effective_to, late_grace_minutes, '
  + 'late_penalty_per_minute, late_penalty_cap_percent, early_leave_penalty_per_minute, '
  + 'absent_penalty_daily_multiplier, missing_punch_counts_as_absent';

/** Semua versi rate kehadiran perusahaan, yang terbaru lebih dulu. */
export async function listAttendancePolicies() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('attendance_policies')
    .select(POLICY_COLUMNS)
    .order('effective_from', { ascending: false });

  if (error) {
    console.error('Gagal membaca rate kehadiran:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Rate yang berlaku pada satu tanggal (versi terbaru yang sudah mulai). */
export function policyOn(rows, isoDate) {
  const day = String(isoDate ?? '').slice(0, 10);
  return (rows ?? [])
    .filter((row) => String(row.effective_from).slice(0, 10) <= day
      && (!row.effective_to || String(row.effective_to).slice(0, 10) >= day))
    .sort((a, b) => String(b.effective_from).localeCompare(String(a.effective_from)))[0] ?? null;
}

/**
 * Menyimpan rate kehadiran mulai tanggal tertentu. Satu tanggal hanya punya
 * satu versi, jadi menyimpan ulang di tanggal yang sama memperbarui angkanya.
 */
export async function saveAttendancePolicy({
  companyId, effectiveFrom,
  lateGraceMinutes = 10, latePenaltyPerMinute = 0, lateCapPercent = 100,
  earlyLeavePenaltyPerMinute = 0, absentDailyMultiplier = 1,
  missingPunchCountsAsAbsent = true,
}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('attendance_policies')
    .upsert({
      company_id: companyId,
      name: 'Kebijakan Default',
      effective_from: effectiveFrom,
      late_grace_minutes: lateGraceMinutes,
      late_penalty_per_minute: latePenaltyPerMinute,
      late_penalty_cap_percent: lateCapPercent,
      early_leave_penalty_per_minute: earlyLeavePenaltyPerMinute,
      absent_penalty_daily_multiplier: absentDailyMultiplier,
      missing_punch_counts_as_absent: missingPunchCountsAsAbsent,
    }, { onConflict: 'company_id,effective_from' })
    .select('id, effective_from');

  if (error) {
    console.error('Gagal menyimpan rate kehadiran:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }

  return { ok: true, data: data?.[0] ?? null };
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

/* --------------------------------------------------------------------------
   Absensi harian
   -------------------------------------------------------------------------- */

/** Titik cabang (lokasi kantor) untuk ditampilkan di layar absen. */
export async function getBranch(branchId) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('branches')
    .select('id, name, address, latitude, longitude, geofence_radius_m, timezone, is_active')
    .eq('id', branchId)
    .maybeSingle();

  if (error) {
    console.error('Gagal membaca data cabang:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? null };
}

/** Rekap absensi satu tanggal milik karyawan sendiri. */
export async function getAttendanceDay(employeeId, workDate) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('attendance_days')
    .select('id, work_date, day_status, scheduled_start, scheduled_end, first_check_in_at, last_check_out_at, late_minutes, early_leave_minutes, overtime_minutes, worked_minutes, is_closed')
    .eq('employee_id', employeeId)
    .eq('work_date', workDate)
    .maybeSingle();

  if (error) {
    console.error('Gagal membaca absensi hari ini:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? null };
}

/* --------------------------------------------------------------------------
   Koreksi absensi oleh HR
   -------------------------------------------------------------------------- */

/**
 * Rekap absensi pada rentang tanggal (satu tanggal bila from = to).
 * RLS: HR/admin melihat seluruh perusahaan, atasan melihat timnya.
 */
export async function listAttendanceDays(fromDate, toDate) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('attendance_days')
    .select('id, employee_id, work_date, day_status, first_check_in_at, last_check_out_at, late_minutes, early_leave_minutes, overtime_minutes, worked_minutes, is_closed')
    .gte('work_date', fromDate)
    .lte('work_date', toDate)
    .order('work_date', { ascending: false });

  if (error) {
    console.error('Gagal membaca rekap absensi:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Menyimpan koreksi absensi satu karyawan pada satu tanggal.
 *
 * Bila tanggal itu belum punya catatan sama sekali (karyawan lupa absen),
 * catatan baru dibuat. Jejak absen asli tidak diubah, dan setiap koreksi
 * tercatat di audit dengan catatan alasannya.
 */
export async function saveAttendanceDay({
  employeeId, workDate, dayStatus,
  lateMinutes = 0, earlyLeaveMinutes = 0, overtimeMinutes = 0, note = '',
}) {
  return rpc('rpc_record_attendance_day', {
    p_employee_id: employeeId,
    p_work_date: workDate,
    p_day_status: dayStatus,
    p_late_minutes: lateMinutes,
    p_early_leave_minutes: earlyLeaveMinutes,
    p_overtime_minutes: overtimeMinutes,
    p_note: note || null,
  });
}

/* --------------------------------------------------------------------------
   Cuti
   -------------------------------------------------------------------------- */

/** Jenis cuti yang aktif di perusahaan (Cuti Tahunan, Sakit, Izin, …). */
export async function listLeaveTypes() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('leave_types')
    .select('id, code, name, is_paid, deducts_balance, requires_document, max_days_per_request, is_active')
    .eq('is_active', true)
    .order('name', { ascending: true });

  if (error) {
    console.error('Gagal membaca jenis cuti:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Saldo cuti satu karyawan pada satu tahun (dibuat otomatis saat pengajuan). */
export async function listLeaveBalances(employeeId, year) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('leave_balances')
    .select('id, leave_type_id, balance_year, entitled_days, carried_over_days, used_days, pending_days, expired_days, adjustment_days, remaining_days')
    .eq('employee_id', employeeId)
    .eq('balance_year', year);

  if (error) {
    console.error('Gagal membaca saldo cuti:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Pengajuan cuti. Tanpa employeeId = semua yang boleh dilihat pengguna
 * (HR melihat seluruh perusahaan, atasan melihat timnya).
 * pendingOnly = hanya yang masih menunggu keputusan.
 */
export async function listLeaveRequests({ employeeId = null, pendingOnly = false } = {}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  let query = db
    .from('leave_requests')
    .select('id, employee_id, leave_type_id, approver_id, start_date, end_date, working_days, balance_year, reason, status, submitted_at, decided_at, decision_note')
    .order('start_date', { ascending: false });

  if (employeeId) query = query.eq('employee_id', employeeId);
  if (pendingOnly) query = query.eq('status', 'pending');

  const { data, error } = await query;

  if (error) {
    console.error('Gagal membaca pengajuan cuti:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Mengajukan cuti. Hari kerja dihitung server, bukan di layar. */
export async function submitLeave({ leaveTypeId, startDate, endDate, reason = '' }) {
  return rpc('rpc_submit_leave', {
    p_leave_type_id: leaveTypeId,
    p_start_date: startDate,
    p_end_date: endDate,
    p_reason: reason || null,
  });
}

/** Membatalkan pengajuan sendiri yang masih menunggu. */
export async function cancelLeave(requestId) {
  return rpc('rpc_cancel_leave', { p_request_id: requestId });
}

/** Atasan/HR memutuskan pengajuan cuti. */
export async function decideLeave({ requestId, approve, note = '' }) {
  return rpc('rpc_decide_leave', {
    p_request_id: requestId,
    p_approve: Boolean(approve),
    p_note: note || null,
  });
}

/* --------------------------------------------------------------------------
   Lembur
   -------------------------------------------------------------------------- */

/**
 * Pengajuan lembur. Tanpa employeeId = semua yang boleh dilihat pengguna
 * (karyawan melihat miliknya, atasan melihat timnya, HR seluruh perusahaan).
 * pendingOnly = hanya yang masih menunggu keputusan.
 */
export async function listOvertimeRequests({ employeeId = null, pendingOnly = false } = {}) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  let query = db
    .from('overtime_requests')
    .select('id, employee_id, approver_id, work_date, planned_minutes, actual_minutes, reason, status, consent_at, decided_at, decision_note, created_at')
    .order('work_date', { ascending: false });

  if (employeeId) query = query.eq('employee_id', employeeId);
  if (pendingOnly) query = query.eq('status', 'pending');

  const { data, error } = await query;

  if (error) {
    console.error('Gagal membaca pengajuan lembur:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Mengajukan lembur. Persetujuan karyawan (consent) ikut dicatat server. */
export async function requestOvertime({ workDate, plannedMinutes, reason = '', consent = true }) {
  return rpc('rpc_request_overtime', {
    p_work_date: workDate,
    p_planned_minutes: plannedMinutes,
    p_reason: reason || null,
    p_consent: Boolean(consent),
  });
}

/** Atasan/HR memutuskan pengajuan lembur. */
export async function decideOvertime({ requestId, approve, note = '' }) {
  return rpc('rpc_decide_overtime', {
    p_request_id: requestId,
    p_approve: Boolean(approve),
    p_note: note || null,
  });
}

/**
 * Menyelesaikan lembur yang disetujui: menit aktual dicatat ke rekap absensi
 * hari itu, lalu upahnya dihitung dan dibekukan di overtime_calculations.
 */
export async function completeOvertime({ requestId, actualMinutes }) {
  return rpc('rpc_complete_overtime', {
    p_request_id: requestId,
    p_actual_minutes: actualMinutes,
  });
}

/** Hasil hitung lembur (dasar upah di laporan & slip gaji). */
export async function listOvertimeCalculations() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('overtime_calculations')
    .select('id, employee_id, overtime_request_id, work_date, day_type, minutes, hourly_rate, total_multiplier, amount, computed_at')
    .order('work_date', { ascending: false });

  if (error) {
    console.error('Gagal membaca hasil hitung lembur:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/** Perangkat sidik jari/Face ID yang terdaftar dan belum dicabut. */
export async function listMyCredentials(employeeId) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('webauthn_credentials')
    .select('id, credential_id, device_label, created_at, last_used_at')
    .eq('employee_id', employeeId)
    .is('revoked_at', null)
    .order('created_at', { ascending: false });

  if (error) {
    console.error('Gagal membaca perangkat terdaftar:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  return { ok: true, data: data ?? [] };
}

/**
 * Mencabut perangkat sidik jari/Face ID milik sendiri.
 * Baris tidak dihapus, hanya ditandai `revoked_at`, sehingga perangkat itu
 * tidak bisa dipakai absen lagi.
 */
export async function revokeMyCredential(credentialId) {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data, error } = await db
    .from('webauthn_credentials')
    .update({ revoked_at: new Date().toISOString() })
    .eq('id', credentialId)
    .is('revoked_at', null)
    .select('id')
    .maybeSingle();

  if (error) {
    console.error('Gagal mencabut perangkat:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  if (!data) return { ok: false, message: 'Perangkat ini sudah tidak aktif.' };
  return { ok: true };
}

/**
 * Data diri karyawan yang sedang login, lengkap dengan nama cabang, divisi,
 * jam kerja, dan perusahaan. Dipakai halaman profil.
 */
export async function getMyProfile() {
  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data: sessionData } = await db.auth.getSession();
  const userId = sessionData?.session?.user?.id;
  if (!userId) return { ok: false, message: 'Sesi login tidak ditemukan. Masuk ulang dulu.' };

  const { data, error } = await db
    .from('employees')
    .select('id, employee_no, full_name, email, phone, position, role, employment_status, schedule_type, joined_at, is_active, is_attendee, branch_id, department_id, default_shift_id, company_id')
    .eq('user_id', userId)
    .maybeSingle();

  if (error) {
    console.error('Gagal membaca data profil:', error);
    return { ok: false, message: errorText(error.code, error.message) };
  }
  if (!data) {
    return { ok: false, message: 'Data karyawan untuk akun ini tidak ditemukan. Hubungi admin.' };
  }

  const nameOf = async (table, id) => {
    if (!id) return null;
    const { data: row } = await db.from(table).select('name').eq('id', id).maybeSingle();
    return row?.name ?? null;
  };

  const [branchName, departmentName, shiftName, companyName] = await Promise.all([
    nameOf('branches', data.branch_id),
    nameOf('departments', data.department_id),
    nameOf('shifts', data.default_shift_id),
    nameOf('companies', data.company_id),
  ]);

  return {
    ok: true,
    data: {
      ...data,
      branch_name: branchName,
      department_name: departmentName,
      shift_name: shiftName,
      company_name: companyName,
    },
  };
}

/**
 * Kirim absen masuk atau pulang.
 * Pemeriksaan jarak ke cabang, jam kerja, dan kredensial dilakukan server.
 */
export async function punch(eventType, {
  latitude = null, longitude = null, accuracyM = null,
  credentialId = null, deviceLabel = null, notes = null,
} = {}) {
  return rpc('rpc_punch', {
    p_client_event_id: crypto.randomUUID(),
    p_event_type: eventType,
    p_latitude: latitude,
    p_longitude: longitude,
    p_accuracy_m: accuracyM,
    p_credential_id: credentialId,
    p_device_label: deviceLabel,
    p_notes: notes,
  });
}
