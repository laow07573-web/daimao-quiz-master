// Motion is progressive: all content and the static product shot work without this file.
(() => {
  if (!Element.prototype.animate || !window.IntersectionObserver) return;
  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  const ease = 'cubic-bezier(.22,.75,.2,1)';
  const stage = document.querySelector('.stage');
  const ui = (selector) => stage.querySelector(selector);
  const front = ui('.phone.left');
  const pair = ui('.phone-pair');
  const dots = ui('.stage-dots');
  const animations = [];
  let visible = false;
  let running = false;

  // The same camera projection works at any breakpoint. Only the output scale changes.
  function scaleScreen(width) {
    front.style.setProperty('--display-scale', width / 942);
  }
  scaleScreen(parseFloat(getComputedStyle(front).width));
  if (window.ResizeObserver) {
    new ResizeObserver(([entry]) => scaleScreen(entry.contentRect.width)).observe(front);
  } else {
    addEventListener('resize', () => scaleScreen(parseFloat(getComputedStyle(front).width)));
  }

  function loop(selector, frames, duration = 15000) {
    const motion = ui(selector).animate(frames, { duration, iterations: Infinity, fill: 'both' });
    motion.pause();
    motion.currentTime = 0;
    animations.push(motion);
  }

  // One timeline: shelf → wrong-answer book → question → feedback → shelf.
  // Taps and screens share offsets, so pausing mid-transition keeps them in sync.
  function swipe(selector, start, end, exit, done) {
    loop(selector, [
      { offset: 0, transform: 'translateX(101%)' },
      { offset: start, transform: 'translateX(101%)', easing: ease },
      { offset: end, transform: 'translateX(0)' },
      { offset: exit, transform: 'translateX(0)', easing: ease },
      { offset: done, transform: 'translateX(101%)' },
      { offset: 1, transform: 'translateX(101%)' },
    ]);
  }
  function tap(selector, at) {
    loop(selector, [
      { offset: 0, opacity: 0, transform: 'scale(.38)' },
      { offset: at - 0.027, opacity: 0, transform: 'scale(.38)', easing: ease },
      { offset: at - 0.009, opacity: 1, transform: 'scale(1)' },
      { offset: at, opacity: 1, transform: 'scale(.85)', easing: ease },
      { offset: at + 0.024, opacity: 0, transform: 'scale(1.65)' },
      { offset: 1, opacity: 0, transform: 'scale(1.65)' },
    ]);
  }
  function makeTour() {
    tap('.open-review', 0.24);
    swipe('.demo-review', 0.242, 0.278, 0.852, 0.89);
    tap('.practice', 0.447);
    swipe('.demo-quiz', 0.449, 0.485, 0.852, 0.89);
    tap('.choose', 0.635);
    loop('.demo-answer', [
      { offset: 0, opacity: 0 },
      { offset: 0.638, opacity: 0 },
      { offset: 0.652, opacity: 1 },
      { offset: 0.852, opacity: 1, easing: ease, transform: 'translateX(0)' },
      { offset: 0.89, opacity: 1, transform: 'translateX(101%)' },
      { offset: 1, opacity: 0, transform: 'translateX(101%)' },
    ]);
  }

  function drift(selector, x, y, angle, duration) {
    loop(
      selector,
      [
        { translate: '0 0', rotate: '0deg', easing: 'ease-in-out' },
        { translate: `${x}% ${y}%`, rotate: `${angle}deg`, easing: 'ease-in-out' },
        { translate: '0 0', rotate: '0deg', easing: 'ease-in-out' },
        { translate: `${-x}% ${-y}%`, rotate: `${-angle}deg`, easing: 'ease-in-out' },
        { translate: '0 0', rotate: '0deg' },
      ],
      duration,
    );
  }
  function resetPointer() {
    pair.style.removeProperty('transform');
    dots.style.removeProperty('transform');
  }
  function updatePlayback() {
    const play = !reduced.matches && visible && !document.hidden && !document.querySelector('dialog[open]');
    if (play === running) return;
    running = play;
    for (const motion of animations) running ? motion.play() : motion.pause();
    if (!running) resetPointer();
  }
  function prepareDemo(screensLoaded) {
    if (screensLoaded) makeTour();
    drift('.phone.left', -1.3, -1.85, -1.2, 6700);
    drift('.phone.right', 1, 1.95, 1.15, 7400);
    loop('.orbit', [{ transform: 'rotate(-18deg)' }, { transform: 'rotate(342deg)' }], 13700);
    new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      updatePlayback();
    }).observe(stage);
    document.addEventListener('visibilitychange', updatePlayback);
    const dialogs = new MutationObserver(updatePlayback);
    document
      .querySelectorAll('dialog')
      .forEach((dialog) => dialogs.observe(dialog, { attributes: true, attributeFilter: ['open'] }));
    reduced.addEventListener('change', () => {
      updatePlayback();
      if (reduced.matches)
        animations.forEach((motion) => {
          motion.currentTime = 0;
        });
    });
    updatePlayback();
  }
  Promise.all(Array.from(stage.querySelectorAll('.demo-deck img'), (img) => img.decode())).then(
    () => prepareDemo(true),
    () => prepareDemo(false),
  );

  // A very small amount of perspective on desktop, without shifting the page layout.
  const hero = document.querySelector('.hero');
  hero.addEventListener('pointermove', (event) => {
    if (!running || reduced.matches || event.pointerType !== 'mouse') return;
    const bounds = stage.getBoundingClientRect();
    const clamp = (v) => Math.max(-1, Math.min(1, v));
    const x = clamp((2 * (event.clientX - bounds.left)) / bounds.width - 1);
    const y = clamp((2 * (event.clientY - bounds.top)) / bounds.height - 1);
    pair.style.transform = `perspective(1200px) translate(${x * 1.2}%, ${y * 1.3}%) rotateY(${x * 5}deg) rotateX(${-y * 4}deg)`;
    dots.style.transform = `translate(${-x * 1.35}%, ${-y * 1.5}%)`;
  });
  hero.addEventListener('pointerleave', resetPointer);

  // Only animate when entering the viewport. Nothing is hidden before observation.
  const reveal = new IntersectionObserver(
    (entries) => {
      const batch = new Map();
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const item = entry.target;
        reveal.unobserve(item);
        if (reduced.matches || item.matches(':focus-within')) continue;
        const index = batch.get(item.parentElement) || 0;
        batch.set(item.parentElement, index + 1);
        const delay = Math.min(240, index * 85);
        const travel = item.matches('.mobile') ? 'translateY(58px) rotate(4deg)' : 'translateY(26px)';
        item.animate(
          [
            { opacity: 0, transform: travel },
            { opacity: 1, transform: 'none' },
          ],
          { duration: 630, delay, easing: ease, fill: 'backwards' },
        );
        for (const path of item.querySelectorAll('.fi path')) {
          const length = path.getTotalLength();
          path.animate(
            [
              { strokeDasharray: `${length}`, strokeDashoffset: `${length}` },
              { strokeDasharray: `${length}`, strokeDashoffset: '0' },
            ],
            { duration: 760, delay: delay + 55, easing: ease, fill: 'backwards' },
          );
        }
      }
    },
    { threshold: 0.08 },
  );
  document
    .querySelectorAll(
      '.feature,.show-copy,.screens .device,.faq-layout > div:first-child,.questions details,.end-row',
    )
    .forEach((item) => reveal.observe(item));
})();
