// Copyright (c), ETH Zurich and UNC Chapel Hill.
// All rights reserved.

#pragma once

// Serial compatibility surface for FAISS builds where OpenMP is unavailable.
// OpenMP pragmas are ignored by the compiler and these functions preserve the
// corresponding one-thread behavior.

#ifdef __cplusplus
extern "C" {
#endif

typedef int omp_lock_t;

static inline void omp_destroy_lock(omp_lock_t*) {}
static inline int omp_get_max_threads(void) { return 1; }
static inline int omp_get_nested(void) { return 0; }
static inline int omp_get_num_threads(void) { return 1; }
static inline int omp_get_thread_num(void) { return 0; }
static inline int omp_in_parallel(void) { return 0; }
static inline void omp_init_lock(omp_lock_t* lock) { *lock = 0; }
static inline void omp_set_lock(omp_lock_t*) {}
static inline void omp_set_max_active_levels(int) {}
static inline void omp_set_nested(int) {}
static inline void omp_set_num_threads(int) {}
static inline int omp_test_lock(omp_lock_t*) { return 1; }
static inline void omp_unset_lock(omp_lock_t*) {}

#ifdef __cplusplus
}  // extern "C"
#endif
