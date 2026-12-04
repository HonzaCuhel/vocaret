const productDemo = document.querySelector("[data-product-demo]");
const tabs = Array.from(productDemo.querySelectorAll('[role="tab"]'));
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

function showScene(index) {
  window.cancelAnimationFrame(frame);
  playing = false;
  activeIndex = index;

  scenes.forEach(({ panel }, sceneIndex) => {
    const isActive = sceneIndex === index;
    panel.hidden = !isActive;
    tabs[sceneIndex].setAttribute("aria-selected", String(isActive));
    tabs[sceneIndex].tabIndex = isActive ? 0 : -1;
  });
  const scene = scenes[index];
  scene.panel.dataset.enhanced = "";
  timeline.max = scene.duration;
  paint(motion.matches ? scene.duration : 0);
  if (motion.matches) updatePlayLabel();
  else start();
}

productDemo.querySelector(".stage-tabs").hidden = false;
productDemo.querySelector(".stage-controls").hidden = false;
showScene(activeIndex);

tabs.forEach((tab, index) => {
  tab.addEventListener("click", () => showScene(index));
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
    showScene(next);
    tabs[next].focus();
  });
});

play.addEventListener("click", () => {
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
