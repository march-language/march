#include "march_ffi.h"

#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>

enum { workers = 8, rounds = 24, registrations = workers * rounds };

static char names[registrations][40];
static int32_t ids[registrations];
static atomic_int arrived;

static void *register_types(void *arg) {
    int worker = *(int *)arg;
    for (int round = 0; round < rounds; round++) {
        int index = round * workers + worker;
        atomic_fetch_add(&arrived, 1);
        while (atomic_load(&arrived) < (round + 1) * workers) sched_yield();
        ids[index] = march_resource_type(names[index], NULL);
    }
    return NULL;
}

int64_t ffi_resource_registry_check(void) {
    pthread_t threads[workers];
    int indices[workers];
    for (int i = 0; i < registrations; i++) {
        snprintf(names[i], sizeof names[i], "Test.ResourceRegistry.%d", i);
    }
    for (int i = 0; i < workers; i++) {
        indices[i] = i;
        if (pthread_create(&threads[i], NULL, register_types, &indices[i]) != 0) {
            march_fatal("could not start resource registry test worker");
        }
    }
    for (int i = 0; i < workers; i++) pthread_join(threads[i], NULL);
    for (int i = 0; i < registrations; i++) {
        if (march_resource_type(names[i], NULL) != ids[i]) return 0;
        for (int j = 0; j < i; j++) {
            if (ids[i] == ids[j]) return 0;
        }
    }
    return 1;
}
