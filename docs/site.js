(() => {
  // ── 1. Horizontal Scroll-Snap App Filmstrip ──
  const railSection = document.querySelector('.filmstrip-band');
  const track = railSection?.querySelector('.rail');
  const prevStep = railSection?.querySelector('[data-rail-dir="prev"]');
  const nextStep = railSection?.querySelector('[data-rail-dir="next"]');
  const statusEl = railSection?.querySelector('[data-rail-status]');
  const markersNav = railSection?.querySelector('.rail-markers');
  const slides = track ? Array.from(track.querySelectorAll('.rail-item')) : [];

  if (track && slides.length) {
    const markers = slides.map((slide, idx) => {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.setAttribute('aria-label', `Go to slide ${idx + 1}: ${slide.dataset.markerName || ''}`);
      if (idx === 0) btn.setAttribute('aria-current', 'true');
      btn.addEventListener('click', () => scrollToSlide(idx, true));
      markersNav?.appendChild(btn);
      return btn;
    });

    let settledIndex = 0;
    let rafPending = false;
    let scrollEndTimer = null;

    function nearestIndex() {
      const railRect = track.getBoundingClientRect();
      const padLeft = parseFloat(getComputedStyle(track).paddingLeft) || 0;
      const targetLeft = railRect.left + padLeft;
      let best = 0;
      let bestDist = Infinity;
      for (let i = 0; i < slides.length; i++) {
        const dist = Math.abs(slides[i].getBoundingClientRect().left - targetLeft);
        if (dist < bestDist) {
          bestDist = dist;
          best = i;
        }
      }
      return best;
    }

    function setMarker(index) {
      markers.forEach((m, i) => {
        if (i === index) m.setAttribute('aria-current', 'true');
        else m.removeAttribute('aria-current');
      });
    }

    function updateSteppers() {
      const maxScroll = Math.max(0, track.scrollWidth - track.clientWidth);
      const atStart = track.scrollLeft <= 6;
      const atEnd = track.scrollLeft >= maxScroll - 6;

      if (prevStep && nextStep) {
        const prevHadFocus = document.activeElement === prevStep;
        const nextHadFocus = document.activeElement === nextStep;
        prevStep.disabled = atStart;
        nextStep.disabled = atEnd;
        if (atStart && prevHadFocus && !nextStep.disabled) nextStep.focus();
        else if (atEnd && nextHadFocus && !prevStep.disabled) prevStep.focus();
      }
    }

    function scrollToSlide(idx, announce) {
      const clamped = Math.max(0, Math.min(slides.length - 1, idx));
      const slide = slides[clamped];
      const padLeft = parseFloat(getComputedStyle(track).paddingLeft) || 0;
      const delta = slide.getBoundingClientRect().left - (track.getBoundingClientRect().left + padLeft);
      setMarker(clamped);
      track.scrollBy({ left: delta, behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
      if (announce && statusEl && clamped !== settledIndex) {
        settledIndex = clamped;
        statusEl.textContent = `Screen ${clamped + 1} of ${slides.length}: ${slide.dataset.markerName || ''}`;
      }
    }

    function onSettle() {
      const idx = nearestIndex();
      setMarker(idx);
      updateSteppers();
      if (idx !== settledIndex && statusEl) {
        settledIndex = idx;
        statusEl.textContent = `Screen ${idx + 1} of ${slides.length}: ${slides[idx].dataset.markerName || ''}`;
      }
    }

    prevStep?.addEventListener('click', () => scrollToSlide(nearestIndex() - 2, true));
    nextStep?.addEventListener('click', () => scrollToSlide(nearestIndex() + 2, true));

    track.addEventListener('scroll', () => {
      if (!rafPending) {
        rafPending = true;
        requestAnimationFrame(() => {
          rafPending = false;
          setMarker(nearestIndex());
          updateSteppers();
        });
      }
      if (!('onscrollend' in window)) {
        clearTimeout(scrollEndTimer);
        scrollEndTimer = setTimeout(onSettle, 120);
      }
    }, { passive: true });

    if ('onscrollend' in window) {
      track.addEventListener('scrollend', onSettle, { passive: true });
    }

    if (!CSS.supports('animation-timeline', 'scroll()')) {
      const observer = new IntersectionObserver(
        (entries) => {
          for (const { target, intersectionRatio } of entries) {
            track.classList.toggle(target === slides[0] ? 'more-start' : 'more-end', intersectionRatio < 1);
          }
        },
        { root: track, threshold: 1, rootMargin: '1px' }
      );
      observer.observe(slides[0]);
      observer.observe(slides[slides.length - 1]);
    }

    window.addEventListener('resize', updateSteppers, { passive: true });
    updateSteppers();
  }

  // ── 2. Bento & Photo Studio Segmented Switcher ──
  const tabs = Array.from(document.querySelectorAll('.studio-tab[role="tab"]'));
  const panels = Array.from(document.querySelectorAll('.studio-panels > [role="tabpanel"]'));
  const artworks = Array.from(document.querySelectorAll('.studio-art-btn[data-studio-art]'));

  if (tabs.length && panels.length === tabs.length && artworks.length === tabs.length) {
    function applyStudioTab(index, moveFocus) {
      tabs.forEach((tab, i) => {
        const active = i === index;
        tab.setAttribute('aria-selected', String(active));
        tab.tabIndex = active ? 0 : -1;
      });
      panels.forEach((panel, i) => {
        const active = i === index;
        if (active) {
          panel.removeAttribute('hidden');
          panel.tabIndex = 0;
        } else {
          panel.setAttribute('hidden', 'until-found');
          panel.removeAttribute('tabindex');
        }
      });
      artworks.forEach((art, i) => {
        art.hidden = i !== index;
      });
      tabs[index].scrollIntoView({ block: 'nearest', inline: 'nearest' });
      if (moveFocus) tabs[index].focus();
    }

    function selectStudioTab(index, moveFocus = false) {
      const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
      if (!document.startViewTransition || reduced) {
        applyStudioTab(index, moveFocus);
        return;
      }
      document.startViewTransition(() => applyStudioTab(index, moveFocus));
    }

    tabs.forEach((tab, idx) => {
      tab.addEventListener('click', () => selectStudioTab(idx));
      tab.addEventListener('keydown', (e) => {
        let next = null;
        if (e.key === 'ArrowRight') next = (idx + 1) % tabs.length;
        else if (e.key === 'ArrowLeft') next = (idx - 1 + tabs.length) % tabs.length;
        else if (e.key === 'Home') next = 0;
        else if (e.key === 'End') next = tabs.length - 1;
        if (next !== null) {
          e.preventDefault();
          selectStudioTab(next, true);
        }
      });
    });

    panels.forEach((panel, idx) => {
      panel.addEventListener('beforematch', () => selectStudioTab(idx));
    });
  }

  // ── 3. Grouped Modal Lightbox (<dialog>) ──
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

  let activeGroup = triggers;
  let currentIndex = 0;

  function showAt(index) {
    currentIndex = (index + activeGroup.length) % activeGroup.length;
    const item = activeGroup[currentIndex];
    const thumb = item.querySelector('img');
    imgEl.src = item.dataset.lightboxSrc || '';
    imgEl.alt = thumb ? thumb.alt : '';
    titleEl.textContent = item.dataset.lightboxTitle || '';
    countEl.textContent = `${currentIndex + 1} / ${activeGroup.length}`;
    captionEl.textContent = item.dataset.lightboxCaption || '';
  }

  for (const btn of triggers) {
    btn.addEventListener('click', () => {
      const groupName = btn.dataset.lightboxGroup;
      activeGroup = groupName
        ? triggers.filter((t) => t.dataset.lightboxGroup === groupName)
        : triggers;
      showAt(activeGroup.indexOf(btn));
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
