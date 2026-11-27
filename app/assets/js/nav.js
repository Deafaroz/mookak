// nav.js — menu bawah yang dipakai bersama halaman aplikasi.

const ICONS = {
  beranda: '<path d="M4 10.4 12 4l8 6.4V19a1 1 0 0 1-1 1h-4.2v-5.2H9.2V20H5a1 1 0 0 1-1-1Z"/>',
  absen: '<circle cx="12" cy="12" r="3"/><path d="M8.2 15.8a5.4 5.4 0 0 1 0-7.6M5.4 18.6a9.4 9.4 0 0 1 0-13.2M15.8 8.2a5.4 5.4 0 0 1 0 7.6M18.6 5.4a9.4 9.4 0 0 1 0 13.2"/>',
  cuti: '<rect x="3.5" y="5" width="17" height="15.5" rx="2.6"/><path d="M8 3.5v3M16 3.5v3M3.5 10.2h17"/>',
  profil: '<circle cx="12" cy="8.4" r="3.6"/><path d="M5.2 20a6.8 6.8 0 0 1 13.6 0"/>',
};

// ready:false = halaman belum dibuat, jadi tombolnya dimatikan dulu.
const ITEMS = [
  { key: 'beranda', label: 'Beranda', href: 'beranda.html', ready: true },
  { key: 'absen', label: 'Absen', href: 'absen.html', ready: false },
  { key: 'cuti', label: 'Cuti', href: 'cuti.html', ready: false },
  { key: 'profil', label: 'Profil', href: 'profil.html', ready: false },
];

const svg = (key) =>
  `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7"
        stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICONS[key]}</svg>`;

export function renderTabbar(active = 'beranda') {
  const el = document.querySelector('#tabbar');
  if (!el) return;

  el.innerHTML = ITEMS.map((item) => {
    const isActive = item.key === active;
    if (!item.ready) {
      return `<span class="tabbar__item" aria-disabled="true">${svg(item.key)}${item.label}</span>`;
    }
    return `<a class="tabbar__item${isActive ? ' is-active' : ''}" href="${item.href}"
              ${isActive ? 'aria-current="page"' : ''}>${svg(item.key)}${item.label}</a>`;
  }).join('');
}
