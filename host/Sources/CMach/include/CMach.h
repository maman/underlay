#pragma once
#include <mach/mach.h>
#include <stdint.h>

// Checks in the Mach service `name` and returns its receive right, or
// MACH_PORT_NULL with `*kr` set.
mach_port_t underlay_check_in(const char *name, kern_return_t *kr);

// Swift has no memory barrier, and the camera's frame file is read by the
// guest while the app writes it. `number` is 8 bytes, 8-byte aligned, in
// shared memory, and holds a little-endian sequence number (the host is
// little-endian).

// Publishes `sequence` at `number`: a full fence, then the store. Everything
// written before the call is visible to a reader that sees the new number.
void underlay_publish_sequence(void *number, uint64_t sequence);

// Sets `number` to 0 (no frame), then a full fence. A reader that copies
// the frame after this call fails its second check of the number.
void underlay_clear_sequence(void *number);
