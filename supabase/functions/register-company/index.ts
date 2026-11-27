// register-company — Edge Function (Deno)
//
// Tugas: mengubah data wizard pendaftaran menjadi perusahaan baru beserta akun
// admin pertamanya. Semua aturan bisnis ada di database (migrasi 0016); berkas
// ini hanya menjembatani Supabase Auth.
//
// Deploy:
//   supabase functions deploy register-company --no-verify-jwt
//
// Variabel lingkungan (tersedia otomatis di Supabase):
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY  (rahasia, tidak pernah ke browser)
//   SUPABASE_ANON_KEY          (untuk mengembalikan sesi login)
//
// Alur:
//   1. Validasi bentuk kiriman.
//   2. auth.admin.createUser -> buat akun admin (email sudah dikonfirmasi).
//   3. rpc_register_company  -> perusahaan + karyawan admin + langganan trial.
//      Bila gagal, akun Auth yang baru dibuat dihapus lagi.
//   4. Kirim access_token/refresh_token supaya langsung masuk tanpa login ulang.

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

type DbError = { code?: string; message?: string; details?: string };

function fromDbError(error: DbError) {
  const code = error.code ?? '';
  const message = error.message ?? 'Pendaftaran gagal. Coba lagi atau hubungi admin.';

  if (code === '22023') return { status: 400, code: 22023, message };
  if (code === '45006') return { status: 404, code: 45006, message };
  if (code === '45009') return { status: 409, code: 45009, message };
  if (code === '45011') return { status: 403, code: 45011, message };
  if (code === '42501') return { status: 403, code: 42501, message };

  console.error('Kesalahan database tak terduga:', error);
  return {
    status: 400,
    code: 45009,
    message: 'Pendaftaran gagal disimpan. Coba lagi sebentar lagi atau hubungi admin.',
  };
}

const clean = (value: unknown) => String(value ?? '').trim();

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

  let payload: {
    company?: { name?: string; industry?: string; headcount?: number | string; city?: string };
    admin?: { name?: string; email?: string; phone?: string; password?: string };
    plan?: string;
    billing_cycle?: string;
  };

  try {
    payload = await req.json();
  } catch {
    return json(400, { code: 22023, message: 'Kiriman tidak bisa dibaca.' });
  }

  const company = {
    name: clean(payload.company?.name),
    industry: clean(payload.company?.industry),
    city: clean(payload.company?.city),
    headcount: Number(payload.company?.headcount ?? 0),
  };

  const admin = {
    name: clean(payload.admin?.name),
    email: clean(payload.admin?.email).toLowerCase(),
    phone: clean(payload.admin?.phone).replace(/[\s-]/g, ''),
    password: String(payload.admin?.password ?? ''),
  };

  // Paket & siklus penagihan ikut disimpan di langganan. Nilai yang tidak
  // dikenal ditolak database (rpc_register_company).
  const plan = clean(payload.plan).toLowerCase() || 'standard';
  const billingCycle = clean(payload.billing_cycle).toLowerCase() || 'monthly';

  if (company.name.length < 2) {
    return json(400, { code: 22023, message: 'Nama perusahaan belum diisi.' });
  }
  if (!Number.isInteger(company.headcount) || company.headcount < 1) {
    return json(400, { code: 22023, message: 'Isi jumlah karyawan dengan angka.' });
  }
  if (company.headcount > 5000) {
    return json(400, { code: 22023, message: 'Untuk lebih dari 5000 karyawan, hubungi kami langsung.' });
  }
  if (admin.name.length < 2) {
    return json(400, { code: 22023, message: 'Nama admin belum diisi.' });
  }
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(admin.email)) {
    return json(400, { code: 22023, message: 'Email belum benar. Contoh: nama@perusahaan.com' });
  }
  if (admin.phone && !/^(\+?62|0)8[0-9]{7,13}$/.test(admin.phone)) {
    return json(400, { code: 22023, message: 'Nomor WhatsApp belum benar. Contoh: 081234567890' });
  }
  if (admin.password.length < 10) {
    return json(400, { code: 22023, message: 'Password minimal 10 karakter.' });
  }

  const adminClient = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const created = await adminClient.auth.admin.createUser({
    email: admin.email,
    password: admin.password,
    email_confirm: true,
    user_metadata: {
      full_name: admin.name,
      company_name: company.name,
    },
  });

  if (created.error || !created.data?.user) {
    const raw = (created.error?.message ?? '').toLowerCase();
    const exists = raw.includes('already') || raw.includes('registered') || raw.includes('exists');

    if (exists) {
      return json(409, {
        code: 45009,
        message: 'Email ini sudah punya akun. Masuk lewat halaman Masuk, atau pakai email lain.',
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

  const registered = await adminClient.rpc('rpc_register_company', {
    p_company: company,
    p_admin: { name: admin.name, email: admin.email, phone: admin.phone },
    p_user_id: userId,
    p_plan_code: plan,
    p_billing_cycle: billingCycle,
  });

  if (registered.error) {
    // Jangan tinggalkan akun yatim bila perusahaan gagal dibuat.
    const removed = await adminClient.auth.admin.deleteUser(userId);
    if (removed.error) {
      console.error('Gagal menghapus user setelah pendaftaran ditolak:', removed.error, userId);
    }

    const failure = fromDbError(registered.error as DbError);
    return json(failure.status, { code: failure.code, message: failure.message });
  }

  const result = registered.data as {
    company_id: string;
    company_name: string;
    employee_id: string;
    full_name: string;
    role: string;
    plan: string;
    plan_name: string;
    billing_cycle: string;
    discount_percent: number;
    trial_ends_at: string;
  };

  // Sesi langsung dipakai browser supaya admin tidak perlu login dua kali.
  let accessToken: string | null = null;
  let refreshToken: string | null = null;

  if (anonKey) {
    const client = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const signIn = await client.auth.signInWithPassword({
      email: admin.email,
      password: admin.password,
    });

    if (signIn.error) {
      console.error('Akun dibuat tetapi gagal membuat sesi:', signIn.error);
    } else {
      accessToken = signIn.data.session?.access_token ?? null;
      refreshToken = signIn.data.session?.refresh_token ?? null;
    }
  }

  return json(200, {
    ok: true,
    company_id: result.company_id,
    company_name: result.company_name,
    employee_id: result.employee_id,
    full_name: result.full_name,
    role: result.role,
    plan: result.plan,
    plan_name: result.plan_name,
    billing_cycle: result.billing_cycle,
    discount_percent: result.discount_percent,
    trial_ends_at: result.trial_ends_at,
    access_token: accessToken,
    refresh_token: refreshToken,
  });
});
