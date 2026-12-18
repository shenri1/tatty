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
  MOD_ALT = SDL_KMOD_ALT,
};

#include <ft2build.h>
#include FT_FREETYPE_H

enum { FONT_RENDER = FT_LOAD_RENDER };

#include FT_SYNTHESIS_H

enum { FONT_DEFAULT = FT_LOAD_DEFAULT };

#include <fontconfig/fontconfig.h>

// fontconfig names its properties with macros such as FC_FILE, which
// ImportC does not see. These small helpers hide them from the D side.

// Prepares a pattern such as "monospace:weight=bold" for searching.
static inline FcPattern *tatty_fc_pattern(const char *spec) {
    FcPattern *pattern = FcNameParse((const FcChar8 *)spec);
    if (pattern == NULL)
        return NULL;
    FcConfigSubstitute(NULL, pattern, FcMatchPattern);
    FcDefaultSubstitute(pattern);
    return pattern;
}

// Best font for patter
static inline FcPattern *tatty_fc_match(const char *spec) {
    FcPattern *pattern = tatty_fc_pattern(spec);
    if (pattern == NULL)
        return NULL;
    FcResult result;
    FcPattern *match = FcFontMatch(NULL, pattern, &result);
    FcPatternDestroy(pattern);
    return match;
}

// Every font coult stand in, best first, without useless
static inline FcFontSet *tatty_fc_sort(const char *spec) {
    FcPattern *pattern = tatty_fc_pattern(spec);
    if (pattern == NULL)
        return NULL;
    FcResult result;
    FcFontSet *set = FcFontSort(NULL, pattern, FcTrue, NULL, &result);
    FcPatternDestroy(pattern);
    return set;
}

static inline const char *tatty_fc_file(FcPattern *p) {
    FcChar8 *file = NULL;
    FcPatternGetString(p, FC_FILE, 0, &file);
    return (const char*) file;
}

static inline int tatty_fc_index(FcPattern *p) {
    int index = 0;
    FcPatternGetString(p, FC_INDEX, 0, &index);
    return index;
}

static inline int tatty_fc_has_char(FcPattern *p, unsigned int ch) {
    FcCharSet *set;
    if (FcPatternGetCharSet(p, FC_CHARSET, 0, &set) != FcResultMatch)
        return 0;
    return FcCharSetHasChar(set, ch);
}

static inline int tatty_fc_is_color(FcPattern *p) {
    FcBool color = FcFalse;
    FcPatternGetBool(p, FC_COLOR, 0, &color);
    return color;
}