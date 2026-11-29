// The loop keeps turning past any fixed iteration ceiling: a chain of 1100 timers,
// each created by the last, runs to the end. Ported from
// tests/node-compat/cases/21-long-running-loop.js, whose setImmediate chain is a
// timer chain here (Chrome clamps nested timers to 4 ms, so it stays at 1100 turns).
// That clamp makes it the suite's slowest case (4.4 s alone), and it stays: the turns
// are the point, past 1024 (eventloop.run_until_idle's default ceiling). A chain through
// fetch or XHR completions would dodge the clamp, but would test the network too.
// web-oracle: slow
const N = 1100;
let count = 0;
function tick() {
  count++;
  if (count < N) setTimeout(tick, 0);
  else print('done ' + count);
}
setTimeout(tick, 0);
