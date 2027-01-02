import { Julia } from './life.worker.mjs';

const width = 96, height = 64, scale = 8;
const canvas = document.getElementById('world');
canvas.width = width * scale;
canvas.height = height * scale;
const context = canvas.getContext('2d');
const status = document.getElementById('status');
const julia = new Julia({}, { keep: true });

let cells = new Uint8Array(width * height);
let generation = 0, running = false, seconds = 0;

const draw = () => {
  context.fillStyle = '#fff';
  context.fillRect(0, 0, canvas.width, canvas.height);
  context.fillStyle = '#222';
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++)
      if (cells[y * width + x]) context.fillRect(x * scale, y * scale, scale - 1, scale - 1);
};

const step = async () => {
  const next = new Uint8Array(cells.length);
  const stepped = await julia.step_(next, cells, width, height);
  cells = next;
  generation++;
  const { value: alive } = await julia.population(cells, cells.length);
  seconds = stepped.seconds;
  draw();
  status.textContent = `generation ${generation}, ${alive} alive; a step ran in WebAssembly, in a worker, in ${(1000 * seconds).toFixed(2)} ms`;
};

const loop = async () => {
  while (running) {
    await step();
    await new Promise(requestAnimationFrame);
  }
};

const show = (action) => async () => {
  try {
    await action();
  } catch (e) {
    running = false;
    status.textContent = 'ERROR: ' + e.message;
  }
};

document.getElementById('run').onclick = show(async (event) => {
  running = !running;
  document.getElementById('run').textContent = running ? 'Pause' : 'Run';
  if (running) await loop();
});
document.getElementById('step').onclick = show(step);
document.getElementById('random').onclick = () => {
  cells = cells.map(() => (Math.random() < 0.3 ? 1 : 0));
  generation = 0;
  draw();
  status.textContent = 'a random world';
};
document.getElementById('clear').onclick = () => {
  cells.fill(0);
  generation = 0;
  draw();
  status.textContent = 'click the world to draw on it';
};
canvas.onclick = (event) => {
  const box = canvas.getBoundingClientRect();
  const x = Math.floor((event.clientX - box.left) / box.width * width);
  const y = Math.floor((event.clientY - box.top) / box.height * height);
  cells[y * width + x] ^= 1;
  draw();
};

document.getElementById('random').onclick();
