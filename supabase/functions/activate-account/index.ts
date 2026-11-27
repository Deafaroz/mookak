// activate-account — Edge Function (Deno)
//
// Tugas: mengubah kode aktivasi 6 angka + email + password menjadi akun login
// yang terhubung ke satu baris `employees`. Semua aturan bisnis ada di
// database (migrasi 0015); berkas ini hanya menjembatani Supabase Auth.
//
// Deploy:
//   supabase functions deploy activate-account --no-verify-jwt
//
// Variabel lingkungan yang dipakai (Sudah tersedia otomatis di Supabase):
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY  (rahasia, tidak pernah ke browser)
//   SUPABASE_ANON_KEY          (untuk mengembalikan sesi login)
//
// Alur:
//   1. Validasi bentuk kiriman (kode 6 angka, email, password >= 10).
//   2. rpc_verify_invite  -> cek kode + batas percobaan (tanpa memakai kode).
//   3. auth.admin.createUser -> buat akun Auth (email sudah dikonfirmasi).
//   4. rpc_activate_invite -> tautkan employees.user_id, kode jadi terpakai.
//      Bila langkah ini gagal, akun Auth yang baru dibuat dihapus lagi.
//   5. Kirim access_token/refresh_token supaya pengguna tidak perlu login ulang.

import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Cache-Control': 'no-store',
};

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS_HEADERS, 'Content-Type': 'application/json; charset=utf-8' },
  });

const APP_URL = Deno.env.get('APP_URL') ?? ''; // opsional, untuk pesan bantuan

type DbError = { code?: string; message?: string; details?: string };

/** Terjemahkan SQLSTATE domain (45xxx) menjadi status HTTP + pesan untuk layar. */
function fromDbError(error: DbError) {
  const code = error.code ?? '';
  const message = error.message ?? 'Aktivasi gagal. Coba lagi atau hubungi admin.';

  // Batas percobaan kode memakai 45009 juga, tetapi artinya "coba lagi nanti".
  const tooMany = /terlalu banyak/i.test(message);

  if (code === '45006') return { status: 400, code: 45006, message };
  if (code === '45009') {
    return {
      status: tooMany ? 429 : 409,
      code: 45009,
      message,
    };
  }
  if (code === '45011') return { status: 403, code: 45011, message };
  if (code === '42501') return { status: 403, code: 42501, message };
  if (code === '22023') return { status: 400, code: 22023, message };

  console.error('Kesalahan database tak terduga:', error);
  return {
    status: 400,
    code: 45009,
    message: 'Aktivasi gagal. Coba lagi sebentar lagi atau hubungi admin.',
  };
}

/** Hash IP + salt rahasia: untuk membatasi percobaan tanpa menyimpan IP asli. */
async function hashIp(ip: string, salt: string) {
  const data = new TextEncoder().encode(`${salt}:${ip}`);
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

function clientIp(req: Request) {
  const forwarded = req.headers.get('x-forwarded-for');
  if (forwarded) return forwarded.split(',')[0].trim();
  return req.headers.get('cf-connecting-ip') ?? req.headers.get('x-real-ip') ?? '';
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: CORS_HEADERS });
  }

  if (req.method !== 'POST') {
    return json(405, { message: 'Gunakan POST.' });
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY') ?? '';

  if (!supabaseUrl || !serviceKey) {
    console.error('SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY belum tersedia.');
    return json(500, { message: 'Server belum siap. Hubungi admin.' });
  }

  let payload: { code?: string; email?: string; password?: string };
  try {
    payload = await req.json();
  } catch {
    return json(400, { code: 22023, message: 'Kiriman tidak bisa dibaca.' });
  }

  const code = String(payload.code ?? '').replace(/\D/g, '');
  const email = String(payload.email ?? '').trim().toLowerCase();
  const password = String(payload.password ?? '');

  if (code.length !== 6) {
    return json(400, { code: 45006, message: 'Kode aktivasi terdiri dari 6 angka.' });
  }
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) {
    return json(400, { code: 22023, message: 'Email belum benar. Contoh: nama@perusahaan.id' });
  }
  if (password.length < 10) {
    return json(400, { code: 22023, message: 'Password minimal 10 karakter.' });
  }

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const ip = clientIp(req);
  const ipHash = ip ? await hashIp(ip, serviceKey) : null;

  // 1. Periksa kode lebih dulu: kode salah tidak boleh menghasilkan akun Auth.
  const verify = await admin.rpc('rpc_verify_invite', {
    p_code: code,
    p_email: email,
    p_ip_hash: ipHash,
  });

  if (verify.error) {
    const failure = fromDbError(verify.error as DbError);
    return json(failure.status, { code: failure.code, message: failure.message });
  }

  // Kode salah / kedaluwarsa / kena batas percobaan dikembalikan sebagai
  // status "rejected", bukan exception, supaya catatan percobaan tersimpan.
  const verdict = verify.data as
    | { status: 'ok'; employee_id: string; company_id: string; company_name: string; full_name: string }
    | { status: 'rejected'; code: number; message: string };

  if (!verdict || verdict.status !== 'ok') {
    const rejected = verdict as { code?: number; message?: string } | null;
    const code = Number(rejected?.code ?? 45009);
    const message = rejected?.message ?? 'Kode aktivasi tidak bisa dipakai.';

    const status = /terlalu banyak/i.test(message)
      ? 429
      : code === 45006
        ? 400
        : code === 45011
          ? 403
          : 409;

    return json(status, { code, message });
  }

  const invite = verdict;

  // 2. Buat akun Auth. email_confirm = true karena kepemilikan email sudah
  //    dibuktikan lewat kode yang dikirim HR ke karyawan tersebut.
  const created = await admin.auth.admin.createUser({
    email,
    password,
    email_confirm: true,
    user_metadata: {
      full_name: invite.full_name,
      company_id: invite.company_id,
    },
  });

  if (created.error || !created.data?.user) {
    const raw = (created.error?.message ?? '').toLowerCase();
    const exists =
      raw.includes('already') || raw.includes('registered') || raw.includes('exists');

    if (exists) {
      return json(409, {
        code: 45009,
        message: 'Email ini sudah punya akun. Masuk lewat halaman Masuk, atau minta admin mereset password.',
      });
    }

    if (raw.includes('password')) {
      return json(400, {
        code: 22023,
        message: 'Password terlalu lemah. Gunakan kombinasi huruf dan angka, minimal 10 karakter.',
      });
    }

    console.error('Gagal membuat user Auth:', created.error);
    return json(500, {
      code: 45000,
      message: 'Akun belum bisa dibuat. Coba lagi sebentar lagi atau hubungi admin.',
    });
  }

  const userId = created.data.user.id;

  // 3. Pakai kode + tautkan akun ke karyawan. Atomik di database.
  const activated = await admin.rpc('rpc_activate_invite', {
    p_code: code,
    p_user_id: userId,
    p_email: email,
  });

  if (activated.error) {
    // Jangan tinggalkan akun yatim: kode ternyata sudah dipakai / kedaluwarsa.
    const removed = await admin.auth.admin.deleteUser(userId);
    if (removed.error) {
      console.error('Gagal menghapus user setelah aktivasi ditolak:', removed.error, userId);
    }

    const failure = fromDbError(activated.error as DbError);
    return json(failure.status, { code: failure.code, message: failure.message });
  }

  const result = activated.data as {
    employee_id: string;
    company_id: string;
    company_name: string;
    full_name: string;
    role: string;
  };

  // 4. Sesi langsung dipakai browser supaya karyawan tidak perlu login dua kali.
  let accessToken: string | null = null;
  let refreshToken: string | null = null;

  if (anonKey) {
    const client = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const signIn = await client.auth.signInWithPassword({ email, password });

    if (signIn.error) {
      console.error('Akun dibuat tetapi gagal membuat sesi:', signIn.error);
    } else {
      accessToken = signIn.data.session?.access_token ?? null;
      refreshToken = signIn.data.session?.refresh_token ?? null;
    }
  }

  return json(200, {
    ok: true,
    employee_id: result.employee_id,
    company_id: result.company_id,
    company_name: result.company_name,
    full_name: result.full_name,
    role: result.role,
    access_token: accessToken,
    refresh_token: refreshToken,
    app_url: APP_URL || undefined,
  });
});
