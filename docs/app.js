const video = document.querySelector("#demo-video");
const playDemo = document.querySelector(".play-demo");
const chapters = [...document.querySelectorAll("[data-chapter]")];
const notes = document.querySelector(".workflow-notes");
const workflows = [...notes.querySelectorAll("[data-workflow]")];

const sampleButton = document.querySelector(".sample-button");
const sampleText = document.querySelector("#sample-text");
sampleButton.hidden = false;
sampleButton.addEventListener("click", () => {
  const inserting = sampleText.hidden;
  sampleText.hidden = !inserting;
  sampleButton.setAttribute("aria-expanded", String(inserting));
  sampleButton.textContent = inserting ? "Reset sample" : "Insert sample text";
});

if (video?.canPlayType("video/mp4")) {
  video.controls = false;
  playDemo.hidden = false;

  const playFrom = (time, fallback) => {
    video.controls = true;
    playDemo.hidden = true;
    video.currentTime = time;
    video.play().catch((error) => {
      if (error.name === "NotSupportedError") window.location.assign(fallback);
    });
  };

  playDemo.addEventListener("click", () => {
    playFrom(0, chapters[0].href);
    video.focus({ preventScroll: true });
  });

  const updateChapter = () => {
    let active = chapters[0];
    for (const chapter of chapters) {
      if (Number(chapter.dataset.chapter) <= video.currentTime) active = chapter;
    }
    if (!notes.contains(document.activeElement)) {
      for (const workflow of workflows) {
        workflow.hidden = workflow.dataset.workflow !== active.dataset.chapter;
      }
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
  updateChapter();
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
