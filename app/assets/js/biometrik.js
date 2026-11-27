// biometrik.js — sidik jari / Face ID lewat WebAuthn.
//
// Di server hanya disimpan public key; sidik jari aslinya tidak pernah
// meninggalkan HP. Bagian server (membuat challenge & menyimpan public key)
// dibangun bersama Edge Function pada tahap berikutnya.

import { SUPABASE_URL } from './config.js';
import { getClient } from './supabase.js';

export function isSupported() {
  return typeof window !== 'undefined' && Boolean(window.PublicKeyCredential && navigator.credentials);
}

const b64url = (buffer) =>
  btoa(String.fromCharCode(...new Uint8Array(buffer)))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');

function fromB64url(value) {
  const padded = value.replace(/-/g, '+').replace(/_/g, '/');
  const raw = atob(padded + '='.repeat((4 - (padded.length % 4)) % 4));
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

/**
 * Mendaftarkan perangkat ini sebagai faktor biometrik.
 * Mengembalikan { ok } atau { ok:false, message }.
 */
export async function registerFingerprint(employeeId) {
  if (!isSupported()) {
    return {
      ok: false,
      message: 'HP atau browser ini belum mendukung sidik jari/Face ID. Coba lewat Chrome atau Safari.',
    };
  }

  if (!employeeId) {
    return { ok: false, message: 'Data karyawan belum siap. Coba muat ulang halaman.' };
  }

  const db = await getClient();
  if (!db) return { ok: false, message: 'Belum tersambung ke database.' };

  const { data: sessionData } = await db.auth.getSession();
  const token = sessionData?.session?.access_token;
  if (!token) return { ok: false, message: 'Sesi login tidak ditemukan. Masuk ulang dulu.' };

  const endpoint = `${SUPABASE_URL.replace(/\/$/, '')}/functions/v1/webauthn-register`;
  const headers = {
    'Content-Type': 'application/json',
    Authorization: `Bearer ${token}`,
  };

  // 1. Minta challenge dari server.
  let options;
  try {
    const res = await fetch(endpoint, {
      method: 'POST',
      headers,
      body: JSON.stringify({ action: 'options', employeeId }),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    options = await res.json();
  } catch (err) {
    console.error('Gagal meminta opsi WebAuthn:', err);
    return { ok: false, message: 'Server belum siap menerima pendaftaran sidik jari.' };
  }

  // 2. Perangkat membuat pasangan kunci.
  let credential;
  try {
    credential = await navigator.credentials.create({
      publicKey: {
        challenge: fromB64url(options.challenge),
        rp: options.rp,
        user: {
          id: fromB64url(options.user.id),
          name: options.user.name,
          displayName: options.user.displayName,
        },
        pubKeyCredParams: [
          { type: 'public-key', alg: -7 },
          { type: 'public-key', alg: -257 },
        ],
        authenticatorSelection: {
          authenticatorAttachment: 'platform',
          userVerification: 'required',
          residentKey: 'preferred',
        },
        timeout: 60000,
        attestation: 'none',
      },
    });
  } catch (err) {
    console.error('Pendaftaran biometrik dibatalkan:', err);
    return { ok: false, message: 'Pendaftaran dibatalkan. Coba lagi bila siap.' };
  }

  if (!credential) return { ok: false, message: 'Perangkat tidak mengembalikan data sidik jari.' };

  // 3. Kirim public key ke server untuk disimpan.
  const payload = {
    action: 'verify',
    employeeId,
    id: credential.id,
    rawId: b64url(credential.rawId),
    type: credential.type,
    response: {
      clientDataJSON: b64url(credential.response.clientDataJSON),
      attestationObject: b64url(credential.response.attestationObject),
    },
  };

  try {
    const res = await fetch(endpoint, {
      method: 'POST',
      headers,
      body: JSON.stringify(payload),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
  } catch (err) {
    console.error('Gagal menyimpan kredensial:', err);
    return { ok: false, message: 'Sidik jari terbaca, tetapi gagal disimpan. Coba lagi.' };
  }

  return { ok: true };
}
