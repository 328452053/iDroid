// SPDX-License-Identifier: GPL-3.0-or-later
// cc -std=c11 -Wall -Wextra -Werror test.c -lm -o /tmp/home-frame-test
#include <assert.h>
#include <stdio.h>

#include "FramePlan.h"

static void checkRate(double period) {
  const int reason = 1;
  const double t = 10;
  FramePlan p = {0};
  assert(startPlan(&p, reason, t, t + period, t, true) == 0);
  assert(!matchesUpdate(&p, t, t + period, t + 3 * period));
  assert(!matchesUpdate(&p, t, t + 2 * period, t + 3 * period));
  assert(matchesUpdate(&p, t, t + period, t + 2 * period));
  double target = t + period / 8;
  // Calls outside the flush and unpaired setters never qualify a frame.
  assert(updateDeadline(&p, t + period) == t + period && !p.sawDeadline);
  p.committing = true;
  assert(commitTime(&p, target) == target && !p.paired);
  assert(updateDeadline(&p, t) == t && !p.sawDeadline);
  assert(updateDeadline(&p, t + period) == t + period);
  assert(commitTime(&p, target) == target && p.paired);
  p.committing = false;

  double m = t + period, d = m + period;
  FramePlan next = p;
  assert(sameTime(startPlan(&next, reason, m, d, m - period / 2, true), period, period));
  assert(!next.paired && !next.committing && !next.sawDeadline);
  assert(updateDeadline(&next, d) == d);
  next.committing = true;
  assert(sameTime(updateDeadline(&next, d), m, period));
  assert(commitTime(&next, 0) == 0 && !next.paired);
  assert(isnan(commitTime(&next, NAN)) && !next.paired);
  assert(commitTime(&next, d + period) == d + period && !next.paired);
  assert(sameTime(commitTime(&next, m + period / 8), target, period));
  next.committing = false;
  assert(commitTime(&next, m) == m);
  assert(startPlan(&next, reason, d, d + period, d, false) == 0);

  // No shifting on a changed rate, missed update, new reason or bad clock.
  next = p;
  assert(startPlan(&next, reason, m, m + period / 2, m, true) == 0);
  next = p;
  assert(startPlan(&next, reason, d, d + period, d, true) == 0);
  next = p;
  assert(startPlan(&next, reason + 1, m, d, m, true) == 0);
  next = p;
  assert(startPlan(&next, reason, m, d, m + 2 * period, true) == 0);
  next = p;
  assert(startPlan(&next, reason, m, NAN, m, true) == 0);
  next = p;
  assert(startPlan(&next, reason, m, m, m, true) == 0);
  next = p;
  assert(startPlan(&next, reason, m, d, m, false) == 0);
  assert(startPlan(&next, reason, d, d + period, d, true) == 0);
}

// A rate change or a missing commit costs one unshifted update. A complete
// pair at the new rate should qualify the following frame again.
static void checkSequence(void) {
  const double slow = 1.0 / 60, fast = 1.0 / 120;
  const struct {
    double period;
    bool complete, advance;
  } frames[] = {
    {slow, true, false}, {slow, true, true},
    {fast, true, false}, {fast, false, true},
    {fast, true, false}, {fast, true, true},
    {slow, true, false}, {slow, true, true},
  };
  FramePlan p = {0};
  double model = 100;
  for (size_t i = 0; i < sizeof(frames) / sizeof(frames[0]); ++i) {
    double period = frames[i].period, deadline = model + period;
    double shift = frames[i].advance ? period : 0;
    assert(sameTime(startPlan(&p, 1, model, deadline, model, true), shift, period));
    assert(!p.committing && !p.sawDeadline && !p.paired);
    p.committing = matchesUpdate(&p, model, deadline, deadline + period);
    assert(p.committing);
    assert(sameTime(updateDeadline(&p, deadline), deadline - shift, period));
    if (frames[i].complete) {
      double target = model + period / 8;
      assert(sameTime(commitTime(&p, target), target - shift, period));
    }
    assert(p.paired == frames[i].complete);
    p.committing = false;
    model = deadline;
  }
}

int main(void) {
  checkRate(1.0 / 60);
  checkRate(1.0 / 90);
  checkRate(1.0 / 120);
  checkSequence();
  puts("Home frame timing checks passed");
}
