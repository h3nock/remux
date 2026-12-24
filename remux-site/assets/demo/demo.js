const film = document.querySelector('video');
const controls = document.querySelector('.transport');
const play = controls.querySelector('.play');
const seek = controls.querySelector('input');
const elapsed = controls.querySelector('.elapsed');
const expand = controls.querySelector('.expand');
const nav = document.querySelector('nav');
const chapters = Array.from(nav.querySelectorAll('button'));
const motion = matchMedia('(prefers-reduced-motion: reduce)');

function update() {
  const time = film.currentTime;
  elapsed.textContent = '0:' + String(film.ended ? Math.round(time) : Math.floor(time)).padStart(2, '0');
  seek.value = time;
  seek.style.setProperty('--progress', 100 * time / seek.max + '%');
  seek.setAttribute('aria-valuetext', elapsed.textContent);
  const active = chapters.findLast(button => time >= Number(button.dataset.time));
  for (const button of chapters) {
    if (button === active) button.setAttribute('aria-current', 'time');
    else button.removeAttribute('aria-current');
  }
}

function showState() {
  play.classList.toggle('playing', !film.paused);
  play.setAttribute('aria-label', film.paused ? 'Play demo' : 'Pause demo');
}

function start() {
  film.play().catch(showState);
}

function toggle() {
  if (film.paused) start();
  else film.pause();
}

function showError() {
  controls.hidden = nav.hidden = true;
  document.querySelector('.fallback').hidden = false;
}

film.addEventListener('error', showError);
film.addEventListener('play', showState);
film.addEventListener('pause', showState);
film.addEventListener('timeupdate', update);
film.addEventListener('loadedmetadata', () => { seek.max = film.duration; });
film.addEventListener('click', () => { if (!film.controls) toggle(); });
play.addEventListener('click', toggle);
seek.addEventListener('input', () => {
  film.currentTime = Number(seek.value);
  update();
});
for (const button of chapters) {
  button.addEventListener('click', () => {
    film.currentTime = Number(button.dataset.time);
    start();
    if (film.getBoundingClientRect().top < 0) window.scrollTo(0, 0);
  });
}

// In fullscreen the browser owns the controls, including on iOS.
expand.hidden = !document.fullscreenEnabled && !film.webkitEnterFullscreen;
expand.addEventListener('click', () => {
  if (document.fullscreenEnabled) {
    film.controls = true;
    film.requestFullscreen().catch(() => { film.controls = false; });
  } else {
    film.webkitEnterFullscreen();
  }
});
document.addEventListener('fullscreenchange', () => { film.controls = document.fullscreenElement === film; });
motion.addEventListener('change', () => { if (motion.matches) film.pause(); });

if (film.error) {
  showError();
} else {
  if (film.duration) seek.max = film.duration;
  update();
  controls.hidden = nav.hidden = film.controls = false;
  if (!motion.matches) start();
}
