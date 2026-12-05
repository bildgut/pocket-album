(() => {
  const dialog = document.getElementById('lightbox');
  if (!(dialog instanceof HTMLDialogElement)) return;

  const triggers = Array.from(document.querySelectorAll('[data-lightbox-src]'));
  if (!triggers.length) return;

  const imgEl = dialog.querySelector('[data-lb-img]');
  const titleEl = dialog.querySelector('[data-lb-title]');
  const countEl = dialog.querySelector('[data-lb-count]');
  const captionEl = dialog.querySelector('[data-lb-caption]');
  const closeBtn = dialog.querySelector('[data-lb-close]');
  const prevBtn = dialog.querySelector('[data-lb-prev]');
  const nextBtn = dialog.querySelector('[data-lb-next]');

  let currentIndex = 0;

  function showAt(index) {
    currentIndex = (index + triggers.length) % triggers.length;
    const item = triggers[currentIndex];
    const thumb = item.querySelector('img');
    imgEl.src = item.dataset.lightboxSrc || '';
    imgEl.alt = thumb ? thumb.alt : '';
    titleEl.textContent = item.dataset.lightboxTitle || '';
    countEl.textContent = `${currentIndex + 1} / ${triggers.length}`;
    captionEl.textContent = item.dataset.lightboxCaption || '';
  }

  for (const [idx, btn] of triggers.entries()) {
    btn.addEventListener('click', () => {
      showAt(idx);
      dialog.showModal();
    });
  }

  closeBtn?.addEventListener('click', () => dialog.close('close'));
  prevBtn?.addEventListener('click', () => showAt(currentIndex - 1));
  nextBtn?.addEventListener('click', () => showAt(currentIndex + 1));

  dialog.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowLeft') {
      e.preventDefault();
      showAt(currentIndex - 1);
    } else if (e.key === 'ArrowRight') {
      e.preventDefault();
      showAt(currentIndex + 1);
    }
  });

  dialog.addEventListener('close', () => {
    dialog.returnValue = '';
  });

  // Safari fallback for <dialog closedby="any"> light-dismiss
  if (!('closedBy' in HTMLDialogElement.prototype)) {
    const outside = (e) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    let pressedOutside = false;
    dialog.addEventListener('pointerdown', (e) => {
      pressedOutside = outside(e);
    });
    dialog.addEventListener('pointerup', (e) => {
      if (pressedOutside && outside(e)) dialog.close('backdrop');
    });
  }
})();
