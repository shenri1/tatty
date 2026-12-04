// ImportC does not define the feature-test macros that glibc uses to hide
// declarations such as setenv behind them. Default source also enables the
// POSIX.1-2008 declarations for the rest of the C imports.
#define _DEFAULT_SOURCE 1

#include <stddef.h>

static inline int tatty_mul_ovf(size_t a, size_t b, size_t *r) { 
  if (a != 0 && b > (size_t)-1 / a) return 1;
  *r = a * b;

  return 0;
}
 
static inline int tatty_add_ovf(size_t a, size_t b, size_t *r) {
  if (b > (size_t)-1 - a) return 1;
  *r = a + b;

  return 0;
}

static inline int tatty_clz(unsigned int x) { 
  int n = 0;
  for (unsigned int m = 0x80000000u; m  && !(x & m); m >>=1) n++;

  return n;
}                                                                                                                                                              

#define __builtin_mul_overflow(a, b, r) tatty_mul_ovf(a, b, r)
#define __builtin_add_overflow(a, b, r) tatty_add_ovf(a, b, r)
#define __builtin_clz(x) tatty_clz(x)

#include <SDL3/SDL.h>
#include <GL/glcorearb.h>


// ImportC does not translate function-like macros, such as SDL's window
// flags. We copy the ones we use into an enum, which D can see.
enum {
  WINDOW_OPENGL      = SDL_WINDOW_OPENGL,
  WINDOW_RESIZABLE   = SDL_WINDOW_RESIZABLE,
  WINDOW_HIGH_DPI    = SDL_WINDOW_HIGH_PIXEL_DENSITY,
};
                                                                                                                                                                          
#include <pty.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <poll.h>
#include <stdlib.h>

static inline void tatty_reset_signals(void){
  const int signals[] = { SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM,
                          SIGCHLD, SIGTSTP, SIGTTIN, SIGTTOU};
  for (int i = 0; i < (int)(sizeof signals / sizeof signals[0]); i++)
    signal(signals[i], SIG_DFL);

  sigset_t none;
  sigemptyset(&none);
  sigprocmask(SIG_SETMASK, &none, NULL);
}

enum {
  MOD_CTRL = SDL_KMOD_CTRL,
  MOD_SHIFT = SDL_KMOD_SHIFT,
};

#include <ft2build.h>
#include FT_FREETYPE_H

enum { FONT_RENDER = FT_LOAD_RENDER };

#include FT_SYNTHESIS_H

enum { FONT_DEFAULT = FT_LOAD_DEFAULT };
