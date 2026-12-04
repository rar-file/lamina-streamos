// micsend.exe SECONDS [PORT]: plays "a Lamina's mic" for the CI check: a 1 kHz tone, Opus (VoIP,
// 32 kbit/s, 20 ms) in lamina-calls' MIC packets to lamina-cam.exe on 127.0.0.1:PORT; every 50th
// packet is left out to exercise the concealment. Prints how many it sent.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <opus/opus.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "opus.lib")

int main(int argc, char **argv) {
  double secs = argc > 1 ? atof(argv[1]) : 10;
  int port = argc > 2 ? atoi(argv[2]) : 47910;
  WSADATA w;
  WSAStartup(MAKEWORD(2, 2), &w);
  SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  sockaddr_in to = {};
  to.sin_family = AF_INET;
  to.sin_port = htons((u_short)port);
  inet_pton(AF_INET, "127.0.0.1", &to.sin_addr);
  int err = 0;
  OpusEncoder *enc = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, &err);
  opus_encoder_ctl(enc, OPUS_SET_BITRATE(32000));
  opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(1));
  opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(5));
  int16_t pcm[960];
  unsigned char pkt[20 + 1500];
  uint32_t seq = 0;
  long long n = 0, sent = 0;
  int frames = (int)(secs * 50);
  LARGE_INTEGER f, t0, t;
  QueryPerformanceFrequency(&f);
  QueryPerformanceCounter(&t0);
  for (int i = 0; i < frames; i++) {
    for (int k = 0; k < 960; k++, n++) pcm[k] = (int16_t)(8000 * sin(2 * 3.14159265358979 * 1000 * n / 48000.0));
    int len = opus_encode(enc, pcm, 960, pkt + 20, 1500);
    memcpy(pkt, "LMC1", 4);
    pkt[4] = 3; pkt[5] = pkt[6] = pkt[7] = 0;
    uint32_t ns = htonl(seq++);
    memcpy(pkt + 8, &ns, 4);
    memset(pkt + 12, 0, 8);
    if (i % 50 != 49) { sendto(s, (const char *)pkt, 20 + len, 0, (sockaddr *)&to, sizeof(to)); sent++; }
    do { QueryPerformanceCounter(&t); } while ((t.QuadPart - t0.QuadPart) * 50.0 / f.QuadPart < i + 1);
  }
  printf("mic: sent %lld of %d packets (every 50th left out on purpose)\n", sent, frames);
  return 0;
}
