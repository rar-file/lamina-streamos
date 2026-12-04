// mic.h: the Lamina's microphone on the PC (mic.cpp; only built with LAMINA_MIC + libopus).
#pragma once
#include <stdint.h>

struct MicSink;
MicSink *mic_open();                                              // nullptr: no decoder
void mic_packet(MicSink *m, uint32_t seq, const uint8_t *opus, int n);
bool mic_wanted(MicSink *m);                                      // an app records from "CABLE Output"
void mic_stats(MicSink *m);
void mic_close(MicSink *m);
