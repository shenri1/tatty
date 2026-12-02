#include <stddef.h>

static inline int tatty_mul_ovf(size_t a, size_t b, size_t *r){
  if (a != 0 && b > (size_t)-1 / a) return 1;
  *r = a * b;

  return 0;
}
 
static inline int tatty_add_ovf(size_t a, size_t b, size_t *r){
  if (b > (size_t)-1 - a) return 1;
  *r = a + b;

  return 0;
}

static inline int tatty_clz(unsigned int x){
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
                                                                                                                                                                          
                                                                                                                                                                           
 
