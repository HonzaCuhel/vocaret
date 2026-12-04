const productDemo = document.querySelector("[data-product-demo]");
const tabs = Array.from(productDemo.querySelectorAll('[role="tab"]'));
const sceneCopies = Array.from(productDemo.querySelectorAll("[data-scene-copy]"));
const scenes = tabs.map((tab) => {
  const panel = document.getElementById(tab.getAttribute("aria-controls"));
  return {
    panel,
    duration: Number(panel.dataset.duration),
    steps: Array.from(panel.querySelectorAll("[data-at], [data-until]"), (element) => ({
      element,
      start: Number(element.dataset.at || 0),
      end: Number(element.dataset.until || Infinity),
    })),
  };
});
const play = productDemo.querySelector(".stage-play");
const stopDemo = productDemo.querySelector(".stop-demo");
const timeline = productDemo.querySelector(".stage-timeline");
const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
let activeIndex = 0;
let elapsed = 0;
let frame = 0;
let playbackStart = 0;
let playing = false;

function paint(time) {
  const scene = scenes[activeIndex];
  elapsed = Math.max(0, Math.min(time, scene.duration));
  for (const { element, start, end } of scene.steps) {
    element.classList.toggle("pending", elapsed < start || elapsed >= end);
  }
  productDemo.dataset.speaking = String(activeIndex === 0 && playing && elapsed < 3600);
  stopDemo.hidden = activeIndex !== 0 || elapsed >= 3600;
  timeline.value = elapsed;
  timeline.setAttribute("aria-valuetext", `${(elapsed / 1000).toFixed(1)} seconds`);
}

function updatePlayLabel() {
  const complete = elapsed === scenes[activeIndex].duration;
  const label = motion.matches
    ? (complete ? "Show start" : "Show result")
    : (playing ? "Pause" : (complete ? "Replay" : (elapsed ? "Resume" : "Play")));
  if (play.textContent !== label) play.textContent = label;
}

function pause() {
  window.cancelAnimationFrame(frame);
  playing = false;
  paint(elapsed);
  updatePlayLabel();
}

function tick(now) {
  paint(now - playbackStart);
  if (elapsed < scenes[activeIndex].duration) {
    frame = window.requestAnimationFrame(tick);
  } else {
    pause();
  }
}

function start() {
  if (elapsed === scenes[activeIndex].duration) elapsed = 0;
  playbackStart = performance.now() - elapsed;
  playing = true;
  paint(elapsed);
  updatePlayLabel();
  frame = window.requestAnimationFrame(tick);
}

function showScene(index, autoplay = true) {
  window.cancelAnimationFrame(frame);
  playing = false;
  activeIndex = index;

  scenes.forEach(({ panel }, sceneIndex) => {
    const isActive = sceneIndex === index;
    panel.hidden = !isActive;
    sceneCopies[sceneIndex].hidden = !isActive;
    tabs[sceneIndex].setAttribute("aria-selected", String(isActive));
    tabs[sceneIndex].tabIndex = isActive ? 0 : -1;
  });
  const scene = scenes[index];
  scene.panel.dataset.enhanced = "";
  timeline.max = scene.duration;
  paint(motion.matches || !autoplay ? scene.duration : 0);
  if (!motion.matches && autoplay) start();
  else updatePlayLabel();
}

productDemo.querySelector(".stage-tabs").hidden = false;
productDemo.querySelector(".stage-controls").hidden = false;
showScene(activeIndex, false);

let demoObserver;
if ("IntersectionObserver" in window) {
  demoObserver = new IntersectionObserver(([entry]) => {
    if (!entry.isIntersecting) return;
    demoObserver.disconnect();
    showScene(activeIndex);
  }, { threshold: .22 });
  demoObserver.observe(productDemo.querySelector(".stage-surface"));
}

for (const link of document.querySelectorAll("[data-open-scene]")) {
  link.addEventListener("click", (event) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    const index = Number(link.dataset.openScene);
    demoObserver?.disconnect();
    showScene(index);
    if (location.hash !== link.hash) history.pushState(null, "", link.hash);
    productDemo.scrollIntoView({ block: "start" });
    tabs[index].focus({ preventScroll: true });
  });
}

tabs.forEach((tab, index) => {
  tab.addEventListener("click", () => {
    demoObserver?.disconnect();
    showScene(index);
  });
  tab.addEventListener("keydown", (event) => {
    const nextByKey = {
      ArrowRight: (index + 1) % tabs.length,
      ArrowLeft: (index + tabs.length - 1) % tabs.length,
      Home: 0,
      End: tabs.length - 1,
    };
    const next = nextByKey[event.key];
    if (typeof next !== "number") return;
    event.preventDefault();
    demoObserver?.disconnect();
    showScene(next);
    tabs[next].focus();
  });
});

play.addEventListener("click", () => {
  demoObserver?.disconnect();
  if (motion.matches) {
    const duration = scenes[activeIndex].duration;
    paint(elapsed === duration ? 0 : duration);
    updatePlayLabel();
  } else if (playing) {
    pause();
  } else {
    start();
  }
});

stopDemo.addEventListener("click", () => {
  elapsed = scenes[activeIndex].duration;
  pause();
  play.focus({ preventScroll: true });
});

timeline.addEventListener("focus", pause);
timeline.addEventListener("input", () => {
  demoObserver?.disconnect();
  const position = Number(timeline.value);
  window.cancelAnimationFrame(frame);
  playing = false;
  paint(position);
  updatePlayLabel();
});

document.addEventListener("visibilitychange", () => {
  if (document.hidden && playing) pause();
});

if (motion.addEventListener) {
  motion.addEventListener("change", () => {
    pause();
    if (motion.matches) {
      paint(scenes[activeIndex].duration);
      updatePlayLabel();
    }
  });
}

const hero = document.querySelector(".hero");
const heroPlay = hero.querySelector(".preview-play");
const heroTime = hero.querySelector(".preview-time");
const heroWords = Array.from(hero.querySelectorAll("[data-preview-at]"), (element) => ({
  element,
  startsAt: Number(element.dataset.previewAt),
}));
const heroDuration = 7_000;
const speakingDuration = 4_000;
let heroElapsed = 0;
let heroFrame = 0;
let heroLastFrame = 0;
let heroLastPaint = 0;
let heroVisible = !("IntersectionObserver" in window);
let heroPaused = false;

function paintHero(time) {
  const spoken = Math.min(time, speakingDuration);
  const counter = `00:${String(Math.floor(spoken / 1000)).padStart(2, "0")}`;
  if (heroTime.textContent !== counter) heroTime.textContent = counter;
  for (const { element, startsAt } of heroWords) {
    element.classList.toggle("preview-pending", spoken < startsAt);
  }
  hero.style.setProperty("--preview-progress", spoken / speakingDuration);
  hero.toggleAttribute("data-preview-speaking", hero.hasAttribute("data-preview-active") && spoken < speakingDuration);
}

function tickHero(now) {
  heroElapsed = (heroElapsed + now - heroLastFrame) % heroDuration;
  heroLastFrame = now;
  if (now - heroLastPaint >= 70) {
    paintHero(heroElapsed);
    heroLastPaint = now;
  }
  heroFrame = window.requestAnimationFrame(tickHero);
}

function syncHeroPlayback() {
  const playing = heroVisible && !document.hidden && !heroPaused && !motion.matches;
  hero.toggleAttribute("data-preview-active", playing);
  hero.toggleAttribute("data-preview-paused", heroPaused);
  heroPlay.hidden = motion.matches;
  heroPlay.setAttribute("aria-label", heroPaused ? "Play the dictation preview" : "Pause the dictation preview");
  if (!playing && heroFrame) {
    window.cancelAnimationFrame(heroFrame);
    heroFrame = 0;
  } else if (playing && !heroFrame) {
    heroLastFrame = performance.now();
    heroFrame = window.requestAnimationFrame(tickHero);
  }
  paintHero(motion.matches ? speakingDuration : heroElapsed);
}

heroPlay.addEventListener("click", () => {
  heroPaused = !heroPaused;
  syncHeroPlayback();
});
document.addEventListener("visibilitychange", syncHeroPlayback);
motion.addEventListener?.("change", syncHeroPlayback);
if ("IntersectionObserver" in window) {
  const heroObserver = new IntersectionObserver(([entry]) => {
    heroVisible = entry.isIntersecting;
    syncHeroPlayback();
  });
  heroObserver.observe(hero.querySelector(".hero-preview"));
}
syncHeroPlayback();

const video = document.querySelector("#demo-video");
const playFilm = document.querySelector(".play-demo");
const chapters = Array.from(document.querySelectorAll("[data-chapter]"));

if (video && video.canPlayType("video/mp4")) {
  video.controls = false;
  playFilm.hidden = false;

  const playFrom = (time, fallback) => {
    if (playing) pause();
    video.controls = true;
    playFilm.hidden = true;
    video.currentTime = time;
    video.play().catch((error) => {
      if (error.name === "NotSupportedError") window.location.assign(fallback);
    });
  };

  document.querySelector("[data-play-film]").addEventListener("click", (event) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || video.error) return;
    playFrom(0, chapters[0].href);
  });

  playFilm.addEventListener("click", () => {
    playFrom(0, chapters[0].href);
    video.focus({ preventScroll: true });
  });

  const updateChapter = () => {
    let active = chapters[0];
    for (const chapter of chapters) {
      if (Number(chapter.dataset.chapter) <= video.currentTime) active = chapter;
    }
    for (const chapter of chapters) {
      if (chapter === active) {
        chapter.setAttribute("aria-current", "true");
      } else {
        chapter.removeAttribute("aria-current");
      }
    }
  };

  for (const chapter of chapters) {
    chapter.addEventListener("click", (event) => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || video.error) return;
      event.preventDefault();
      playFrom(Number(chapter.dataset.chapter), chapter.href);
    });
  }
  video.addEventListener("timeupdate", updateChapter);
  video.addEventListener("seeked", updateChapter);
}

const copy = document.querySelector("[data-copy]");
const status = document.querySelector("#copy-status");
if (navigator.clipboard && window.isSecureContext) {
  copy.hidden = false;
  copy.addEventListener("click", async () => {
    const code = document.getElementById(copy.dataset.copy);
    try {
      await navigator.clipboard.writeText(code.textContent);
      copy.textContent = "Copied";
      status.textContent = "Installation commands copied.";
    } catch {
      const range = document.createRange();
      range.selectNodeContents(code);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      status.textContent = "Installation commands selected. Copy them with your keyboard.";
    }
  });
}
