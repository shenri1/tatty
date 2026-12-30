// ImportC does not define the feature-test macros that glibc uses to hide
// declarations such as setenv behind them. Default source also enables the
// POSIX.1-2008 declarations for the rest of the C imports.
#define _DEFAULT_SOURCE 1

#include <stddef.h>

static inline int tatty_mul_ovf(size_t a, size_t b, size_t *r) {
  if (a != 0 && b > (size_t)-1 / a)
    return 1;
  *r = a * b;

  return 0;
}

static inline int tatty_add_ovf(size_t a, size_t b, size_t *r) {
  if (b > (size_t)-1 - a)
    return 1;
  *r = a + b;

  return 0;
}

static inline int tatty_clz(unsigned int x) {
  int n = 0;
  for (unsigned int m = 0x80000000u; m && !(x & m); m >>= 1)
    n++;

  return n;
}

#define __builtin_mul_overflow(a, b, r) tatty_mul_ovf(a, b, r)
#define __builtin_add_overflow(a, b, r) tatty_add_ovf(a, b, r)
#define __builtin_clz(x) tatty_clz(x)

#include <GL/glcorearb.h>
#include <SDL3/SDL.h>

// ImportC does not translate function-like macros, such as SDL's window
// flags. We copy the ones we use into an enum, which D can see.
enum {
  WINDOW_OPENGL = SDL_WINDOW_OPENGL,
  WINDOW_RESIZABLE = SDL_WINDOW_RESIZABLE,
  WINDOW_HIGH_DPI = SDL_WINDOW_HIGH_PIXEL_DENSITY,
};

#include <fcntl.h>
#include <poll.h>
#include <pty.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>

static inline void tatty_reset_signals(void) {
  const int signals[] = {SIGHUP,  SIGINT,  SIGQUIT, SIGPIPE, SIGTERM,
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
  return (const char *)file;
}

static inline int tatty_fc_index(FcPattern *p) {
  int index = 0;
  FcPatternGetInteger(p, FC_INDEX, 0, &index);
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

#include <hb-ft.h>
#include <hb.h>

enum {
  FONT_COLOR = FT_LOAD_COLOR,
  FONT_HAS_COLOR = FT_FACE_FLAG_COLOR,
  FONT_IS_SCALABLE = FT_FACE_FLAG_SCALABLE,
};

enum {
  MOD_GUI = SDL_KMOD_GUI,
  WINDOW_TRANSPARENT = SDL_WINDOW_TRANSPARENT,
};

extern char **environ;

static inline int tatty_spawn_detached(const char *path, char *const argv[]) {
  size_t n = 0;
  while (environ[n] != NULL)
    n++;
  char **env = malloc((n + 1) * sizeof(char *));
  if (env == NULL)
    return 0;
  size_t k = 0;
  for (size_t i = 0; i < n; i++)
    if (strncmp(environ[i], "XDG_ACTIVATION_TOKEN=", 21) != 0 &&
        strncmp(environ[i], "DESKTOP_STARTUP_ID=", 19) != 0)
      env[k++] = environ[i];
  env[k] = NULL;

  pid_t child = fork();
  if (child == 0) {
    setsid(); // a session of its own
    if (fork() == 0) {
      tatty_reset_signals();
      execve(path, argv, env);
    }
    _exit(0);
  }
  free(env);
  if (child < 0)
    return 0;
  int status;
  waitpid(child, &status, 0);
  return 1;
}

#include <dbus/dbus.h>

static inline DBusConnection *tatty_session_bus(void) {
  DBusError error;
  dbus_error_init(&error);
  DBusConnection *bus = dbus_bus_get(DBUS_BUS_SESSION, &error);
  if (dbus_error_is_set(&error)) {
    dbus_error_free(&error);
    return NULL;
  }
  dbus_connection_set_exit_on_disconnect(bus, FALSE);
  return bus;
}

static inline int tatty_notify(DBusConnection *bus, const char *app,
                               const char *entry, const char *title,
                               const char *body, unsigned char urgency) {
  DBusMessage *m = dbus_message_new_method_call(
      "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
      "org.freedesktop.Notifications", "Notify");
  if (m == NULL)
    return 0;
  dbus_message_set_no_reply(m, TRUE);

  DBusMessageIter args, array, entryIter, variant;
  dbus_uint32_t replaces = 0;
  dbus_int32_t timeout = -1; // the service decides
  const char *icon = entry;
  dbus_message_iter_init_append(m, &args);
  dbus_message_iter_append_basic(&args, DBUS_TYPE_STRING, &app);
  dbus_message_iter_append_basic(&args, DBUS_TYPE_UINT32, &replaces);
  dbus_message_iter_append_basic(&args, DBUS_TYPE_STRING, &icon);
  dbus_message_iter_append_basic(&args, DBUS_TYPE_STRING, &title);
  dbus_message_iter_append_basic(&args, DBUS_TYPE_STRING, &body);

  // No buttons ("actions").
  dbus_message_iter_open_container(&args, DBUS_TYPE_ARRAY, "s", &array);
  dbus_message_iter_close_container(&args, &array);

  // Hints: which .desktop file we are, and how urgent this is.
  const char *key = "desktop-entry";
  dbus_message_iter_open_container(&args, DBUS_TYPE_ARRAY, "{sv}", &array);
  dbus_message_iter_open_container(&array, DBUS_TYPE_DICT_ENTRY, NULL,
                                   &entryIter);
  dbus_message_iter_append_basic(&entryIter, DBUS_TYPE_STRING, &key);
  dbus_message_iter_open_container(&entryIter, DBUS_TYPE_VARIANT, "s",
                                   &variant);
  dbus_message_iter_append_basic(&variant, DBUS_TYPE_STRING, &entry);
  dbus_message_iter_close_container(&entryIter, &variant);
  dbus_message_iter_close_container(&array, &entryIter);
  key = "urgency";
  dbus_message_iter_open_container(&array, DBUS_TYPE_DICT_ENTRY, NULL,
                                   &entryIter);
  dbus_message_iter_append_basic(&entryIter, DBUS_TYPE_STRING, &key);
  dbus_message_iter_open_container(&entryIter, DBUS_TYPE_VARIANT, "y",
                                   &variant);
  dbus_message_iter_append_basic(&variant, DBUS_TYPE_BYTE, &urgency);
  dbus_message_iter_close_container(&entryIter, &variant);
  dbus_message_iter_close_container(&array, &entryIter);
  dbus_message_iter_close_container(&args, &array);

  dbus_message_iter_append_basic(&args, DBUS_TYPE_INT32, &timeout);

  int ok = dbus_connection_send(bus, m, NULL);
  dbus_connection_flush(bus);
  dbus_message_unref(m);
  return ok;
}
