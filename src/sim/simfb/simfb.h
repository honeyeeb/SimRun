// Public in-process API of the fake SimFramebuffer (src/sim/simfb, sim platform).
#pragma once
#include <stdint.h>
// How many frames have been presented so far (any thread). It stays put while nothing on screen changes, which is how
// the script module tells that the UI has settled.
uint64_t SimRunFBFrameCount(void);
// Select which simulated display (1 = cover/LCD, 3 = inner/LCD-1) forwards its frames to the host viewer.
void SimRunFBSetActiveDisplay(uint32_t displayID);
