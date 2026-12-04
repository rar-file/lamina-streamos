/* mesa_min_test.c: EXPERIMENT (perf2/mesa-min). Proves a Mesa build draws GLES2 through EGL with
 * no GPU and no window: the surfaceless platform, a 64x64 renderbuffer, clear it to a colour,
 * read one pixel back. Prints the renderer and "ok" or "FAIL". */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <string.h>

int main(void) {
  PFNEGLGETPLATFORMDISPLAYEXTPROC get_display =
      (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
  if (!get_display) { puts("FAIL: no eglGetPlatformDisplayEXT"); return 1; }
  EGLDisplay d = get_display(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
  EGLint major = 0, minor = 0;
  if (d == EGL_NO_DISPLAY || !eglInitialize(d, &major, &minor)) { printf("FAIL: eglInitialize %#x\n", eglGetError()); return 1; }
  printf("EGL %d.%d, vendor %s\n", major, minor, eglQueryString(d, EGL_VENDOR));
  if (!eglBindAPI(EGL_OPENGL_ES_API)) { puts("FAIL: eglBindAPI"); return 1; }
  const EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
  EGLContext c = eglCreateContext(d, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, ctx_attr);
  if (c == EGL_NO_CONTEXT) { printf("FAIL: eglCreateContext %#x\n", eglGetError()); return 1; }
  if (!eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, c)) { printf("FAIL: eglMakeCurrent %#x\n", eglGetError()); return 1; }
  printf("GL_RENDERER %s, GL_VERSION %s\n", (const char *)glGetString(GL_RENDERER), (const char *)glGetString(GL_VERSION));
  GLuint fb, rb;
  glGenFramebuffers(1, &fb);
  glBindFramebuffer(GL_FRAMEBUFFER, fb);
  glGenRenderbuffers(1, &rb);
  glBindRenderbuffer(GL_RENDERBUFFER, rb);
  glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA4, 64, 64);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { puts("FAIL: framebuffer"); return 1; }
  glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
  glClear(GL_COLOR_BUFFER_BIT);
  unsigned char px[4] = { 0 };
  glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
  printf("pixel %u %u %u %u\n", px[0], px[1], px[2], px[3]);
  int ok = px[0] > 200 && px[1] < 50 && px[2] < 50;
  puts(ok ? "ok: GLES2 drew through EGL" : "FAIL: wrong pixel");
  return ok ? 0 : 1;
}
