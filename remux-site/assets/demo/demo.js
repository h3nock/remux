const film = document.querySelector('video');
const controls = document.querySelector('.transport');
const play = controls.querySelector('.play');
const seek = controls.querySelector('input');
const elapsed = controls.querySelector('.elapsed');
const expand = controls.querySelector('.expand');
const motion = matchMedia('(prefers-reduced-motion: reduce)');

function formatTime(seconds) {
  return Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0');
}

function setDuration() {
  seek.max = film.duration;
  controls.querySelector('.duration').textContent = formatTime(Math.round(film.duration));
}

function update() {
  const time = film.currentTime;
  elapsed.textContent = formatTime(film.ended ? Math.round(time) : Math.floor(time));
  seek.value = time;
  seek.style.setProperty('--progress', 100 * time / seek.max + '%');
  seek.setAttribute('aria-valuetext', elapsed.textContent);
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
  controls.hidden = true;
  document.querySelector('.fallback').hidden = false;
}

film.addEventListener('error', showError);
film.addEventListener('play', showState);
film.addEventListener('pause', showState);
film.addEventListener('timeupdate', update);
film.addEventListener('loadedmetadata', setDuration);
film.addEventListener('click', () => { if (!film.controls) toggle(); });
play.addEventListener('click', toggle);
seek.addEventListener('input', () => {
  film.currentTime = Number(seek.value);
  update();
});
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
  if (film.duration) setDuration();
  update();
  controls.hidden = film.controls = false;
  if (!motion.matches) start();
}
