document.documentElement.lang = chrome.i18n.getUILanguage();
chrome.storage.local.get({ upscaling: true, frames: true }).then((settings) => {
  for (const input of document.querySelectorAll('input')) {
    input.previousElementSibling.textContent = chrome.i18n.getMessage(input.name);
    input.checked = settings[input.name];
    input.addEventListener('change', () => chrome.storage.local.set({ [input.name]: input.checked }));
  }
});

// Says so when this screen is too slow for frame generation.
const note = document.querySelector('p');
note.textContent = chrome.i18n.getMessage('slow');
const times = [];
requestAnimationFrame(function next(now) {
  times.push(now);
  if (times.length <= 40) return requestAnimationFrame(next);
  const intervals = times.slice(1).map((t, i) => t - times[i]).sort((a, b) => a - b);
  note.hidden = intervals[4] < 1000 / 116;
});
