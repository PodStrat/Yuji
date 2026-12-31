// Each ribbon is a fan of Bézier curves sharing a narrow waist at the voice meter.
function createRibbons(canvas) {
  const context = canvas.getContext("2d");
  if (!context) return () => {};
  const { sin, cos } = Math;
  const layers = [
    { color: "#6ec399", alpha: .23, offset: -.63 },
    { color: "#147d61", alpha: .42, offset: .20 },
    { color: "#195947", alpha: .32, offset: .68 }
  ];
  let width;
  let height;
  let now = 0;
  let gradients;

  function resize() {
    width = canvas.clientWidth;
    height = canvas.clientHeight;
    const density = Math.min(window.devicePixelRatio, 2);
    canvas.width = Math.round(width * density);
    canvas.height = Math.round(height * density);
    context.setTransform(density, 0, 0, density, canvas.width / 2, canvas.height / 2);
    gradients = layers.map(({ color }) => {
      const gradient = context.createLinearGradient(0, 0, width / 2, 0);
      gradient.addColorStop(0, "#9ddac0");
      gradient.addColorStop(.48, color);
      gradient.addColorStop(.86, "#399c7b");
      gradient.addColorStop(1, color);
      return gradient;
    });
    draw(now);
  }

  function draw(time) {
    now = time;
    const half = width / 2;
    const lift = height * (width < 950 ? .265 : .32);
    const span = half;
    const count = width < 680 ? 36 : 62;
    context.clearRect(-half, -height / 2, width, height);
    for (const side of [-1, 1]) {
      context.save();
      context.scale(side, 1);
      const phase = time * 1.16 + side * .95;
      const bend = sin(phase);
      const drift = cos(phase * .71);
      const peak = .56 + .043 * drift + .045 * side;
      const turn = -side;
      for (const [layer, { offset, alpha }] of layers.entries()) {
        context.strokeStyle = gradients[layer];
        context.globalAlpha = alpha;
        context.lineWidth = layer === 2 ? .9 : 1;
        for (let i = 0; i < count; i++) {
          const f = i / (count - 1);
          const z = f * 2 - 1;
          const twist = sin(f * Math.PI + .3 * bend);
          const crest = lift * turn * (offset + z * (.52 + bend * .086) + twist * .19 * drift);
          const trough = lift * turn * (-offset * .84 - z * .58 + twist * bend * .13);
          const x = span * (peak + z * .103 + .027 * layer);
          const waist = span * (.265 + offset * .048 + z * .037 + .014 * bend);
          const y = lift * (z * .125 + .097 * bend + offset * .19 * turn);
          const slope = lift * (.12 * z + .10 * offset * turn + .018 * drift);
          context.beginPath();
          context.moveTo(0, z * 3);
          context.bezierCurveTo(waist * .6, -slope * 1.9, waist - span * .08, y - slope, waist, y);
          context.bezierCurveTo(waist + span * .08, y + slope, x - span * .11, crest, x, crest);
          context.bezierCurveTo(x + span * .17, crest, span * .90, trough, span * 1.14, trough);
          context.stroke();
        }
      }
      context.restore();
    }
  }
  resize();
  new ResizeObserver(resize).observe(canvas.parentElement);
  return draw;
}

// Keep the Finder preview, file task and saved result in sync.
const fileExamples = {
  stitch: {
    inputs: ["清晨.png", "海湾.png"], previews: ["morning", "day"], resultPreview: "stack",
    extension: "png", size: "312 KB",
    command: "把这两张图片上下拼接，合成一张长图。", receipt: "已将两张图片上下拼接为长图"
  },
  photo: {
    inputs: ["风景.png"], extension: "jpg", size: "142 KB",
    command: "把照片转成 JPG，压到 150 KB 以下。", receipt: "已另存为 JPG，大小为 142 KB"
  },
  sheet: {
    inputs: ["报名表.csv"], extension: "xlsx", size: "18 KB",
    command: "把报名表转成 Excel，保留表头和每一行内容。", receipt: "已另存为 Excel，表头和数据都保留"
  }
};
for (const sample of Object.values(fileExamples)) {
  sample.output = sample.inputs[0].split(".")[0] + " - 处理后." + sample.extension;
}

function setupFileExamples(chapter, reset) {
  const host = chapter.querySelector(".bar-host");
  const grid = chapter.querySelector(".finder-grid");
  const caption = chapter.querySelector(".demo-description");
  function choose(key) {
    const sample = fileExamples[key];
    host.dataset.example = key;
    const commaIndex = sample.command.indexOf("，");
    const clauses = commaIndex >= 0
      ? ["“" + sample.command.slice(0, commaIndex + 1), sample.command.slice(commaIndex + 1) + "”"]
      : ["“" + sample.command + "”"];
    caption.replaceChildren(...clauses.map(words => {
      const clause = document.createElement("span");
      clause.textContent = words;
      return clause;
    }));
    host.querySelector(".delivery-note span").textContent = sample.receipt;
    const files = [...sample.inputs, sample.output];
    grid.replaceChildren(...files.map((file, i) => {
      const item = document.createElement("div");
      const icon = document.createElement("i");
      icon.dataset.format = file.split(".").pop();
      const preview = file === sample.output ? sample.resultPreview : sample.previews?.[i];
      if (preview) icon.dataset.preview = preview;
      const label = document.createElement("span");
      if (file === sample.output) {
        item.className = "file-result";
        const suffix = document.createElement("b");
        suffix.textContent = "处理后." + sample.extension;
        label.append(file.split(" - ")[0] + " - ", suffix);
      } else label.textContent = file;
      item.append(icon, label);
      return item;
    }));
    reset();
  }
  return choose;
}

// FileTaskPanel.swift — render from the demo clock so replay and scrubbing share the same frames.
function createTaskPanel(host) {
  const panel = document.createElement("div");
  panel.className = "task-panel";
  panel.hidden = true;
  panel.innerHTML = `
    <div class="task-content">
      <button type="button" class="task-cancel" aria-label="取消任务" title="取消任务">
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.65 7.65l8.7 8.7M16.35 7.65l-8.7 8.7"/></svg>
      </button>
      <span class="task-document" hidden aria-hidden="true">
        <svg viewBox="0 0 24 24"><path d="M7.7 3.8h6.1l4.1 4.1v10.6a1.7 1.7 0 0 1-1.7 1.7H7.7A1.7 1.7 0 0 1 6 18.5v-13a1.7 1.7 0 0 1 1.7-1.7Zm5.7.5v3.2q0 .9.9.9h3.2"/></svg>
      </span>
      <span class="task-copy">
        <span class="task-heading"><span class="task-title"></span><span class="task-counter"></span></span>
        <span class="task-detail"></span>
      </span>
      <span class="task-ring" role="progressbar" aria-label="执行进度">
        <svg viewBox="0 0 34 34" aria-hidden="true">
          <circle cx="17" cy="17" r="15.875" stroke="white" stroke-opacity=".15"/>
          <circle cx="17" cy="17" r="15.875" class="task-arc" stroke-linecap="round"/>
        </svg>
        <svg class="task-result" viewBox="0 0 34 34" aria-hidden="true" hidden>
          <path d="M10.8 17.1 15.1 22 23.6 11.7"/>
        </svg>
        <span class="task-percent"></span>
      </span>
    </div>`;
  host.append(panel);
  const get = name => panel.querySelector(".task-" + name);
  const cancel = get("cancel"), documentIcon = get("document"), title = get("title");
  const counter = get("counter"), detail = get("detail"), ring = get("ring");
  const arc = get("arc"), percent = get("percent"), result = get("result");
  const circumference = 2 * Math.PI * 15.875;

  // SwiftUI's easeOut (0, 0, .58, 1) evaluated at a given time instead of a CSS transition.
  function opening(t) {
    if (t <= 0 || t >= 1) return t <= 0 ? 0 : 1;
    let a = 0, b = 1;
    for (let i = 0; i < 14; i++) {
      const u = (a + b) / 2;
      if (u * u * (1.74 - .74 * u) < t) a = u;
      else b = u;
    }
    const u = (a + b) / 2;
    return u * u * (3 - 2 * u);
  }

  // Only the longer Finder walkthrough includes a validation retry.
  const withRetry = !!host.closest("#files");
  const timelines = new Map();
  function timeline(sample) {
    if (timelines.has(sample)) return timelines.get(sample);
    const name = "文件处理";
    const count = sample.inputs.length + " 个文件";
    const input = sample.inputs.length > 1 ? "合并 " + count : sample.inputs[0];
    const start = withRetry ? 2700 : 1350;
    const end = start + 2850;
    const states = [];
    states.push([0, "生成脚本", "1/5 轮", count, null]);
    if (withRetry) states.push([1350, "修正脚本", "2/5 轮", count, null]);
    states.push(
      [start, name, "", input, null],
      [start + 480, name, "", input, .35],
      [start + 980, name, "", input, .72],
      [end - 790, "核对结果", "", input, .99],
      [end, name, sample.size, sample.output, 1]
    );
    timelines.set(sample, states);
    return states;
  }
  let previousStage, previousOpen, previousAngle, wasCancelled;
  return (ms, reduced, sample) => {
    if (panel.hidden !== (ms < 0)) panel.hidden = ms < 0;
    if (ms < 0) return;
    const open = reduced ? 1 : opening(ms / 230);
    if (open !== previousOpen) {
      panel.style.setProperty("--task-open", open);
      previousOpen = open;
    }
    const stage = timeline(sample).findLast(([start]) => ms >= start);
    const [, name, count, info, fraction] = stage;
    const cancelled = host.hasAttribute("data-aborted");
    const finished = cancelled || fraction === 1;
    if (stage !== previousStage || cancelled !== wasCancelled) {
      title.textContent = name;
      counter.textContent = count;
      counter.hidden = !count || cancelled;
      detail.textContent = cancelled ? "已取消" : info;
      cancel.hidden = finished;
      documentIcon.hidden = !finished;
      result.toggleAttribute("hidden", !finished);
      ring.classList.toggle("cancelled-task", cancelled);
      result.querySelector("path").setAttribute("d", cancelled ? "M11 17h12" : "M10.8 17.1 15.1 22 23.6 11.7");
      const value = Math.min(99, Math.round(100 * fraction));
      percent.textContent = finished || fraction === null ? "" : value + "%";
      arc.setAttribute("stroke-dasharray", finished ? "none" : (fraction ?? .28) * circumference + " " + circumference);
      if (cancelled || fraction === null) ring.removeAttribute("aria-valuenow");
      else ring.setAttribute("aria-valuenow", finished ? 100 : value);
      ring.setAttribute("aria-valuetext", cancelled ? "已取消" : finished ? "处理完成" : percent.textContent || "正在执行");
      previousStage = stage;
      wasCancelled = cancelled;
    }
    // FileProgressRing samples the indeterminate arc at 30 Hz and turns 300 degrees per second.
    const angle = !finished && fraction === null && !reduced ? Math.floor(ms * .03) * 10 : -90;
    if (angle !== previousAngle) {
      arc.setAttribute("transform", "rotate(" + angle + " 17 17)");
      previousAngle = angle;
    }
  };
}

// VoiceBar geometry is in Mac points. All five recording states use the same capsule.
const clamp = x => Math.max(0, Math.min(1, x));
function smooth(t) {
  const u = clamp(t);
  return u * u * (3 - 2 * u);
}

const voiceModes = {
  dictation: { color: "#75edc4", icon: "mic" },
  files: { color: "#ffc47d", icon: "file" },
  translate: { color: "#8ac7ff", icon: "language" },
  rewrite: { color: "#ffc47d", icon: "edit", prompt: "请说改写要求" },
  compose: { color: "#ffc47d", icon: "edit", prompt: "请说要写什么" }
};

// Sample at 60 Hz so seeking, replay and high refresh rates give the same bars.
// Use VoiceMeter's frequency bands, per-column delay, attack and decay.
function speechEnvelope() {
  const weights = [.24, .49, .37, .78, .55, .92, 1, .61, .85, .52, .74, .42, .23];
  const levels = weights.map(() => 0);
  const samples = [], frames = [];
  for (let i = 0; i < 300; i++) {
    const t = i / 60;
    const volume = clamp(.43 + .22 * Math.sin(t * 15) + .1 * Math.sin(t * 32) + .09 * Math.cos(t * 47));
    samples.push([volume, volume * 1.05, volume * .94, Math.max(0, volume - .14) * 1.15]);
    frames.push(weights.map((weight, j) => {
      const delay = Math.abs(j - 6) + (j < 6 ? 1 : 0);
      const sample = samples[Math.max(0, i - delay)];
      const energy = Math.max(0, sample[0] * .38 + sample[1 + j % 3] * 1.28 - .04);
      const target = weight * Math.min(1, energy * (.32 + .85 * energy));
      const tau = target > levels[j] ? .018 : .060;
      levels[j] += (target - levels[j]) * (1 - Math.exp(-1 / (60 * tau)));
      return levels[j];
    }));
  }
  return frames;
}
const speech = speechEnvelope();
const handoff = 820;
const delivery = 1260;
const arrival = delivery + 140;

function createBar(host, withTasks = false) {
  const task = withTasks ? createTaskPanel(host) : null;
  const bar = document.createElement("div");
  bar.className = "voice-bar";
  bar.innerHTML = `
    <svg class="meter" aria-hidden="true">
      <g class="columns" fill="currentColor">${'<rect width="2" rx="1"/>'.repeat(13)}</g>
      <use class="mode-icon" width="20" height="20" y="4" color="white" fill="white"/>
      <g class="progress-ring" fill="none" stroke-width="2" stroke-linecap="round">
        <circle r="9.5" stroke="white" stroke-opacity=".18"/>
        <circle class="voice-progress" r="9.5" stroke="currentColor" transform="rotate(-90)"/>
        <path class="voice-check" d="M-4.5 0 -1.5 3 4.5-3" stroke="currentColor" stroke-linejoin="round"/>
      </g>
    </svg>
    <button type="button" class="ring-cancel" hidden aria-label="正在识别文件操作，点击取消" title="取消文件操作"></button>
    <button type="button" class="cancel-input" aria-label="取消本次演示" title="取消">
      <svg viewBox="0 0 20 20" aria-hidden="true"><path d="M6.5 6.5l7 7m-7 0 7-7"/></svg>
    </button>
    <button type="button" class="finish-input" aria-label="结束录音演示" title="结束录音">
      <svg viewBox="0 0 20 20" aria-hidden="true">
        <circle cx="10" cy="10" r="9.3" fill-opacity=".09" stroke="currentColor" stroke-width="1.4"/>
        <rect x="6.25" y="6.25" width="7.5" height="7.5" rx="1.6"/>
      </svg>
    </button>`;
  host.append(bar);
  const meter = bar.querySelector(".meter");
  const columns = [...meter.querySelectorAll(".columns rect")];
  const icon = bar.querySelector(".mode-icon");
  const ring = bar.querySelector(".progress-ring");
  const arc = bar.querySelector(".voice-progress");
  const check = bar.querySelector(".voice-check");
  const finish = bar.querySelector(".finish-input");
  const cancel = bar.querySelector(".cancel-input");
  const ringCancel = bar.querySelector(".ring-cancel");
  const metrics = getComputedStyle(host);
  const recordWidth = Number(metrics.getPropertyValue("--record-width"));
  const recordHeight = Number(metrics.getPropertyValue("--record-height"));
  let mode, lastWidth;

  function setMode(next) {
    mode = next;
    bar.style.setProperty("--tint", next.color);
    icon.setAttribute("href", "#voice-" + next.icon);
    bar.title = next.prompt || "";
    cancel.setAttribute("aria-label", next.prompt ? next.prompt + "，取消本次演示" : "取消本次演示");
  }

  function resize(width) {
    if (lastWidth === width) return;
    lastWidth = width;
    bar.style.setProperty("--bar-width", width);
    meter.setAttribute("viewBox", `0 0 ${width} ${recordHeight}`);
    icon.setAttribute("x", width / 2 - 10);
    ring.setAttribute("transform", `translate(${width / 2} ${recordHeight / 2})`);
  }

  function drawProgress(t, fold, file, reduced, deliveryMs) {
    // VoiceJourney stops at the confirmed stage. A file command hands off
    // directly to the task panel, without a premature completion check.
    const scale = deliveryMs / delivery;
    const arrivalMs = deliveryMs + Math.round(140 * scale);
    const position = .55 * smooth((t - 210 * scale) / (240 * scale))
      + .10 * smooth((t - 510 * scale) / (240 * scale))
      + (file ? 0 : .23 * smooth((t - 940 * scale) / (240 * scale)));
    const start = Math.max(.08, position);
    const progress = file ? start : start + (1 - start) * smooth((t - deliveryMs) / (140 * scale));
    ring.style.opacity = smooth((fold - .25) / .55);
    arc.setAttribute("stroke-dasharray", (2 * Math.PI * 9.5 * progress) + " 60");
    const age = t - arrivalMs;
    const rise = smooth(age / 110), settle = smooth((age - 110) / 110);
    const scaleCheck = reduced ? 1 : .35 + .81 * rise - .16 * settle;
    check.setAttribute("transform", "scale(" + scaleCheck + ")");
    check.style.opacity = file ? 0 : smooth(age / 60);
  }

  function drawMeter(elapsed, listening) {
    const levels = speech[Math.floor(elapsed * .06) % speech.length];
    const live = clamp(3 * listening - 2);
    const center = lastWidth / 2;
    const step = 3.5 - .5 * listening;
    columns.forEach((column, i) => {
      const offset = i - 6;
      const opacity = Math.min(1, .74 + levels[i] - .045 * Math.abs(offset));
      column.style.opacity = offset === 0 || Math.abs(offset) > 5 ? 0 : live * opacity;
      if (!live) return;
      const x = center + offset * step + Math.sign(offset) * 10 * listening;
      const height = 2 + levels[i] * 16 * live;
      column.setAttribute("x", x - 1);
      column.setAttribute("y", (recordHeight - height) / 2);
      column.setAttribute("height", height);
    });
  }

  return (name, elapsed, listen, reduced = false, deliveryMs = delivery) => {
    const next = voiceModes[name];
    if (next && mode !== next) setMode(next);
    const file = name === "files";
    const t = elapsed - listen;
    task?.(file ? t - handoff : -1, reduced, fileExamples[host.dataset.example || "stitch"]);
    const arrivalMs = deliveryMs + Math.round(140 * deliveryMs / delivery);
    const end = file ? handoff : arrivalMs + 440;
    bar.hidden = !next || elapsed < 0 || t >= end + 100;
    if (bar.hidden) return;

    const remaining = reduced ? 0 : (1 - clamp(elapsed / 160)) ** 3;
    const fold = smooth(t / 240);
    const listening = 1 - fold;
    resize(recordHeight + (recordWidth - recordHeight) * listening);
    bar.style.opacity = (1 - .75 * remaining) * (1 - clamp((t - end) / 100));
    bar.style.transform = remaining ? `translateY(${remaining * 10.71}%) scale(${1 - .06 * remaining})` : "";

    cancel.disabled = finish.disabled = t >= 0;
    cancel.style.opacity = finish.style.opacity = clamp(4 * listening - 3);
    ringCancel.hidden = !file || t < 0 || t >= handoff;
    icon.style.opacity = clamp(2 * listening - 1 - fold);
    drawMeter(Math.min(elapsed, listen), listening);
    drawProgress(t, fold, file, reduced, deliveryMs);
  };
}

// The same voice task rewrites the selection or drafts text at an empty caret.
function setupTextTask(chapter, reset) {
  const demo = chapter;
  const speaker = demo.querySelector(".demo-description");
  const original = demo.querySelector(".original");
  const final = demo.querySelector(".draft-result");
  const outcome = demo.querySelector(".delivery-note span");
  const steps = [...demo.querySelectorAll(".step span")];
  const selection = {
    prompt: speaker.textContent,
    result: final.textContent,
    notice: outcome.textContent,
    steps: steps.map(step => step.textContent)
  };
  const draft = {
    prompt: "“写条通知，周三下午两点在会议室开会。”",
    result: "请大家周三下午两点到会议室开会。",
    notice: "已写入草稿",
    steps: ["说出要求", "起草", "写入草稿"]
  };
  return task => {
    const compose = task === "compose";
    const example = compose ? draft : selection;
    demo.dataset.task = task;
    speaker.textContent = example.prompt;
    original.querySelector(".selection").hidden = compose;
    original.querySelector(".caret").hidden = !compose;
    final.textContent = example.result;
    outcome.textContent = example.notice;
    steps.forEach((step, i) => step.textContent = example.steps[i]);
    reset();
  };
}

// These examples illustrate open-ended requests, not a list of commands.
function setupExamples(chapter, demo, reset) {
  if (chapter.id === "files") {
    const choose = setupFileExamples(demo, reset);
    const picker = chapter.querySelector(".task-examples");
    const examples = [["stitch", "拼接图片"], ["photo", "压缩图片"], ["sheet", "转换表格"]];
    let index = 0;
    function select(i) {
      index = (i + examples.length) % examples.length;
      const [key, label] = examples[index];
      picker.querySelector("strong").textContent = label;
      choose(key);
    }
    picker.hidden = false;
    picker.querySelector(".previous").addEventListener("click", () => select(index - 1));
    picker.querySelector(".next").addEventListener("click", () => select(index + 1));
    document.querySelector('.lines a[href="#files"]').addEventListener("click", () => select(0));
  } else if (chapter.id === "rewrite") {
    const choose = setupTextTask(demo, reset);
    const picker = chapter.querySelector(".text-modes");
    picker.hidden = false;
    for (const button of picker.children) {
      button.addEventListener("click", () => {
        for (const item of picker.children) item.setAttribute("aria-pressed", String(item === button));
        choose(button.dataset.task);
      });
    }
  }
}

// One clock per demo: seeking, pausing, tab changes and off-screen time all share
// the same playhead. With reduced motion the buttons select still frames.
function playback(element, motion, duration, render, onEnd) {
  let position = 0, visible = false, paused = false, last, frame;
  const running = () => visible && !paused && !document.hidden && !motion.matches && position < duration;
  function tick(now) {
    position = Math.min(duration, position + (last ? Math.min(100, now - last) : 0));
    last = now;
    render(position);
    if (position < duration) frame = requestAnimationFrame(tick);
    else if (!onEnd?.()) sync();
  }

  function sync() {
    cancelAnimationFrame(frame);
    last = 0;
    const done = position >= duration;
    element.toggleAttribute("data-playing", running());
    element.toggleAttribute("data-ended", done);
    element.toggleAttribute("data-paused", paused);
    render(position);
    if (running()) frame = requestAnimationFrame(tick);
  }

  function seek(ms, toPause = false, length = duration) {
    duration = length;
    position = Math.min(ms, length);
    paused = toPause;
    sync();
  }

  document.addEventListener("visibilitychange", sync);
  new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting && entry.intersectionRatio >= .28;
    sync();
  }, { threshold: [0, .28] }).observe(element);
  return seek;
}

function createVoiceDemo(motion) {
  const show = document.querySelector(".voice-show");
  const choices = show.querySelector(".modes");
  const modes = [...choices.querySelectorAll("button")];
  const examples = [...show.querySelectorAll(".example")];
  const controls = show.querySelector(".hero-controls");
  const clip = show.querySelector(".clip-sample");
  const cancelled = show.querySelector(".cancelled");
  const drawWave = createRibbons(show.querySelector(".ribbons"));
  const host = show.querySelector(".bar-host");
  const drawBar = createBar(host, true);
  choices.style.setProperty("--mode-count", modes.length);
  let index, name, listen, result, duration, automatic = true, wave = 0, last, lastWave = -100, stopped = false;
  function render(ms) {
    if (!ms) {
      stopped = false;
      cancelled.hidden = true;
    }
    const still = motion.matches;
    // Dragging focus between modes should never restart the decorative wave.
    if (ms > last && !still) wave += Math.min(ms - last, 100);
    last = ms;
    // Redraw the wider, decorative canvas at 30 fps. Keep the bar at display rate.
    if (still || wave - lastWave >= 1000 / 30 - 1) {
      drawWave(still ? 1.4 : wave / 1000);
      lastWave = wave;
    }
    modes[index].style.setProperty("--fraction", still ? 1 : ms / duration);
    const aborted = host.hasAttribute("data-aborted");
    if (aborted && ms === duration) {
      stopped = true;
      cancelled.hidden = false;
    }
    const ready = !aborted && (still || ms >= result);
    show.toggleAttribute("data-result", ready && !stopped);
    const idle = !stopped && (still || (!automatic && ms === duration));
    clip.hidden = name !== "clipboard";
    const file = name === "files";
    const barDelivery = name === "dictation" ? 720 : delivery;
    const time = stopped ? -1 : idle ? (file ? result : 1050) : ms;
    drawBar(name, time, listen, still, barDelivery);
    if (host.inert !== (still || stopped)) host.inert = still || stopped;
  }
  const seek = playback(show, motion, 1, render, () => {
    if (!automatic) return false;
    select((index + 1) % modes.length);
    return true;
  });

  function select(i) {
    host.removeAttribute("data-aborted");
    index = i;
    name = examples[i].dataset.name;
    show.dataset.mode = name;
    listen = name === "dictation" ? 2400 : 2600;
    const barDelivery = name === "dictation" ? 720 : delivery;
    result = name === "files" ? listen + handoff + 4200
      : name === "clipboard" ? 2300 : listen + barDelivery;
    duration = result + 3000;
    cancelled.hidden = true;
    stopped = false;
    choices.style.setProperty("--mode", i);
    modes.forEach((button, j) => {
      button.setAttribute("aria-pressed", String(j === i));
    });
    for (const example of examples) {
      const active = example.dataset.name === name;
      example.toggleAttribute("data-active", active);
      example.inert = !active;
      example.setAttribute("aria-hidden", String(!active));
    }
    seek(0, false, duration);
  }
  examples.forEach(example => { example.hidden = false; });
  modes.forEach((button, i) => {
    button.addEventListener("click", () => {
      automatic = false;
      select(i);
    });
  });
  show.addEventListener("click", event => {
    if (event.target.closest(".finish-input")) {
      seek(listen);
    } else if (event.target.closest(".task-cancel")) {
      automatic = false;
      host.setAttribute("data-aborted", "");
      seek(result);
    } else if (event.target.closest(".cancel-input, .ring-cancel")) {
      automatic = false;
      cancelled.hidden = false;
      stopped = true;
      seek(duration);
    }
  });
  motion.addEventListener("change", () => select(index));
  controls.hidden = false;
  select(0);
}

function createChapter(demo, motion) {
  const name = demo.dataset.task || demo.closest(".chapter").id;
  const controls = demo.querySelector(".step-list");
  const steps = [...controls.querySelectorAll(".step")];
  const lengths = demo.dataset.durations.split(",").map(Number);
  const starts = [0, lengths[0], lengths[0] + lengths[1]];
  const duration = starts[2] + lengths[2];
  const host = demo.querySelector(".bar-host");
  const bar = host && createBar(host, name === "files");
  const listen = name === "files" ? lengths[0] - handoff : lengths[0];
  let step, cancelled = false;
  const seek = playback(demo, motion, duration, ms => {
    if (ms === 0) {
      cancelled = false;
      host?.removeAttribute("data-aborted");
    }
    const aborted = host?.hasAttribute("data-aborted");
    if (aborted && ms === duration) cancelled = true;
    demo.toggleAttribute("data-cancelled", cancelled);
    const next = cancelled || aborted ? 0 : ms < starts[1] ? 0 : ms < starts[2] ? 1 : 2;
    if (step !== next) {
      step = next;
      demo.dataset.step = step;
      steps.forEach((button, i) => button.setAttribute("aria-pressed", String(i === step)));
    }
    const progress = (motion.matches || cancelled) ? 1 : (ms - starts[step]) / lengths[step];
    steps[step].style.setProperty("--fraction", clamp(progress));
    if (bar) {
      const deliveryMs = name === "files" ? delivery : lengths[1];
      const delivered = name === "files" ? ms === duration
        : ms >= starts[2] + (deliveryMs < 1000 ? 520 : 760);
      demo.toggleAttribute("data-delivered", !cancelled && !aborted && delivered);
      const time = cancelled ? -1 : ms;
      bar(demo.dataset.task || name, time, listen, motion.matches, deliveryMs);
      const inactive = motion.matches || cancelled || ms === duration;
      if (host.inert !== inactive) host.inert = inactive;
    }
  });
  function selectStep(i) {
    cancelled = false;
    host?.removeAttribute("data-aborted");
    // Show the full selected state when the visitor pauses on an individual step.
    const offset = [Math.min(1100, lengths[0] * .6), name === "files" ? lengths[1] - 1650 : lengths[1] * .5, 1050][i];
    seek(i === 2 && name === "files" ? duration : starts[i] + offset, true);
  }
  // The first step replays the sequence. Other steps hold the chosen frame for comparison.
  steps.forEach((button, i) => button.addEventListener("click", () => {
    if (i === 0 && !motion.matches) seek(0);
    else selectStep(i);
  }));
  host?.addEventListener("click", event => {
    if (event.target.closest(".finish-input")) seek(listen);
    else if (event.target.closest(".task-cancel")) {
      host.setAttribute("data-aborted", "");
      seek(starts[2]);
    } else if (event.target.closest(".cancel-input, .ring-cancel")) {
      cancelled = true;
      seek(duration);
    }
  });
  function reset() {
    if (motion.matches) selectStep(name === "clipboard" ? 1 : 2);
    else seek(0);
  }
  reset();
  motion.addEventListener("change", reset);
  return reset;
}

function startSite() {
  if (!("IntersectionObserver" in window) || !("ResizeObserver" in window)) return;
  // Without the layout rules the canvas would size itself from its own pixel buffer.
  if (getComputedStyle(document.querySelector(".ribbons")).position !== "absolute") return;

  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const chapters = [...document.querySelectorAll(".chapter")];
  // Only animate navigation from a link, never scroll through the whole page on load.
  document.addEventListener("click", event => {
    if (!event.target.closest('a[href^="#"]')) return;
    document.documentElement.classList.add("link-scroll");
    requestAnimationFrame(() => document.documentElement.classList.remove("link-scroll"));
  });

  document.body.classList.add("enhanced");
  createVoiceDemo(motion);
  const entrance = new IntersectionObserver(entries => {
    for (const { isIntersecting, target } of entries) {
      if (!isIntersecting) continue;
      target.classList.remove("entering");
      entrance.unobserve(target);
    }
  }, { rootMargin: "0px 0px -6%" });
  for (const section of [...chapters, document.querySelector(".install")]) {
    if (section.getBoundingClientRect().top > innerHeight) {
      section.classList.add("entering");
      entrance.observe(section);
    }
  }

  for (const chapter of chapters) {
    const demo = chapter.querySelector(".demo");
    setupExamples(chapter, demo, createChapter(demo, motion));
  }
}

// WebKit can run a deferred script before the stylesheet has finished loading.
const stylesheet = document.querySelector('link[rel="stylesheet"]');
if (stylesheet.sheet) startSite();
else stylesheet.addEventListener("load", startSite, { once: true });
