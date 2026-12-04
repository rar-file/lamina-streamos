/*
 * lamina-calls: the Lamina's microphone and camera ("Lamina Cam") for calls on the PC.
 * Copyright (C) 2026 Lamina. GPL-3.0-or-later.
 *
 * The stream protocol only carries the PC's picture and sound to the Lamina, so this is our own
 * small channel over Lamina Link (UDP, to the PC's Lamina Link node, port LAMINA_CALLS_PORT):
 *
 *   Lamina -> PC  HELLO  "LMC1" 1 0 0 0  u32 seq                        every second while streaming
 *   PC -> Lamina  WANT   "LMC1" 2 mic cam 0                             a call app has the mic / camera open
 *   Lamina -> PC  MIC    "LMC1" 3 0 0 0  u32 seq  u64 capture_us  opus   20 ms of 48 kHz mono, Opus
 *   Lamina -> PC  CAM    "LMC1" 4 codec flags 0  u32 frame  u16 chunk  u16 chunks  u64 capture_us
 *                        u16 width  u16 height  payload               one camera frame in <=1200-byte chunks
 *                        codec: 1 = JPEG, 2 = H.264 (Annex B); flags: 1 = key frame
 *
 * The mic and the camera are opened only while a stream runs AND the PC says it wants them (WANT
 * in the last 3 s); otherwise the devices are closed (the camera's own light is the only sign on
 * the Lamina: owner's decision). Times are this Lamina's CLOCK_MONOTONIC.
 *
 * Mic: Opus VoIP 32 kbit/s, in-band FEC, 20 ms frames.
 * Camera (USB/UVC, V4L2): H.264 straight from the camera if it can (1280x720), else its MJPEG
 * (1280x720, frames dropped to stay under LAMINA_CAM_KBPS), else raw YUYV at 640x360 made into
 * JPEG here (TurboJPEG).
 *
 * Settings (environment, from lamina-conf.sh): LAMINA_MIC, LAMINA_CAM (on/off), LAMINA_MIC_DEVICE,
 * LAMINA_CAM_DEVICE (empty = the first camera), LAMINA_CAM_FPS, LAMINA_CAM_KBPS,
 * LAMINA_CALLS_PORT, LAMINA_CALLS_HOST (default: the PC's Lamina Link address in
 * /run/lamina/link-host, else LAMINA_HOST). Test hooks: LAMINA_MIC_WANT / LAMINA_CAM_WANT=always
 * (don't wait for the PC), LAMINA_CALLS_ONLY_STREAMING=0 (also when no stream runs).
 */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <netdb.h>
#include <opus/opus.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <time.h>
#include <turbojpeg.h>
#include <unistd.h>

#define RATE 48000
#define FRAME 960            /* 20 ms */
#define CHUNK 1200
#define CAM_HDR 28

static uint64_t now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
}

static const char *env(const char *k, const char *d) {
  const char *v = getenv(k);
  return v && *v ? v : d;
}

/* the same timing marks as lamina-stream: journal + the QEMU test port */
static void mark(const char *fmt, ...) {
  char msg[400];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  printf("lamina-calls: %s\n", msg);
  fflush(stdout);
  int fd = open("/dev/virtio-ports/lamina.markers", O_WRONLY | O_CLOEXEC | O_NONBLOCK);
  if (fd >= 0) {
    char up[32] = "0", line[480];
    FILE *u = fopen("/proc/uptime", "r");
    if (u) {
      if (fscanf(u, "%31s", up) != 1) strcpy(up, "0");
      fclose(u);
    }
    int n = snprintf(line, sizeof(line), "LAMINA %s %s\n", up, msg);
    if (write(fd, line, (size_t)n) < 0) { /* the test port is best effort */ }
    close(fd);
  }
}

static int streaming(void) {
  static char path[256];
  if (!path[0]) snprintf(path, sizeof(path), "%s/lamina/session", env("XDG_RUNTIME_DIR", "/tmp"));
  char st[32] = "";
  FILE *f = fopen(path, "r");
  if (!f) return 0;
  if (!fgets(st, sizeof(st), f)) st[0] = 0;
  fclose(f);
  return !strncmp(st, "streaming", 9);
}

/* where the PC is: its Lamina Link address first, else LAMINA_HOST */
static int pc_addr(struct sockaddr_storage *sa, socklen_t *len, int port) {
  char host[256] = "";
  const char *h = getenv("LAMINA_CALLS_HOST");
  if (h && *h) {
    snprintf(host, sizeof(host), "%s", h);
  } else {
    FILE *f = fopen("/run/lamina/link-host", "r");
    if (f) {
      if (!fgets(host, sizeof(host), f)) host[0] = 0;
      fclose(f);
    }
    host[strcspn(host, " \t\r\n")] = 0;
    if (!host[0]) snprintf(host, sizeof(host), "%s", env("LAMINA_HOST", ""));
  }
  if (!host[0]) return -1;
  struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *res = NULL;
  char ps[16];
  snprintf(ps, sizeof(ps), "%d", port);
  if (getaddrinfo(host, ps, &hints, &res) || !res) return -1;
  memcpy(sa, res->ai_addr, res->ai_addrlen);
  *len = res->ai_addrlen;
  freeaddrinfo(res);
  return 0;
}

/* shared between the control/mic loop (main) and the camera thread */
static volatile sig_atomic_t stop;
static void on_sig(int s) { (void)s; stop = 1; }
static int sock = -1;
static pthread_mutex_t pc_mu = PTHREAD_MUTEX_INITIALIZER;
static struct sockaddr_storage pc;
static socklen_t pclen;
static atomic_int live, have_pc;
static _Atomic uint64_t cam_until;

static ssize_t send_pc(const void *b, size_t n) {
  pthread_mutex_lock(&pc_mu);
  struct sockaddr_storage to = pc;
  socklen_t tl = pclen;
  pthread_mutex_unlock(&pc_mu);
  return sendto(sock, b, n, MSG_DONTWAIT, (struct sockaddr *)&to, tl);
}

/* ------------------------------------------------------------------ the mic */
static snd_pcm_t *mic_open(const char *dev) {
  snd_pcm_t *pcm = NULL;
  int e = snd_pcm_open(&pcm, dev, SND_PCM_STREAM_CAPTURE, 0);
  if (e < 0) {
    mark("mic: cannot open %s: %s", dev, snd_strerror(e));
    return NULL;
  }
  /* 48 kHz mono S16, ~10 ms periods, 40 ms buffer: small, so capture adds little delay */
  e = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED, 1, RATE, 1, 40000);
  if (e < 0) {
    mark("mic: %s: %s", dev, snd_strerror(e));
    snd_pcm_close(pcm);
    return NULL;
  }
  return pcm;
}

/* ------------------------------------------------------------------ the camera */
enum { CODEC_JPEG = 1, CODEC_H264 = 2 };
typedef struct {
  int fd, w, h, codec;
  uint32_t pix;
  void *buf[4];
  size_t len[4];
  unsigned nbuf;
} cam_t;

static int xioctl(int fd, unsigned long req, void *arg) {
  int r;
  do r = ioctl(fd, req, arg); while (r < 0 && errno == EINTR);
  return r;
}

static void cam_close(cam_t *c) {
  if (c->fd >= 0) {
    enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    xioctl(c->fd, VIDIOC_STREAMOFF, &t);
    for (unsigned i = 0; i < c->nbuf; i++)
      if (c->buf[i] && c->buf[i] != MAP_FAILED) munmap(c->buf[i], c->len[i]);
    close(c->fd);
  }
  memset(c, 0, sizeof(*c));
  c->fd = -1;
}

static int cam_try(cam_t *c, const char *dev, int fps) {
  memset(c, 0, sizeof(*c));
  c->fd = open(dev, O_RDWR | O_CLOEXEC | O_NONBLOCK);
  if (c->fd < 0) return -1;
  struct v4l2_capability cap;
  memset(&cap, 0, sizeof(cap));
  uint32_t caps = 0;
  if (xioctl(c->fd, VIDIOC_QUERYCAP, &cap) == 0)
    caps = (cap.capabilities & V4L2_CAP_DEVICE_CAPS) ? cap.device_caps : cap.capabilities;
  if (!(caps & V4L2_CAP_VIDEO_CAPTURE) || !(caps & V4L2_CAP_STREAMING)) { cam_close(c); return -1; }
  static const struct { uint32_t pix; int w, h, codec; } tries[] = {
    { V4L2_PIX_FMT_H264, 1280, 720, CODEC_H264 },     /* the camera encodes */
    { V4L2_PIX_FMT_MJPEG, 1280, 720, CODEC_JPEG },    /* the camera compresses */
    { V4L2_PIX_FMT_YUYV, 640, 360, CODEC_JPEG },      /* raw: we compress (smaller, for 4G) */
  };
  for (unsigned i = 0; i < sizeof(tries) / sizeof(tries[0]) && !c->pix; i++) {
    struct v4l2_fmtdesc d;
    memset(&d, 0, sizeof(d));
    int has = 0;
    for (d.index = 0, d.type = V4L2_BUF_TYPE_VIDEO_CAPTURE; xioctl(c->fd, VIDIOC_ENUM_FMT, &d) == 0; d.index++)
      if (d.pixelformat == tries[i].pix) has = 1;
    if (!has) continue;
    struct v4l2_format f;
    memset(&f, 0, sizeof(f));
    f.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    f.fmt.pix.width = (unsigned)tries[i].w;
    f.fmt.pix.height = (unsigned)tries[i].h;
    f.fmt.pix.pixelformat = tries[i].pix;
    f.fmt.pix.field = V4L2_FIELD_NONE;
    if (xioctl(c->fd, VIDIOC_S_FMT, &f) == 0 && f.fmt.pix.pixelformat == tries[i].pix) {
      c->pix = tries[i].pix;
      c->w = (int)f.fmt.pix.width;
      c->h = (int)f.fmt.pix.height;
      c->codec = tries[i].codec;
    }
  }
  if (!c->pix) { cam_close(c); return -1; }
  struct v4l2_streamparm sp;
  memset(&sp, 0, sizeof(sp));
  sp.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  sp.parm.capture.timeperframe.numerator = 1;
  sp.parm.capture.timeperframe.denominator = (unsigned)fps;
  xioctl(c->fd, VIDIOC_S_PARM, &sp);
  struct v4l2_requestbuffers rb;
  memset(&rb, 0, sizeof(rb));
  rb.count = 4;
  rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  rb.memory = V4L2_MEMORY_MMAP;
  if (xioctl(c->fd, VIDIOC_REQBUFS, &rb) || rb.count < 2) { cam_close(c); return -1; }
  c->nbuf = rb.count > 4 ? 4 : rb.count;
  for (unsigned i = 0; i < c->nbuf; i++) {
    struct v4l2_buffer b;
    memset(&b, 0, sizeof(b));
    b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    b.memory = V4L2_MEMORY_MMAP;
    b.index = i;
    if (xioctl(c->fd, VIDIOC_QUERYBUF, &b)) { cam_close(c); return -1; }
    c->len[i] = b.length;
    c->buf[i] = mmap(NULL, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, c->fd, b.m.offset);
    if (c->buf[i] == MAP_FAILED || xioctl(c->fd, VIDIOC_QBUF, &b)) { cam_close(c); return -1; }
  }
  enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  if (xioctl(c->fd, VIDIOC_STREAMON, &t)) { cam_close(c); return -1; }
  return 0;
}

static int cam_open(cam_t *c, int fps) {
  const char *want = getenv("LAMINA_CAM_DEVICE");
  if (want && *want) return cam_try(c, want, fps);
  for (int i = 0; i < 10; i++) {           /* the first device that captures pictures */
    char dev[32];
    snprintf(dev, sizeof(dev), "/dev/video%d", i);
    if (access(dev, R_OK | W_OK) == 0 && cam_try(c, dev, fps) == 0) return 0;
  }
  c->fd = -1;
  return -1;
}

static int h264_key(const unsigned char *p, size_t n) {   /* an IDR slice in this access unit? */
  for (size_t i = 0; i + 4 < n; i++)
    if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 && (p[i + 3] & 0x1f) == 5) return 1;
  return 0;
}

static void send_frame(uint32_t fno, int codec, int key, const unsigned char *d, size_t n, uint64_t cap, int w, int h) {
  unsigned chunks = (unsigned)((n + CHUNK - 1) / CHUNK);
  if (!chunks || chunks > 65535) return;
  unsigned char pkt[CAM_HDR + CHUNK];
  for (unsigned i = 0; i < chunks; i++) {
    size_t off = (size_t)i * CHUNK, len = n - off < CHUNK ? n - off : CHUNK;
    memcpy(pkt, "LMC1", 4);
    pkt[4] = 4;
    pkt[5] = (unsigned char)codec;
    pkt[6] = key ? 1 : 0;
    pkt[7] = 0;
    uint32_t nf = htonl(fno);
    memcpy(pkt + 8, &nf, 4);
    uint16_t ci = htons((uint16_t)i), cc = htons((uint16_t)chunks);
    memcpy(pkt + 12, &ci, 2);
    memcpy(pkt + 14, &cc, 2);
    for (int k = 0; k < 8; k++) pkt[16 + k] = (unsigned char)(cap >> (56 - 8 * k));
    uint16_t ww = htons((uint16_t)w), hh = htons((uint16_t)h);
    memcpy(pkt + 24, &ww, 2);
    memcpy(pkt + 26, &hh, 2);
    memcpy(pkt + CAM_HDR, d + off, len);
    send_pc(pkt, CAM_HDR + len);
  }
}

static void *cam_main(void *arg) {
  (void)arg;
  int fps = atoi(env("LAMINA_CAM_FPS", "30"));
  int kbps = atoi(env("LAMINA_CAM_KBPS", "6000"));
  int always = !strcmp(env("LAMINA_CAM_WANT", "host"), "always");
  if (fps < 5 || fps > 60) fps = 30;
  cam_t c;
  memset(&c, 0, sizeof(c));
  c.fd = -1;
  tjhandle tj = NULL;
  unsigned char *yuv = NULL, *jpg = NULL;
  unsigned long jpgsize = 0;
  uint32_t fno = 0;
  uint64_t sent = 0, dropped = 0, bytes = 0, t_stat = now_us(), t_fail = 0;
  double budget = 0;                        /* token bucket, bytes */
  uint64_t t_budget = now_us();
  while (!stop) {
    uint64_t t = now_us();
    int want = live && have_pc && (always || t < cam_until);
    if (want && c.fd < 0) {
      if (t - t_fail < 5000000ull) { usleep(200000); continue; }
      if (cam_open(&c, fps) < 0) {
        if (!t_fail) mark("cam: no camera found");
        t_fail = t;
        continue;
      }
      static const char *names[] = { "", "JPEG", "H.264" };
      mark("cam: on (%dx%d, %s%s)", c.w, c.h, names[c.codec], c.pix == V4L2_PIX_FMT_YUYV ? " made here from raw" : " from the camera");
      if (c.pix == V4L2_PIX_FMT_YUYV) {
        if (!tj) tj = tjInitCompress();
        free(yuv);
        yuv = malloc((size_t)c.w * (size_t)c.h * 2);
      }
      budget = 0;
      t_budget = t;
    } else if (!want && c.fd >= 0) {
      cam_close(&c);
      mark("cam: off (%llu frames sent, %llu dropped for the bitrate)", (unsigned long long)sent, (unsigned long long)dropped);
    }
    if (c.fd < 0) { usleep(200000); continue; }
    struct pollfd p = { .fd = c.fd, .events = POLLIN };
    if (poll(&p, 1, 1000) <= 0) continue;
    struct v4l2_buffer b;
    memset(&b, 0, sizeof(b));
    b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    b.memory = V4L2_MEMORY_MMAP;
    if (xioctl(c.fd, VIDIOC_DQBUF, &b)) {
      if (errno != EAGAIN) { mark("cam: read failed (%s)", strerror(errno)); cam_close(&c); }
      continue;
    }
    uint64_t cap = (uint64_t)b.timestamp.tv_sec * 1000000ull + (uint64_t)b.timestamp.tv_usec;
    if (!cap || (b.flags & V4L2_BUF_FLAG_TIMESTAMP_MASK) != V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC) cap = now_us();
    const unsigned char *d = c.buf[b.index];
    size_t n = b.bytesused;
    int key = 1;
    if (c.pix == V4L2_PIX_FMT_YUYV && tj && yuv) {
      /* packed YUYV 4:2:2 -> planar Y, U, V, then JPEG (quality 70, fast DCT) */
      size_t w = (size_t)c.w, h = (size_t)c.h, px = w * h;
      unsigned char *Y = yuv, *U = yuv + px, *V = U + px / 2;
      for (size_t i = 0; i < px / 2 && 4 * i + 3 < n; i++) {
        Y[2 * i] = d[4 * i]; U[i] = d[4 * i + 1]; Y[2 * i + 1] = d[4 * i + 2]; V[i] = d[4 * i + 3];
      }
      if (tjCompressFromYUV(tj, yuv, c.w, 1, c.h, TJSAMP_422, &jpg, &jpgsize, 70, TJFLAG_FASTDCT) == 0) {
        d = jpg;
        n = jpgsize;
      } else {
        n = 0;
      }
    } else if (c.codec == CODEC_H264) {
      key = h264_key(d, n);
    }
    /* stay under LAMINA_CAM_KBPS: JPEG frames stand alone, so a frame can be skipped; H.264 never */
    budget += (double)(t - t_budget) * kbps / 8000.0;
    t_budget = t;
    if (budget > kbps * 125.0) budget = kbps * 125.0;   /* at most 1 s of credit */
    if (n && (c.codec == CODEC_H264 || budget >= (double)n)) {
      budget -= (double)n;
      send_frame(fno++, c.codec, key, d, n, cap, c.w, c.h);
      sent++;
      bytes += n;
    } else if (n) {
      dropped++;
    }
    xioctl(c.fd, VIDIOC_QBUF, &b);
    if (now_us() - t_stat > 10000000ull) {
      double s = (now_us() - t_stat) / 1e6;
      t_stat = now_us();
      mark("cam: %llu frames sent (%.0f kbit/s, %llu dropped for the bitrate)", (unsigned long long)sent,
           bytes * 8 / s / 1000, (unsigned long long)dropped);
      bytes = 0;
    }
  }
  cam_close(&c);
  if (tj) tjDestroy(tj);
  free(yuv);
  tjFree(jpg);
  return NULL;
}

/* ------------------------------------------------------------------ control + mic */
int main(void) {
  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);
  int mic_on = !strcmp(env("LAMINA_MIC", "on"), "on");
  int cam_on = !strcmp(env("LAMINA_CAM", "on"), "on");
  if (!mic_on && !cam_on) {
    mark("calls: mic and camera off (LAMINA_MIC, LAMINA_CAM)");
    for (;;) pause();
  }
  const char *dev = env("LAMINA_MIC_DEVICE", "sysdefault");
  int port = atoi(env("LAMINA_CALLS_PORT", "47910"));
  int always = !strcmp(env("LAMINA_MIC_WANT", "host"), "always");
  int only_streaming = strcmp(env("LAMINA_CALLS_ONLY_STREAMING", env("LAMINA_MIC_ONLY_STREAMING", "1")), "0") != 0;

  sock = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);   /* Lamina Link and LAMINA_HOST are IPv4 */
  if (sock < 0) { mark("calls: no socket"); return 1; }
  int tos = 0xb8;                                  /* DSCP EF, like the stream's audio */
  setsockopt(sock, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
  int sndbuf = 1 << 20;                            /* a camera frame leaves as one burst */
  setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));

  int err = 0;
  OpusEncoder *enc = opus_encoder_create(RATE, 1, OPUS_APPLICATION_VOIP, &err);
  if (!enc || err != OPUS_OK) { mark("mic: opus: %s", opus_strerror(err)); return 1; }
  opus_encoder_ctl(enc, OPUS_SET_BITRATE(32000));
  opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(1));
  opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(5));
  opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(5));
  opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));

  if (mic_on) mark("mic: ready (device %s, port %d, %s)", dev, port, always ? "test: always on" : "on when the PC asks");
  pthread_t cam_thread;
  if (cam_on) {
    pthread_create(&cam_thread, NULL, cam_main, NULL);
    mark("cam: ready (%s)", !strcmp(env("LAMINA_CAM_WANT", "host"), "always") ? "test: always on" : "on when the PC asks");
  }
  snd_pcm_t *pcm = NULL;
  uint32_t seq = 0, hello_seq = 0;
  uint64_t last_hello = 0, want_until = 0, last_addr = 0, sent = 0, t_stat = now_us();
  int16_t buf[FRAME];
  unsigned char pkt[20 + 1500];

  while (!stop) {
    uint64_t t = now_us();
    live = !only_streaming || streaming();
    if (live && t - last_addr > 5000000ull) {          /* the PC's address can change (Lamina Link) */
      struct sockaddr_storage a;
      socklen_t al = 0;
      if (pc_addr(&a, &al, port) == 0) {
        pthread_mutex_lock(&pc_mu);
        pc = a;
        pclen = al;
        pthread_mutex_unlock(&pc_mu);
        last_addr = t;
        have_pc = 1;
      }
    }
    if (live && last_addr && t - last_hello >= 1000000ull) {
      last_hello = t;
      unsigned char h[12] = { 'L', 'M', 'C', '1', 1, 0, 0, 0 };
      uint32_t ns = htonl(hello_seq++);
      memcpy(h + 8, &ns, 4);
      send_pc(h, sizeof(h));
    }
    /* the PC's answers */
    for (;;) {
      unsigned char r[64];
      ssize_t n = recv(sock, r, sizeof(r), MSG_DONTWAIT);
      if (n < 7) break;
      if (!memcmp(r, "LMC1", 4) && r[4] == 2) {
        if (r[5] && mic_on) {
          if (t >= want_until) mark("mic: the PC asks for the mic");
          want_until = t + 3000000ull;
        } else if (t < want_until) {
          want_until = 0;
          mark("mic: the PC no longer needs the mic");
        }
        if (r[6] && cam_on) {
          if (t >= cam_until) mark("cam: the PC asks for the camera");
          cam_until = t + 3000000ull;
        } else if (t < cam_until) {
          cam_until = 0;
          mark("cam: the PC no longer needs the camera");
        }
      }
    }
    int want = mic_on && live && last_addr && (always || t < want_until);
    if (want && !pcm) {
      pcm = mic_open(dev);
      if (pcm) {
        mark("mic: on");
        /* diagnosis (test 10): start it ourselves and say exactly what the kernel answers */
        static int diag;
        if (diag++ < 3) {
          int e1 = snd_pcm_prepare(pcm);
          int e2 = snd_pcm_start(pcm);
          mark("mic: prepare %d, start %d (%s), state %s", e1, e2, e2 < 0 ? snd_strerror(e2) : "ok",
               snd_pcm_state_name(snd_pcm_state(pcm)));
          int pw = snd_pcm_wait(pcm, 1000);
          snd_pcm_sframes_t av = snd_pcm_avail(pcm);
          mark("mic: wait %d, avail %ld, state %s", pw, (long)av, snd_pcm_state_name(snd_pcm_state(pcm)));
          FILE *pf = fopen("/proc/asound/Loopback/cable#0", "r");
          if (pf) {
            char buf[1200];
            size_t n = fread(buf, 1, sizeof(buf) - 1, pf);
            fclose(pf);
            buf[n] = 0;
            for (char *q = buf; *q; q++) if (*q == 10 || *q == 9) *q = 32;
            mark("mic: cable %.700s", buf);
          }
        }
      }
      else { sleep(1); continue; }
    } else if (!want && pcm) {
      snd_pcm_close(pcm);
      pcm = NULL;
      mark("mic: off (%llu packets sent)", (unsigned long long)sent);
    }
    if (!pcm) {
      struct pollfd p = { .fd = sock, .events = POLLIN };
      poll(&p, 1, 200);
      continue;
    }
    snd_pcm_sframes_t got = 0;
    while (got < FRAME) {
      snd_pcm_sframes_t r = snd_pcm_readi(pcm, buf + got, FRAME - got);
      if (r == -EAGAIN) continue;
      if (r < 0) {
        static int told;
        if (told++ < 4)
          mark("mic: readi: %s (state %s)", snd_strerror((int)r), snd_pcm_state_name(snd_pcm_state(pcm)));
        if (told == 1) {
          snd_output_t *o = NULL;
          char *txt = NULL;
          if (snd_output_buffer_open(&o) == 0) {
            snd_pcm_dump(pcm, o);
            snd_output_buffer_string(o, &txt);
            if (txt) { for (char *q = txt; *q; q++) if (*q == 10) *q = 32; mark("mic: pcm %.600s", txt); }
            snd_output_close(o);
          }
        }
        r = snd_pcm_recover(pcm, (int)r, 1);
        if (r < 0) { mark("mic: read: %s", snd_strerror((int)r)); break; }
        continue;
      }
      got += r;
    }
    if (got < FRAME) { snd_pcm_close(pcm); pcm = NULL; usleep(500000); continue; }   /* a broken device: try again shortly */
    /* the frame's first sample was captured 20 ms + what is still in the buffer ago */
    snd_pcm_sframes_t delay = 0;
    if (snd_pcm_delay(pcm, &delay) < 0) delay = 0;
    uint64_t cap = now_us() - (uint64_t)(FRAME + delay) * 1000000ull / RATE;
    int n = opus_encode(enc, buf, FRAME, pkt + 20, 1500);
    if (n < 0) continue;
    memcpy(pkt, "LMC1", 4);
    pkt[4] = 3; pkt[5] = pkt[6] = pkt[7] = 0;
    uint32_t ns = htonl(seq++);
    memcpy(pkt + 8, &ns, 4);
    for (int i = 0; i < 8; i++) pkt[12 + i] = (unsigned char)(cap >> (56 - 8 * i));
    if (send_pc(pkt, (size_t)(20 + n)) > 0) sent++;
    if (now_us() - t_stat > 10000000ull) {
      t_stat = now_us();
      mark("mic: %llu packets sent (Opus %d bytes per 20 ms)", (unsigned long long)sent, n);
    }
  }
  if (pcm) snd_pcm_close(pcm);
  opus_encoder_destroy(enc);
  if (cam_on) pthread_join(cam_thread, NULL);
  return 0;
}
