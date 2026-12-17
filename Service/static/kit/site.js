(() => {
  'use strict';
  const menu = document.querySelector('.menu');
  const nav = document.querySelector('#nav');
  function toggle(open) {
    nav.classList.toggle('open', open);
    menu.setAttribute('aria-expanded', String(open));
  }
  menu.addEventListener('click', () => toggle(!nav.classList.contains('open')));
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && nav.classList.contains('open')) {
      toggle(false);
      menu.focus();
    }
  });
  if ('IntersectionObserver' in window && !matchMedia('(prefers-reduced-motion: reduce)').matches) {
    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        entry.target.classList.remove('waiting');
        observer.unobserve(entry.target);
      }
    }, {rootMargin: '0px 0px 60px'});
    for (const section of document.querySelectorAll('.reveal')) {
      if (section.getBoundingClientRect().top >= innerHeight && !location.hash) section.classList.add('waiting');
      observer.observe(section);
    }
  }
  for (const button of document.querySelectorAll('[data-copy]')) {
    const label = button.textContent;
    button.addEventListener('click', async () => {
      const source = document.getElementById(button.dataset.copy);
      try {
        await navigator.clipboard.writeText(source.textContent.trim());
        button.textContent = 'Copied';
      } catch {
        const selection = window.getSelection();
        selection.selectAllChildren(source);
        button.textContent = 'Selected';
      }
      setTimeout(() => button.textContent = label, 2200);
    });
  }
  const pending = document.querySelector('[data-status]');
  if (pending) {
    async function check() {
      if (!document.hidden) {
        try {
          const response = await fetch(pending.dataset.status);
          if (response.redirected || [401, 403, 404].includes(response.status)) return;
          if (response.ok && (await response.json()).connected) {
            location.reload();
            return;
          }
        } catch { /* Keep waiting through temporary connection loss. */ }
      }
      setTimeout(check, 5000);
    }
    setTimeout(check, 3500);
  }
  const player = document.querySelector('[data-player]');
  if (player && window.MIKReplay) {
    const replay = window.MIKReplay.mount(player, JSON.parse(document.getElementById('replay-data').textContent));
    if (player.closest('.cinema') && 'IntersectionObserver' in window &&
        !matchMedia('(prefers-reduced-motion: reduce)').matches) {
      // Let visitors take control at any time. Never autoplay a customer's session.
      let played = false;
      const preview = new IntersectionObserver(([entry]) => {
        if (!played && entry.intersectionRatio >= 0.45) {
          played = true;
          replay.play();
        } else if (played && !entry.isIntersecting) {
          replay.pause();
          preview.disconnect();
        }
      }, {threshold: [0, 0.45]});
      preview.observe(player);
      for (const event of ['pointerdown', 'keydown']) {
        player.addEventListener(event, () => preview.disconnect(), {once: true});
      }
    }
  }
})();
