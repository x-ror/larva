// A page's loop keeps turning past any fixed count: a chain of 1100 timers, each
// created by the last, runs to the end. What this pins is the page drive (eval's
// page_tick loop, which `lava run` goes through) having no turn ceiling: bounding it at
// 1024 turns fails this case and no other (measured: the whole web suite under that
// mutant). It does NOT pin eventloop.run_until_idle's 1024-turn ceiling, which no page
// reaches (removing that ceiling fails nothing here). Chrome clamps nested timers to
// 4 ms, so the 1100 turns cost real time: the suite's slowest case (4.4 s alone). A chain
// through fetch or XHR completions would dodge the clamp, but would test the network too.
// web-oracle: slow
const N = 1100;
let count = 0;
function tick() {
  count++;
  if (count < N) setTimeout(tick, 0);
  else print('done ' + count);
}
setTimeout(tick, 0);
