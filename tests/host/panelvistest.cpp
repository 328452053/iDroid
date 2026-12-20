// SPDX-License-Identifier: GPL-3.0-or-later

// Host unit test for panel attachment visibility tracking (hostlink::panel_visible /
// wait_panel_visible) backed by the shared memory arena.
#include <pthread.h>
#include <unistd.h>

#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>

#include "../../kernel/hostlink.h"
#include "../../kernel/shm.h"
#include "../../kernel/signals.h"

namespace idroid {
void logf(const char*, ...) {}
[[noreturn]] void fatal(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
  abort();
}
int create_host_thread(pthread_t* t, const pthread_attr_t* a, void* (*fn)(void*), void* arg) {
  return pthread_create(t, a, fn, arg);
}
bool guest_signal_has_pending(ThreadHost* th) { return th && th->pending_sigs != 0; }
}  // namespace idroid

static int fail(const char* what) {
  fprintf(stderr, "panelvistest: FAIL: %s\n", what);
  return 1;
}

struct WaitArgs {
  uint32_t seen_gen;
  int timeout_ms;
  bool ok;
  bool vis;
  uint32_t gen;
};

static void* waiter_thread(void* arg) {
  auto* a = static_cast<WaitArgs*>(arg);
  a->ok = idroid::hostlink::wait_panel_visible(a->seen_gen, a->timeout_ms, &a->vis, &a->gen);
  return nullptr;
}

int main() {
  idroid::shm::init();
  idroid::hostlink::init_panel_visibility();

  uint32_t gen = 0;
  // Starts visible at boot (gen 1) before any panel client connects.
  if (!idroid::hostlink::panel_visible(&gen) || gen != 1)
    return fail("initial state not visible gen=1");

  // Waiting with seen=0 returns immediately with the initial visible state.
  bool vis = false;
  uint32_t wgen = 0;
  if (!idroid::hostlink::wait_panel_visible(0, 0, &vis, &wgen) || !vis || wgen != 1)
    return fail("seen=0 did not return initial visible state");

  // Waiting with seen=1 times out cleanly when nothing changes.
  if (idroid::hostlink::wait_panel_visible(1, 20, &vis, &wgen))
    return fail("seen=1 unexpectedly woke without a transition");

  // First and second clients connect: stays visible, generation unchanged.
  idroid::hostlink::panel_client_connected();
  idroid::hostlink::panel_client_connected();
  if (!idroid::hostlink::panel_visible(&gen) || gen != 1)
    return fail("connecting clients changed visible state");

  // One client leaves while another remains: still visible.
  idroid::hostlink::panel_client_disconnected();
  if (!idroid::hostlink::panel_visible(&gen) || gen != 1)
    return fail("partial disconnect hid panel");

  // Spawn a waiter before the last client disconnects; verify it wakes with visible=false.
  WaitArgs w1{1, 2000, false, true, 0};
  pthread_t t1;
  if (pthread_create(&t1, nullptr, waiter_thread, &w1) != 0) return fail("pthread_create t1");
  usleep(20000);
  idroid::hostlink::panel_client_disconnected();
  pthread_join(t1, nullptr);
  if (!w1.ok || w1.vis || w1.gen != 2) return fail("last disconnect did not wake waiter with hidden");
  if (idroid::hostlink::panel_visible(&gen) || gen != 2) return fail("state not hidden gen=2");

  // Duplicate disconnect does not underflow or bump generation.
  idroid::hostlink::panel_client_disconnected();
  if (idroid::hostlink::panel_visible(&gen) || gen != 2) return fail("extra disconnect corrupted state");

  // Spawn a waiter before a client reconnects; verify it wakes with visible=true.
  WaitArgs w2{2, 2000, false, false, 0};
  pthread_t t2;
  if (pthread_create(&t2, nullptr, waiter_thread, &w2) != 0) return fail("pthread_create t2");
  usleep(20000);
  idroid::hostlink::panel_client_connected();
  pthread_join(t2, nullptr);
  if (!w2.ok || !w2.vis || w2.gen != 3) return fail("reconnect did not wake waiter with visible");
  if (!idroid::hostlink::panel_visible(&gen) || gen != 3) return fail("state not visible gen=3");

  printf("panelvistest: done\n");
  return 0;
}
