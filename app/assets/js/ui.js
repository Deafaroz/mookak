// ui.js — fungsi kecil yang dipakai banyak halaman.

import { isConfigured } from './config.js';

export const $ = (sel, root = document) => root.querySelector(sel);
export const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));

let toastTimer = null;

/** Notifikasi pendek di bawah layar. */
export function toast(message, ms = 2600) {
  const el = $('#toast');
  if (!el) return;
  el.textContent = message;
  el.classList.add('is-visible');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove('is-visible'), ms);
}

/** Menampilkan pesan di dalam formulir. kind: 'error' | 'ok' | 'info' */
export function showMessage(el, text, kind = 'error') {
  if (!el) return;
  el.className = `form-msg is-visible form-msg--${kind}`;
  el.textContent = text;
}

export function clearMessage(el) {
  if (!el) return;
  el.className = 'form-msg';
  el.textContent = '';
}

/** Label + spinner pada tombol selama menunggu jawaban server. */
export function setBusy(button, busy, busyLabel = 'Memproses…') {
  if (!button) return;

  if (busy) {
    if (!button.dataset.idleHtml) button.dataset.idleHtml = button.innerHTML;
    button.disabled = true;
    button.innerHTML =
      `<span class="btn__spinner" aria-hidden="true"></span>` +
      `<span>${busyLabel}</span>`;
    return;
  }

  button.disabled = false;
  if (button.dataset.idleHtml) button.innerHTML = button.dataset.idleHtml;
}

/** Tombol mata pada kolom password. */
export function bindPasswordToggles(root = document) {
  $$('[data-toggle-password]', root).forEach((btn) => {
    btn.addEventListener('click', () => {
      const input = document.getElementById(btn.dataset.togglePassword);
      if (!input) return;
      const show = input.type === 'password';
      input.type = show ? 'text' : 'password';
      btn.classList.toggle('is-on', show);
      btn.setAttribute('aria-label', show ? 'Sembunyikan password' : 'Tampilkan password');
      btn.setAttribute('aria-pressed', String(show));
    });
  });
}

/** Menilai kekuatan password secara sederhana. */
export function passwordScore(pw) {
  let score = 0;
  if (pw.length >= 10) score += 1;
  if (pw.length >= 14) score += 1;
  if (/[a-z]/.test(pw) && /[A-Z]/.test(pw)) score += 1;
  if (/\d/.test(pw)) score += 1;
  if (/[^A-Za-z0-9]/.test(pw)) score += 1;

  if (pw.length === 0) return { level: '', label: 'Minimal 10 karakter' };
  if (score <= 2) return { level: 'weak', label: 'Lemah — tambah panjang atau variasi' };
  if (score <= 3) return { level: 'mid', label: 'Cukup' };
  return { level: 'strong', label: 'Kuat' };
}

/** Memperbarui tampilan pengukur kekuatan password. */
export function paintPasswordMeter(meter, pw) {
  if (!meter) return;
  const { level, label } = passwordScore(pw);
  meter.classList.remove('is-weak', 'is-mid', 'is-strong');
  if (level) meter.classList.add(`is-${level}`);
  const text = meter.querySelector('.pw__label');
  if (text) text.textContent = label;
}

/** Memunculkan banner "mode tampilan" bila kunci Supabase belum diisi. */
export function showDemoBanners() {
  if (isConfigured) return;
  $$('.demo-banner').forEach((el) => {
    el.hidden = false;
  });
}
