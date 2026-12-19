// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <math.h>
#include <stdbool.h>

// UIKit and Core Animation use the same monotonic clock, in seconds. Learn
// the cadence from a complete update on the same display before advancing
// its successor. A stale plan cannot carry over to a different refresh rate.
typedef struct {
  double model, deadline, shift;
  int reason;
  bool committing, sawDeadline, paired;
} FramePlan;

static inline bool sameTime(double a, double b, double period) {
  // Allow for timestamp rounding, well below a frame at any refresh rate.
  return isfinite(period) && period > 0 && fabs(a - b) < period / 1024;
}

// Core Animation starts a frame before UIUpdateLink can identify it. Only
// predict the immediate successor of a frame whose two setters we observed.
static inline double startPlan(FramePlan *p, int reason, double model, double deadline,
                               double now, bool dragging) {
  double period = deadline - model;
  bool advance = dragging && p->paired && p->reason == reason && model > period &&
                 sameTime(period, p->deadline - p->model, period) &&
                 fabs(model - p->deadline) < period / 2 && fabs(now - model) < period;
  *p = (FramePlan){.model = model, .deadline = deadline, .reason = reason,
                   .shift = advance ? period : 0};
  return p->shift;
}

static inline bool matchesUpdate(const FramePlan *p, double model, double deadline,
                                 double presentation) {
  // UIKit estimates presentation one more period beyond the deadline.
  double period = p->deadline - p->model;
  return sameTime(p->model, model, period) && sameTime(p->deadline, deadline, period) &&
         fabs(presentation - deadline - period) < period / 20;
}

static inline double updateDeadline(FramePlan *p, double value) {
  if (!p->committing) return value;
  p->sawDeadline = sameTime(value, p->deadline, p->deadline - p->model);
  return value - (p->sawDeadline ? p->shift : 0);
}

static inline double commitTime(FramePlan *p, double value) {
  if (!p->committing || !p->sawDeadline || !(value >= p->model && value <= p->deadline))
    return value;
  p->paired = true;
  return value - p->shift;
}
