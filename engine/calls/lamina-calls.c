/*
 * lamina-calls: the Lamina's microphone (camera to follow) for calls on the PC.
 * Copyright (C) 2026 Lamina. GPL-3.0-or-later.
 *
 * The stream protocol only carries the PC's picture and sound to the Lamina, so this is our own
 * small channel over Lamina Link (UDP, to the PC's Lamina Link node, port LAMINA_CALLS_PORT):
 *
 *   Lamina -> PC  HELLO  "LMC1" 1 0 0 0  u32 seq                        every second while streaming
 *   PC -> Lamina  WANT   "LMC1" 2 mic cam 0                             "a call app has the mic open"
 *   Lamina -> PC  MIC    "LMC1" 3 0 0 0  u32 seq  u64 capture_us  opus   20 ms of 48 kHz mono, Opus
 *
 * The mic is opened only while a stream runs AND the PC says it wants it (WANT mic=1 in the last
 * 3 s); otherwise the device is closed. Opus: VoIP mode, 32 kbit/s, in-band FEC, 20 ms frames.
 * capture_us is this Lamina's CLOCK_MONOTONIC time of the frame's first sample.
 *
 * Settings (environment, from lamina-conf.sh): LAMINA_MIC (on/off), LAMINA_MIC_DEVICE,
 * LAMINA_CALLS_PORT, LAMINA_CALLS_HOST (default: the PC's Lamina Link address in
 * /run/lamina/link-host, else LAMINA_HOST). Test hooks: LAMINA_MIC_WANT=always (don't wait for
 * the PC to ask), LAMINA_MIC_ONLY_STREAMING=0 (also when no stream runs).
 */
#define _GNU_SOURCE
#include <alsa/asoundlib.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <opus/opus.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define RATE 48000
#define FRAME 960            /* 20 ms */
#define PERIOD 480           /* 10 ms */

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

static volatile sig_atomic_t stop;
static void on_sig(int s) { (void)s; stop = 1; }

int main(void) {
  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);
  if (strcmp(env("LAMINA_MIC", "on"), "on")) {
    mark("mic: off (LAMINA_MIC)");
    for (;;) pause();
  }
  const char *dev = env("LAMINA_MIC_DEVICE", "sysdefault");
  int port = atoi(env("LAMINA_CALLS_PORT", "47910"));
  int always = !strcmp(env("LAMINA_MIC_WANT", "host"), "always");
  int only_streaming = strcmp(env("LAMINA_MIC_ONLY_STREAMING", "1"), "0") != 0;

  int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);   /* Lamina Link and LAMINA_HOST are IPv4 */
  if (s < 0) { mark("mic: no socket"); return 1; }
  int tos = 0xb8;                                  /* DSCP EF, like the stream's audio */
  setsockopt(s, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));

  int err = 0;
  OpusEncoder *enc = opus_encoder_create(RATE, 1, OPUS_APPLICATION_VOIP, &err);
  if (!enc || err != OPUS_OK) { mark("mic: opus: %s", opus_strerror(err)); return 1; }
  opus_encoder_ctl(enc, OPUS_SET_BITRATE(32000));
  opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(1));
  opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(5));
  opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(5));
  opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));

  mark("mic: ready (device %s, port %d, %s)", dev, port, always ? "test: always on" : "on when the PC asks");
  snd_pcm_t *pcm = NULL;
  struct sockaddr_storage pc;
  socklen_t pclen = 0;
  uint32_t seq = 0, hello_seq = 0;
  uint64_t last_hello = 0, want_until = 0, last_addr = 0, sent = 0, t_stat = now_us();
  int16_t buf[FRAME];
  unsigned char pkt[20 + 1500];

  while (!stop) {
    uint64_t t = now_us();
    int live = !only_streaming || streaming();
    if (live && t - last_addr > 5000000ull) {          /* the PC's address can change (Lamina Link) */
      if (pc_addr(&pc, &pclen, port) == 0) last_addr = t;
    }
    if (live && last_addr && t - last_hello >= 1000000ull) {
      last_hello = t;
      unsigned char h[12] = { 'L', 'M', 'C', '1', 1, 0, 0, 0 };
      uint32_t ns = htonl(hello_seq++);
      memcpy(h + 8, &ns, 4);
      sendto(s, h, sizeof(h), MSG_DONTWAIT, (struct sockaddr *)&pc, pclen);
    }
    /* the PC's answers */
    for (;;) {
      unsigned char r[64];
      ssize_t n = recv(s, r, sizeof(r), MSG_DONTWAIT);
      if (n < 7) break;
      if (!memcmp(r, "LMC1", 4) && r[4] == 2) {
        if (r[5]) {
          if (t >= want_until) mark("mic: the PC asks for the mic");
          want_until = t + 3000000ull;
        } else if (t < want_until) {
          want_until = 0;
          mark("mic: the PC no longer needs the mic");
        }
      }
    }
    int want = live && last_addr && (always || t < want_until);
    if (want && !pcm) {
      pcm = mic_open(dev);
      if (pcm) mark("mic: on");
      else { sleep(1); continue; }
    } else if (!want && pcm) {
      snd_pcm_close(pcm);
      pcm = NULL;
      mark("mic: off (%llu packets sent)", (unsigned long long)sent);
    }
    if (!pcm) {
      struct pollfd p = { .fd = s, .events = POLLIN };
      poll(&p, 1, 200);
      continue;
    }
    snd_pcm_sframes_t got = 0;
    while (got < FRAME) {
      snd_pcm_sframes_t r = snd_pcm_readi(pcm, buf + got, FRAME - got);
      if (r == -EAGAIN) continue;
      if (r < 0) {
        r = snd_pcm_recover(pcm, (int)r, 1);
        if (r < 0) { mark("mic: read: %s", snd_strerror((int)r)); break; }
        continue;
      }
      got += r;
    }
    if (got < FRAME) { snd_pcm_close(pcm); pcm = NULL; continue; }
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
    if (sendto(s, pkt, (size_t)(20 + n), MSG_DONTWAIT, (struct sockaddr *)&pc, pclen) > 0) sent++;
    if (now_us() - t_stat > 10000000ull) {
      t_stat = now_us();
      mark("mic: %llu packets sent (Opus %d bytes per 20 ms)", (unsigned long long)sent, n);
    }
  }
  if (pcm) snd_pcm_close(pcm);
  opus_encoder_destroy(enc);
  return 0;
}
