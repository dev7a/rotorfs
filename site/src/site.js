// The Pause button under the home page's drawing. Without this script the drawing simply keeps moving,
// and under Reduce Motion it never moves, so the button is hidden there by styles.css.
document.querySelectorAll('[data-pause]').forEach((button) => {
  const art = document.getElementById(button.dataset.pause);
  if (!art) return;
  button.hidden = false;
  button.addEventListener('click', () => {
    button.textContent = art.classList.toggle('is-paused') ? 'Play animation' : 'Pause animation';
  });
});
