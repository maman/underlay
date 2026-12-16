#include "CMach.h"
#include <servers/bootstrap.h>
#include <stdatomic.h>

mach_port_t underlay_check_in(const char *name, kern_return_t *kr) {
    mach_port_t port = MACH_PORT_NULL;
    *kr = bootstrap_check_in(bootstrap_port, name, &port);
    return *kr == KERN_SUCCESS ? port : MACH_PORT_NULL;
}

void underlay_publish_sequence(void *number, uint64_t sequence) {
    atomic_thread_fence(memory_order_seq_cst);
    atomic_store_explicit((_Atomic uint64_t *)number, sequence, memory_order_seq_cst);
}

void underlay_clear_sequence(void *number) {
    atomic_store_explicit((_Atomic uint64_t *)number, 0, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);
}
