/*
 * C test harness for the Cell runtime ABI.
 *
 * Run with `zig build test-runtime -Dswift=false`, or fold in via `zig build
 * test -Dswift=false`. Compiled with -std=c11 -Wall -Wextra -Werror.
 *
 * cell_rt.cpp is deliberately NOT linked into this harness, so the weak-symbol
 * fallback for cell_cxx_probe and cell_swift_probe is exercised for real.
 */

#include <stddef.h>
#include "cell_rt.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/*
 * The concurrent retain/release test needs real threads. POSIX threads are
 * available on the hosts this repo builds on; elsewhere the test is skipped
 * rather than faked, and the rest of the harness still runs.
 */
#if defined(__APPLE__) || defined(__linux__) || defined(__unix__)
#define CELL_RT_TEST_THREADS 1
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>
#else
#define CELL_RT_TEST_THREADS 0
#endif

static int g_checks = 0;
static int g_failures = 0;

#define CHECK(cond)                                                            \
    do {                                                                       \
        g_checks += 1;                                                         \
        if (!(cond)) {                                                         \
            g_failures += 1;                                                   \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);    \
        }                                                                      \
    } while (0)

/* ------------------------------------------------------------------------ */
/* Version                                                                   */
/* ------------------------------------------------------------------------ */

static void test_version(void) {
    cell_string_t v = cell_rt_version();
    CHECK(v.len > 0);
    CHECK(v.ptr != NULL);
    cell_string_free(&v);
}

/* ------------------------------------------------------------------------ */
/* Arena                                                                     */
/* ------------------------------------------------------------------------ */

static void test_arena_alignment(void) {
    /* Deliberately misalign the base so alignment of the OFFSET is not enough. */
    static uint8_t raw[1024];
    cell_arena_t arena;
    cell_arena_init(&arena, raw + 1, sizeof(raw) - 1);

    const size_t aligns[] = { 1, 2, 4, 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(aligns) / sizeof(aligns[0]); ++i) {
        size_t a = aligns[i];
        void *p = cell_arena_alloc(&arena, 3, a);
        CHECK(p != NULL);
        if (p != NULL) {
            CHECK(((uintptr_t)p % (uintptr_t)a) == 0);
        }
    }

    /* Zero alignment is treated as 1 and must still succeed. */
    CHECK(cell_arena_alloc(&arena, 1, 0) != NULL);

    /* A non power of two is rejected rather than silently mis-aligning. */
    CHECK(cell_arena_alloc(&arena, 1, 3) == NULL);
    CHECK(cell_arena_alloc(&arena, 1, 24) == NULL);
}

static void test_arena_exhaustion(void) {
    static uint8_t raw[64];
    cell_arena_t arena;
    cell_arena_init(&arena, raw, sizeof(raw));

    void *a = cell_arena_alloc(&arena, 32, 1);
    CHECK(a != NULL);
    CHECK(cell_arena_remaining(&arena, 1) == 32);

    /* Exactly fills the arena. */
    void *b = cell_arena_alloc(&arena, 32, 1);
    CHECK(b != NULL);
    CHECK(cell_arena_remaining(&arena, 1) == 0);

    /* One byte past the end. */
    CHECK(cell_arena_alloc(&arena, 1, 1) == NULL);

    cell_arena_reset(&arena);
    CHECK(cell_arena_remaining(&arena, 1) == sizeof(raw));
    CHECK(cell_arena_alloc(&arena, 64, 1) != NULL);
}

static void test_arena_overflow(void) {
    static uint8_t raw[64];
    cell_arena_t arena;
    cell_arena_init(&arena, raw, sizeof(raw));

    size_t before = arena.offset;
    /* A huge size must return NULL, not wrap the bounds check. */
    CHECK(cell_arena_alloc(&arena, SIZE_MAX, 1) == NULL);
    CHECK(cell_arena_alloc(&arena, SIZE_MAX - 8, 16) == NULL);
    CHECK(arena.offset == before);

    /* A NULL buffer yields an arena that always fails. */
    cell_arena_t empty;
    cell_arena_init(&empty, NULL, 4096);
    CHECK(empty.capacity == 0);
    CHECK(cell_arena_alloc(&empty, 1, 1) == NULL);
    CHECK(cell_arena_remaining(&empty, 1) == 0);
}

/* ------------------------------------------------------------------------ */
/* ARC                                                                       */
/* ------------------------------------------------------------------------ */

static int g_drop_calls = 0;
static void *g_drop_arg = NULL;

static void test_drop_fn(void *p) {
    g_drop_calls += 1;
    g_drop_arg = p;
}

static void test_arc_retain_release(void) {
    int payload = 42;

    g_drop_calls = 0;
    g_drop_arg = NULL;

    cell_arc_t a = cell_arc_new(&payload, test_drop_fn);
    CHECK(a.ptr == &payload);
    CHECK(cell_arc_strong_count(a) == 1);

    cell_arc_t b = cell_arc_clone(a);
    CHECK(cell_arc_strong_count(a) == 2);
    CHECK(cell_arc_strong_count(b) == 2);
    CHECK(b.ptr == a.ptr);

    cell_arc_t c = cell_arc_clone(b);
    CHECK(cell_arc_strong_count(c) == 3);

    cell_arc_drop(c);
    CHECK(cell_arc_strong_count(a) == 2);
    CHECK(g_drop_calls == 0);

    cell_arc_drop(b);
    CHECK(cell_arc_strong_count(a) == 1);
    CHECK(g_drop_calls == 0);

    /* Last release: the drop callback fires exactly once. */
    cell_arc_drop(a);
    CHECK(g_drop_calls == 1);
    CHECK(g_drop_arg == &payload);
}

static void test_arc_null_cases(void) {
    /* A NULL drop callback is legal and must not be invoked. */
    int payload = 7;
    cell_arc_t a = cell_arc_new(&payload, NULL);
    CHECK(cell_arc_strong_count(a) == 1);
    cell_arc_drop(a);

    /* A zeroed handle has no refcount and releasing it is a no-op. */
    cell_arc_t zero;
    memset(&zero, 0, sizeof(zero));
    CHECK(cell_arc_strong_count(zero) == 0);
    cell_arc_drop(zero);

    /* A NULL payload must not reach the drop callback. */
    g_drop_calls = 0;
    cell_arc_t nul = cell_arc_new(NULL, test_drop_fn);
    cell_arc_drop(nul);
    CHECK(g_drop_calls == 0);
}

#if CELL_RT_TEST_THREADS
#define CELL_RT_TEST_THREAD_COUNT 8
#define CELL_RT_TEST_SPIN_COUNT 20000

static cell_arc_t g_shared_arc;

static void *arc_spin(void *unused) {
    (void)unused;
    for (int i = 0; i < CELL_RT_TEST_SPIN_COUNT; ++i) {
        cell_arc_t held = cell_arc_clone(g_shared_arc);
        cell_arc_drop(held);
    }
    return NULL;
}

/*
 * A non-atomic refcount loses increments here and the final count drifts below
 * 1, or the drop callback fires early. This is the test that backs the "arc is
 * thread safe" claim in the header.
 */
static void test_arc_is_atomic(void) {
    int payload = 5;
    g_drop_calls = 0;
    g_shared_arc = cell_arc_new(&payload, test_drop_fn);

    pthread_t threads[CELL_RT_TEST_THREAD_COUNT];
    int spawned = 0;
    for (int i = 0; i < CELL_RT_TEST_THREAD_COUNT; ++i) {
        if (pthread_create(&threads[i], NULL, arc_spin, NULL) == 0) spawned += 1;
    }
    CHECK(spawned == CELL_RT_TEST_THREAD_COUNT);
    for (int i = 0; i < spawned; ++i) {
        CHECK(pthread_join(threads[i], NULL) == 0);
    }

    CHECK(cell_arc_strong_count(g_shared_arc) == 1);
    CHECK(g_drop_calls == 0);

    cell_arc_drop(g_shared_arc);
    CHECK(g_drop_calls == 1);
}
#else
static void test_arc_is_atomic(void) {
    fprintf(stderr, "note: concurrent arc test skipped (no pthreads)\n");
}
#endif

/* ------------------------------------------------------------------------ */
/* ARC-boxed aggregates: cell_arc_from_string / cell_arc_from_slice          */
/* ------------------------------------------------------------------------ */

static void test_arc_from_string_roundtrip(void) {
    cell_string_t s = cell_string_from_cstr("glue-me");
    CHECK(s.ptr != NULL);

    cell_arc_t a = cell_arc_from_string(s);
    CHECK(a.ptr != NULL);
    CHECK(a.drop == cell_string_drop_glue);
    CHECK(cell_arc_strong_count(a) == 1);

    /* `s` was moved, not copied: this is the very buffer allocated above,
       read back through the box. */
    const cell_string_t *boxed = (const cell_string_t *)a.ptr;
    CHECK(boxed->len == 7);
    CHECK(cell_str_eq(cell_string_as_str(boxed), cell_str_from_cstr("glue-me")));

    cell_arc_drop(a);
}

static void test_arc_from_slice_roundtrip(void) {
    const size_t esz = sizeof(int64_t);
    cell_slice_t s = cell_slice_alloc(esz, 4);
    for (int64_t i = 0; i < 4; ++i) {
        CHECK(cell_slice_push(&s, esz, &i));
    }

    cell_arc_t a = cell_arc_from_slice(s);
    CHECK(a.ptr != NULL);
    CHECK(a.drop == cell_slice_drop_glue);
    CHECK(cell_arc_strong_count(a) == 1);

    const cell_slice_t *boxed = (const cell_slice_t *)a.ptr;
    CHECK(boxed->len == 4);
    for (size_t i = 0; i < boxed->len; ++i) {
        const int64_t *slot = (const int64_t *)cell_slice_at(boxed, esz, i);
        CHECK(slot != NULL);
        if (slot != NULL) CHECK(*slot == (int64_t)i);
    }

    cell_arc_drop(a);
}

/*
 * "The strong count reached zero" is not evidence the glue actually freed
 * anything: a glue that frees only the box, or only the payload, still
 * drives the count to zero and never crashes on its own. These two tests
 * prove BOTH halves were really released by asking the allocator for blocks
 * of the exact sizes just freed, immediately afterward and in the same order
 * the glue itself frees things (payload buffer first, then box), with no
 * other allocation in between.
 *
 * This harness links plain libc malloc/free, no interposition and no
 * sanitizer, so a freshly freed small block is handed straight back to the
 * very next request for a matching size on this toolchain, as long as
 * nothing else allocates in between. A glue that leaks either half leaves
 * that address still live, so the allocator is forced to hand out fresh
 * memory instead of the address that was just supposedly freed, and the
 * comparison below fails. Verified empirically, and by deliberately
 * breaking each half in turn: see task-4a-report.md.
 *
 * WHICH DIRECTION THIS FAILS IN, now MEASURED rather than reasoned. The
 * heuristic above is not guaranteed by the C standard, so the question that
 * decides whether it is worth having is what happens when it stops holding.
 * Built with Apple clang and `-fsanitize=address`, this harness exits 1 with
 * exactly two failures, `buf_freed` here and its slice twin, and NO
 * AddressSanitizer error: the code is clean and ASan's quarantine simply
 * refuses to hand a freed block straight back. So a broken allocator
 * assumption costs a FALSE FAILURE on correct code, loudly, and can never
 * produce a silent pass on broken code, because a leaked block is still live
 * and malloc cannot return a live block.
 *
 * That asymmetry is the whole argument for keeping this test. Earlier notes
 * called the ASan half "reasoned, not reproduced", because `zig cc
 * -fsanitize=address` would not link in the environments that tried it. Plain
 * `cc` does link it, and the measurement above is that run.
 */
static void test_arc_string_glue_frees_both_halves(void) {
    cell_string_t s = cell_string_from_cstr("dropme!");
    char *buf_addr = s.ptr;
    size_t buf_cap = s.cap;

    cell_arc_t a = cell_arc_from_string(s);
    void *box_addr = a.ptr;

    cell_arc_t b = cell_arc_clone(a);
    CHECK(cell_arc_strong_count(a) == 2);

    cell_arc_drop(b);
    CHECK(cell_arc_strong_count(a) == 1);

    /* Pointee is still readable at count 1: the glue has not run yet. */
    const cell_string_t *still = (const cell_string_t *)a.ptr;
    CHECK(cell_str_eq(cell_string_as_str(still), cell_str_from_cstr("dropme!")));

    cell_arc_drop(a); /* last release: cell_string_drop_glue runs here */

    void *reuse_buf = malloc(buf_cap);
    void *reuse_box = malloc(sizeof(cell_string_t));
    bool buf_freed = (reuse_buf == buf_addr);
    bool box_freed = (reuse_box == box_addr);

    /*
     * These two probes are not independent, and the interaction is not even
     * confined to this one test. Measured directly: leaking only the buffer
     * here makes BOTH `buf_freed` and `box_freed` come back false, even
     * though the box was freed correctly, and leaking only the box here has
     * been observed to also spuriously fail the BUFFER probe in the slice
     * test below, with cell_slice_drop_glue completely untouched. Which
     * probe gets falsely implicated depends on the allocator's accumulated
     * state from everything freed and requested earlier in the process, not
     * on anything intrinsic to either test, and it runs in both directions:
     * a leaked buffer can make the box probe lie, and a leaked box can make
     * some other buffer probe lie. An earlier version of this test made the
     * box probe conditional on the buffer probe passing, reasoning that the
     * buffer probe runs first and so cannot itself be a victim. That
     * reasoning does not hold: it was falsified by a leaked-box injection
     * that made the buffer probe fail too, which then suppressed the box
     * probe entirely and reported only a wrong buffer failure, with no
     * mention of the box at all. An absent signal is worse than an
     * ambiguous one, so both probes are asserted unconditionally here.
     *
     * What DOES hold in every allocator and every run: a probe can only
     * fail because some block was not where it should have been; it can
     * never pass by coincidence, because malloc can never hand back an
     * address that is still live. So a PASSING check is a hard proof that
     * half was freed correctly. A FAILING check is real evidence of a
     * problem, but on its own it does not prove WHICH half leaked when its
     * companion also fails: read a lone failure as strong evidence, read a
     * passing companion as conclusive for that half, and do not assume a
     * failing companion always confirms a second, independent leak.
     * Detection itself is unconditional either way: a leak in either half
     * always fails at least its own CHECK below, and no injected break
     * passes.
     */
    CHECK(buf_freed);
    CHECK(box_freed);

    free(reuse_buf);
    free(reuse_box);
}

static void test_arc_slice_glue_frees_both_halves(void) {
    const size_t esz = sizeof(int64_t);
    /* cap 1 so the buffer (8 bytes) and the box (24 bytes) fall in different
       allocator size classes and cannot be confused with one another. */
    cell_slice_t s = cell_slice_alloc(esz, 1);
    int64_t v = 99;
    CHECK(cell_slice_push(&s, esz, &v));
    void *buf_addr = s.ptr;
    size_t buf_bytes = esz * s.cap;

    cell_arc_t a = cell_arc_from_slice(s);
    void *box_addr = a.ptr;

    cell_arc_t b = cell_arc_clone(a);
    CHECK(cell_arc_strong_count(a) == 2);

    cell_arc_drop(b);
    CHECK(cell_arc_strong_count(a) == 1);

    const cell_slice_t *still = (const cell_slice_t *)a.ptr;
    CHECK(still->len == 1);

    cell_arc_drop(a); /* last release: cell_slice_drop_glue runs here */

    void *reuse_buf = malloc(buf_bytes);
    void *reuse_box = malloc(sizeof(cell_slice_t));
    bool buf_freed = (reuse_buf == buf_addr);
    bool box_freed = (reuse_box == box_addr);

    /* See the comment on the string version of this test above: the two
       probes are not independent (including across these two tests), so
       both are asserted unconditionally rather than gating one on the
       other. A passing check is still conclusive proof for its own half; a
       failing one is not by itself proof of which half leaked. */
    CHECK(buf_freed);
    CHECK(box_freed);

    free(reuse_buf);
    free(reuse_box);
}

static void test_drop_glue_null_is_noop(void) {
    /* Must not crash. Reaching the CHECK below (and every test after it) is
       the proof; a crash here would abort the whole harness instead of
       failing one assertion. */
    cell_string_drop_glue(NULL);
    cell_slice_drop_glue(NULL);
    CHECK(true);
}

/* ------------------------------------------------------------------------ */
/* String                                                                    */
/* ------------------------------------------------------------------------ */

static void test_str_views(void) {
    cell_str_t hello = cell_str_from_cstr("hello");
    CHECK(hello.len == 5);
    CHECK(hello.ptr != NULL);

    CHECK(cell_str_eq(hello, cell_str_from_cstr("hello")));
    CHECK(!cell_str_eq(hello, cell_str_from_cstr("hellO")));
    CHECK(!cell_str_eq(hello, cell_str_from_cstr("hell")));

    cell_str_t empty = cell_str_empty();
    CHECK(empty.len == 0);
    CHECK(empty.ptr == NULL);
    CHECK(cell_str_eq(empty, cell_str_from_cstr("")));
    CHECK(cell_str_eq(empty, cell_str_from_cstr(NULL)));

    /* The whole point of carrying a length: embedded NUL bytes survive. */
    static const char raw[3] = { 'a', '\0', 'b' };
    cell_str_t withnul = cell_str_from_parts(raw, sizeof(raw));
    CHECK(withnul.len == 3);
    CHECK(!cell_str_eq(withnul, cell_str_from_cstr("a")));
}

static void test_owned_string(void) {
    cell_string_t s = cell_string_from_cstr("cell");
    CHECK(s.ptr != NULL);
    CHECK(s.len == 4);
    CHECK(s.cap == 5);
    CHECK(s.ptr[s.len] == '\0');
    CHECK(cell_str_eq(cell_string_as_str(&s), cell_str_from_cstr("cell")));

    /* copy String is a deep copy: same bytes, independent buffer. */
    cell_string_t clone = cell_string_clone(&s);
    CHECK(clone.ptr != NULL);
    CHECK(clone.ptr != s.ptr);
    CHECK(cell_str_eq(cell_string_as_str(&clone), cell_string_as_str(&s)));

    clone.ptr[0] = 'b';
    CHECK(!cell_str_eq(cell_string_as_str(&clone), cell_string_as_str(&s)));

    cell_string_free(&clone);
    CHECK(clone.ptr == NULL);
    CHECK(clone.len == 0);
    CHECK(clone.cap == 0);
    /* Freeing a zeroed string is safe. */
    cell_string_free(&clone);

    cell_string_free(&s);
    CHECK(s.ptr == NULL);

    /* An empty owned string still has a valid, NUL-terminated buffer. */
    cell_string_t e = cell_string_from_str(cell_str_empty());
    CHECK(e.ptr != NULL);
    CHECK(e.len == 0);
    CHECK(e.cap == 1);
    CHECK(e.ptr[0] == '\0');
    cell_string_free(&e);

    CHECK(cell_string_clone(NULL).ptr == NULL);
    CHECK(cell_str_eq(cell_string_as_str(NULL), cell_str_empty()));
}

/* ------------------------------------------------------------------------ */
/* Lists                                                                     */
/* ------------------------------------------------------------------------ */

static void test_guarded_release(void) {
    cell_string_t text = cell_string_from_cstr("kept");
    cell_string_t old_text = text;
    cell_string_free_replaced(&old_text, &text);
    CHECK(text.ptr && old_text.ptr == text.ptr);
    CHECK(cell_str_eq(cell_string_as_str(&text), cell_str_from_cstr("kept")));
    text = cell_string_from_cstr("new");
    cell_string_free_replaced(&old_text, &text);
    CHECK(old_text.ptr == NULL);
    CHECK(cell_str_eq(cell_string_as_str(&text), cell_str_from_cstr("new")));
    cell_string_free(&text);

    cell_slice_t list = cell_slice_alloc(sizeof(int64_t), 2);
    cell_slice_t old_list = list;
    cell_slice_free_replaced(&old_list, &list);
    CHECK(list.ptr && old_list.ptr == list.ptr);
    list = cell_slice_empty();
    cell_slice_free_replaced(&old_list, &list);
    CHECK(old_list.ptr == NULL && list.ptr == NULL);
    cell_slice_free_replaced(&old_list, &list);
    CHECK(list.ptr == NULL);
}

static void test_slice(void) {
    cell_slice_t empty = cell_slice_empty();
    CHECK(empty.ptr == NULL);
    CHECK(empty.len == 0);
    CHECK(empty.cap == 0);

    const size_t esz = sizeof(int64_t);
    cell_slice_t s = cell_slice_alloc(esz, 4);
    CHECK(s.ptr != NULL);
    CHECK(s.len == 0);
    CHECK(s.cap == 4);

    /* Push past the initial capacity to force a realloc. */
    for (int64_t i = 0; i < 10; ++i) {
        CHECK(cell_slice_push(&s, esz, &i));
    }
    CHECK(s.len == 10);
    CHECK(s.cap >= 10);

    for (size_t i = 0; i < s.len; ++i) {
        int64_t *slot = (int64_t *)cell_slice_at(&s, esz, i);
        CHECK(slot != NULL);
        if (slot != NULL) CHECK(*slot == (int64_t)i);
    }

    CHECK(cell_slice_at(&s, esz, s.len) == NULL);
    CHECK(cell_slice_at(&s, esz, SIZE_MAX) == NULL);
    CHECK(cell_slice_at(NULL, esz, 0) == NULL);

    /* Reserving below the current capacity is a successful no-op. */
    size_t cap_before = s.cap;
    CHECK(cell_slice_reserve(&s, esz, 1));
    CHECK(s.cap == cap_before);

    CHECK(cell_slice_reserve(&s, esz, cap_before + 100));
    CHECK(s.cap >= cap_before + 100);

    cell_slice_free(&s);
    CHECK(s.ptr == NULL);
    CHECK(s.len == 0);
    CHECK(s.cap == 0);
    /* Freeing a zeroed slice is safe. */
    cell_slice_free(&s);

    /* Degenerate and overflowing requests fail cleanly. */
    CHECK(cell_slice_alloc(0, 8).ptr == NULL);
    CHECK(cell_slice_alloc(esz, 0).ptr == NULL);
    CHECK(cell_slice_alloc(SIZE_MAX, 4).ptr == NULL);

    cell_slice_t z = cell_slice_empty();
    CHECK(!cell_slice_reserve(&z, esz, SIZE_MAX));
    CHECK(!cell_slice_reserve(NULL, esz, 4));
    CHECK(!cell_slice_push(&z, esz, NULL));
    CHECK(z.ptr == NULL);
}

/* ------------------------------------------------------------------------ */
/* Optionals                                                                 */
/* ------------------------------------------------------------------------ */

static void test_optionals(void) {
    cell_opt_i64_t some = cell_opt_i64_some(-9001);
    CHECK(some.has_value);
    CHECK(some.value == -9001);

    cell_opt_i64_t none = cell_opt_i64_none();
    CHECK(!none.has_value);

    /* The cases a sentinel representation could not express. */
    cell_opt_i64_t zero = cell_opt_i64_some(0);
    CHECK(zero.has_value);
    CHECK(zero.value == 0);

    cell_opt_i64_t neg1 = cell_opt_i64_some(-1);
    CHECK(neg1.has_value);
    CHECK(neg1.value == -1);

    cell_opt_ptr_t nullsome = cell_opt_ptr_some(NULL);
    CHECK(nullsome.has_value);
    CHECK(nullsome.value == NULL);
    CHECK(!cell_opt_ptr_none().has_value);

    cell_opt_bool_t bfalse = cell_opt_bool_some(false);
    CHECK(bfalse.has_value);
    CHECK(bfalse.value == false);

    cell_opt_f64_t f = cell_opt_f64_some(2.5);
    CHECK(f.has_value);
    CHECK(f.value == 2.5);
    CHECK(!cell_opt_f64_none().has_value);

    cell_opt_str_t st = cell_opt_str_some(cell_str_from_cstr("hi"));
    CHECK(st.has_value);
    CHECK(cell_str_eq(st.value, cell_str_from_cstr("hi")));

    cell_opt_str_t sn = cell_opt_str_none();
    CHECK(!sn.has_value);
    CHECK(sn.value.ptr == NULL);
    CHECK(sn.value.len == 0);

    CHECK(!cell_opt_byte_none().has_value);
    CHECK(cell_opt_u64_some(0u).has_value);
    CHECK(cell_opt_i32_some(-3).value == -3);
}

/* ------------------------------------------------------------------------ */
/* Result                                                                    */
/* ------------------------------------------------------------------------ */

_Static_assert(sizeof(cell_res_i64_i32_t) == 16 && _Alignof(cell_res_i64_i32_t) == 8
    && offsetof(cell_res_i64_i32_t, as) == 8, "cell_res_i64_i32_t layout");
_Static_assert(sizeof(cell_res_bool_i32_t) == 8 && _Alignof(cell_res_bool_i32_t) == 4
    && offsetof(cell_res_bool_i32_t, as) == 4, "cell_res_bool_i32_t layout");
_Static_assert(sizeof(cell_res_f64_i64_t) == 16 && offsetof(cell_res_f64_i64_t, as) == 8,
    "cell_res_f64_i64_t layout");
_Static_assert(sizeof(cell_res_i8_f64_t) == 16 && offsetof(cell_res_i8_f64_t, as) == 8,
    "cell_res_i8_f64_t layout");
_Static_assert(sizeof(cell_res_i32_i32_t) == 8, "cell_res_i32_i32_t layout");
_Static_assert(sizeof(cell_res_unit_i32_t) == 8 && offsetof(cell_res_unit_i32_t, as) == 4,
    "cell_res_unit_i32_t layout");
_Static_assert(sizeof(cell_res_f64_f64_t) == 16, "cell_res_f64_f64_t layout");
_Static_assert(sizeof(cell_res_i8_i8_t) == 2, "cell_res_i8_i8_t layout");
_Static_assert(sizeof(cell_res_string_i32_t) == 32 && _Alignof(cell_res_string_i32_t) == 8
    && offsetof(cell_res_string_i32_t, as) == 8, "cell_res_string_i32_t layout");
_Static_assert(sizeof(cell_res_i64_string_t) == 32 && offsetof(cell_res_i64_string_t, as) == 8,
    "cell_res_i64_string_t layout");
_Static_assert(sizeof(cell_res_string_string_t) == 32, "cell_res_string_string_t layout");
_Static_assert(sizeof(cell_res_unit_string_t) == 32, "cell_res_unit_string_t layout");
_Static_assert(sizeof(cell_opt_string_t) == 32 && offsetof(cell_opt_string_t, value) == 8,
    "cell_opt_string_t layout");

static void test_result(void) {
    /* Per-instantiation Results (CELL_RT_ABI_VERSION 2). Every payload is
     * stored in its own C type: no widening, no narrowing of E. */
    CHECK(CELL_RT_ABI_VERSION == 2);

    cell_res_i64_i32_t ok = cell_res_i64_i32_ok(INT64_MIN);
    CHECK(ok.ok);
    CHECK(ok.as.ok == INT64_MIN);
    cell_res_i64_i32_t err = cell_res_i64_i32_err(-3);
    CHECK(!err.ok);
    CHECK(err.as.err == -3);

    /* A 64-bit error round-trips; cell_err narrowed it to int32_t. */
    cell_res_bool_i64_t big = cell_res_bool_i64_err(INT64_C(5000000000));
    CHECK(!big.ok);
    CHECK(big.as.err == INT64_C(5000000000));
    cell_res_bool_i64_t yes = cell_res_bool_i64_ok(true);
    CHECK(yes.ok && yes.as.ok);

    cell_res_f64_i64_t f = cell_res_f64_i64_ok(1.25);
    CHECK(f.ok && f.as.ok == 1.25);
    cell_res_u64_byte_t u = cell_res_u64_byte_ok(UINT64_MAX);
    CHECK(u.as.ok == UINT64_MAX);
    cell_res_byte_u8_t b = cell_res_byte_u8_err(200);
    CHECK(!b.ok && b.as.err == 200);
    cell_res_f32_f32_t g = cell_res_f32_f32_err(0.5f);
    CHECK(!g.ok && g.as.err == 0.5f);

    cell_res_unit_i32_t unit = cell_res_unit_i32_ok();
    CHECK(unit.ok);
    cell_res_unit_i32_t unit_err = cell_res_unit_i32_err(9);
    CHECK(!unit_err.ok && unit_err.as.err == 9);

    /* Constructors zero the struct first, so padding compares equal. */
    cell_res_i8_f64_t z1 = cell_res_i8_f64_ok(7);
    cell_res_i8_f64_t z2 = cell_res_i8_f64_ok(7);
    CHECK(memcmp(&z1, &z2, sizeof(z1)) == 0);

    /* An owning String Ok (sub-project 2): the payload is the owning
     * header itself; the caller releases it. */
    cell_res_string_i64_t so = cell_res_string_i64_ok(cell_string_from_cstr("payload"));
    CHECK(so.ok && so.as.ok.len == 7);
    cell_string_free(&so.as.ok);
    cell_res_string_i64_t se = cell_res_string_i64_err(INT64_C(5000000000));
    CHECK(!se.ok && se.as.err == INT64_C(5000000000));

    /* An owning String Err (sub-project 3), and both sides owning. */
    cell_res_i64_string_t ee = cell_res_i64_string_err(cell_string_from_cstr("bad"));
    CHECK(!ee.ok && ee.as.err.len == 3);
    cell_string_free(&ee.as.err);
    cell_res_string_string_t bo = cell_res_string_string_ok(cell_string_from_cstr("yes"));
    cell_res_string_string_t be = cell_res_string_string_err(cell_string_from_cstr("no"));
    CHECK(bo.ok && bo.as.ok.len == 3 && !be.ok && be.as.err.len == 2);
    cell_string_free(&bo.as.ok);
    cell_string_free(&be.as.err);

    /* An owning String? (sub-project 4). */
    cell_opt_string_t os = cell_opt_string_some(cell_string_from_cstr("opt"));
    cell_opt_string_t on = cell_opt_string_none();
    CHECK(os.has_value && os.value.len == 3 && !on.has_value);
    cell_string_free(&os.value);

    /* The deprecated legacy names still compile for one runtime version. */
    cell_result_t legacy = cell_err(4);
    CHECK(!legacy.ok && legacy.error_code == 4);
}

/* ------------------------------------------------------------------------ */
/* Host intrinsics and weak bridge fallbacks                                 */
/* ------------------------------------------------------------------------ */

static void test_intrinsics(void) {
    /*
     * cell_print writes to stdout, so this asserts linkage and non-crashing
     * behavior rather than captured output. The false branch of cell_assert
     * aborts by design and is therefore not exercised here.
     */
    cell_print(cell_str_from_cstr("cell_rt self test"));
    cell_print(cell_str_empty());
    cell_println(cell_str_from_cstr("cell_rt self test (println)"));
    cell_assert(true);
    cell_assert_msg(true, cell_str_from_cstr("not reached"));
    CHECK(true);
}

static void test_weak_bridge_fallbacks(void) {
    /* cell_rt.cpp and CellBridge.swift are not linked into this harness, so
     * the weak stubs in cell_rt.c must be what resolves. */
    CHECK(cell_cxx_probe() == 0);
    CHECK(cell_swift_probe() == 0);
}

static void test_prelude_numeric(void) {
    CHECK(cell_int_from_int32(-3) == -3);
    CHECK(cell_int32_from_int(7).has_value && cell_int32_from_int(7).value == 7);
    CHECK(!cell_int32_from_int((int64_t)INT32_MAX + 1).has_value);
    CHECK(!cell_uint_from_int(-1).has_value);
    CHECK(cell_uint_from_int(5).value == 5);
    CHECK(!cell_int_from_uint((uint64_t)INT64_MAX + 1).has_value);
    CHECK(cell_int_from_uint(9).value == 9);
    CHECK(cell_float_from_int(2) == 2.0);
    CHECK(cell_int_from_float(2.9).value == 2);
    CHECK(!cell_int_from_float(NAN).has_value);
    CHECK(!cell_int_from_float(INFINITY).has_value);
    CHECK(!cell_int_from_float(1e300).has_value);
    CHECK(cell_float32_from_float(0.5) == 0.5f);
    CHECK(cell_float_from_float32(0.5f) == 0.5);
    CHECK(cell_byte_from_int(255).value == 255);
    CHECK(!cell_byte_from_int(256).has_value);
    CHECK(!cell_byte_from_int(-1).has_value);
    CHECK(cell_int_from_byte(200) == 200);
    CHECK(cell_abs_int(-4).value == 4);
    CHECK(!cell_abs_int(INT64_MIN).has_value);
    CHECK(cell_min_int(1, 2) == 1 && cell_max_int(1, 2) == 2);
    CHECK(cell_rem_int(7, 3).value == 1);
    CHECK(cell_rem_int(-7, 3).value == -1);
    CHECK(!cell_rem_int(1, 0).has_value);
    CHECK(!cell_rem_int(INT64_MIN, -1).has_value);
    CHECK(cell_abs_float(-1.5) == 1.5);
    CHECK(cell_min_float(1.0, 2.0) == 1.0 && cell_max_float(1.0, 2.0) == 2.0);
}

static void test_prelude_strings(void) {
    cell_str_t hi = cell_str_from_cstr("hi");
    cell_str_t hi2 = cell_str_from_cstr("hi");
    CHECK(cell_str_len(hi) == 2);
    CHECK(cell_str_eq(hi, hi2));
    cell_string_t cat = cell_str_concat(hi, cell_str_from_cstr("!"));
    CHECK(cat.len == 3 && memcmp(cat.ptr, "hi!", 3) == 0);
    cell_string_free(&cat);
    CHECK(cell_str_byte_at(hi, 1).value == 'i');
    CHECK(!cell_str_byte_at(hi, 2).has_value);
    CHECK(!cell_str_byte_at(hi, -1).has_value);
    cell_string_t n = cell_str_from_int(-42);
    CHECK(n.len == 3 && memcmp(n.ptr, "-42", 3) == 0);
    cell_string_free(&n);
    cell_string_t f = cell_str_from_float(1.5);
    CHECK(f.len == 3 && memcmp(f.ptr, "1.5", 3) == 0);
    cell_string_free(&f);
    cell_string_t t = cell_str_from_bool(true);
    CHECK(t.len == 4 && memcmp(t.ptr, "true", 4) == 0);
    cell_string_free(&t);
    cell_string_t v = cell_rt_version();
    CHECK(v.len > 0);
    cell_string_free(&v);
}

static void test_list_scalar_at(void) {
    cell_slice_t xs = cell_slice_alloc(sizeof(int64_t), 2);
    int64_t a = 40, b = -2;
    CHECK(cell_slice_push(&xs, sizeof(int64_t), &a));
    CHECK(cell_slice_push(&xs, sizeof(int64_t), &b));
    CHECK(cell_list_i64_at(xs, 0).has_value && cell_list_i64_at(xs, 0).value == 40);
    CHECK(cell_list_i64_at(xs, 1).value == -2);
    CHECK(!cell_list_i64_at(xs, 2).has_value);
    CHECK(!cell_list_i64_at(xs, -1).has_value);
    cell_slice_free(&xs);

    cell_slice_t fs = cell_slice_alloc(sizeof(double), 1);
    double f = 2.5;
    CHECK(cell_slice_push(&fs, sizeof(double), &f));
    CHECK(cell_list_f64_at(fs, 0).value == 2.5);
    CHECK(!cell_list_f64_at(fs, 1).has_value);
    cell_slice_free(&fs);

    cell_slice_t is = cell_slice_alloc(sizeof(int32_t), 1);
    int32_t i = 7;
    CHECK(cell_slice_push(&is, sizeof(int32_t), &i));
    CHECK(cell_list_i32_at(is, 0).value == 7);
    cell_slice_free(&is);

    cell_slice_t bs = cell_slice_alloc(sizeof(bool), 1);
    bool t = true;
    CHECK(cell_slice_push(&bs, sizeof(bool), &t));
    CHECK(cell_list_bool_at(bs, 0).has_value && cell_list_bool_at(bs, 0).value);
    CHECK(!cell_list_bool_at(bs, 9).has_value);
    cell_slice_free(&bs);
}

static void test_list_scalar_push(void) {
    cell_slice_t ints = cell_slice_empty();
    for (int64_t i = 0; i < 9; ++i) cell_list_i64_push(&ints, i * 11);
    CHECK(ints.len == 9 && ints.cap >= 9);
    CHECK(cell_list_i64_at(ints, 0).value == 0);
    CHECK(cell_list_i64_at(ints, 4).value == 44);
    CHECK(cell_list_i64_at(ints, 8).value == 88);
    cell_slice_free(&ints);

    cell_slice_t i32s = cell_slice_empty();
    cell_list_i32_push(&i32s, -123);
    CHECK(cell_list_i32_at(i32s, 0).value == -123);
    cell_slice_free(&i32s);

    cell_slice_t floats = cell_slice_empty();
    cell_list_f64_push(&floats, 2.5);
    CHECK(cell_list_f64_at(floats, 0).value == 2.5);
    cell_slice_free(&floats);

    cell_slice_t bools = cell_slice_empty();
    cell_list_bool_push(&bools, true);
    cell_list_bool_push(&bools, false);
    CHECK(cell_list_bool_at(bools, 0).value);
    CHECK(!cell_list_bool_at(bools, 1).value);
    cell_slice_free(&bools);
}

static void test_prelude_bytes_and_arc(void) {
    cell_slice_t xs = cell_bytes_empty();
    CHECK(cell_bytes_len(xs) == 0);
    cell_bytes_push(&xs, 7);
    cell_bytes_push(&xs, 9);
    CHECK(cell_bytes_len(xs) == 2);
    CHECK(cell_bytes_at(xs, 1).value == 9);
    CHECK(!cell_bytes_at(xs, 2).has_value);
    CHECK(cell_bytes_pop(&xs).value == 9);
    CHECK(cell_bytes_len(xs) == 1);
    cell_bytes_clear(&xs);
    CHECK(cell_bytes_len(xs) == 0);
    CHECK(!cell_bytes_pop(&xs).has_value);
    cell_slice_free(&xs);
    cell_slice_t ys = cell_bytes_with_capacity(16);
    CHECK(ys.cap >= 16 && ys.len == 0);
    cell_slice_free(&ys);

    cell_arc_t a = cell_arc_from_string(cell_string_from_cstr("x"));
    CHECK(cell_arc_count_string(a) == 1);
    /* count_string released `a`; rebuild for retain. */
    a = cell_arc_from_string(cell_string_from_cstr("x"));
    cell_arc_t b = cell_arc_retain_string(a);
    CHECK(cell_arc_count_string(b) == 1);
}

/* ------------------------------------------------------------------------ */

static void test_integer_shifts(void) {
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        const uint32_t width = widths[i];
        const uint64_t mask = width == 64 ? UINT64_MAX : (UINT64_C(1) << width) - 1;
        const uint64_t sign = UINT64_C(1) << (width - 1);
        CHECK(cell_bits_shl(UINT64_MAX, 0, width) == mask);
        CHECK(cell_bits_shr(UINT64_MAX, 0, width, false) == mask);
        CHECK(cell_bits_shr(UINT64_MAX, 0, width, true) == mask);
        CHECK(cell_bits_shl(1, width - 1, width) == sign);
        CHECK(cell_bits_shl(sign, 1, width) == 0);
        CHECK(cell_bits_shl(mask, 1, width) == (mask ^ 1));
        CHECK(cell_bits_shr(sign, width - 1, width, false) == 1);
        CHECK(cell_bits_shr(sign, width - 1, width, true) == mask);
        CHECK(cell_bits_shr(mask, width - 1, width, true) == mask);
        CHECK(cell_bits_shr(sign - 1, width - 1, width, true) == 0);
        CHECK(cell_bits_shr(sign, 1, width, true) == (sign | (sign >> 1)));
        CHECK(cell_bits_shr(0, width - 1, width, true) == 0);
    }
}

static void test_integer_division(void) {
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        const uint32_t width = widths[i];
        const uint64_t mask = width == 64 ? UINT64_MAX : (UINT64_C(1) << width) - 1;
        const uint64_t sign = UINT64_C(1) << (width - 1);
        const uint64_t m7 = UINT64_MAX - 6, m2 = UINT64_MAX - 1, m3 = UINT64_MAX - 2;
        /* Truncation toward zero; the remainder takes the dividend's sign. */
        CHECK(cell_int_div(7, 2, width, true) == 3 && cell_int_rem(7, 2, width, true) == 1);
        CHECK(cell_int_div(m7, 2, width, true) == (m3 & mask) && cell_int_rem(m7, 2, width, true) == mask);
        CHECK(cell_int_div(7, m2, width, true) == (m3 & mask) && cell_int_rem(7, m2, width, true) == 1);
        CHECK(cell_int_div(m7, m2, width, true) == 3 && cell_int_rem(m7, m2, width, true) == mask);
        CHECK(cell_int_div(sign, 1, width, true) == sign && cell_int_div(sign, sign, width, true) == 1);
        CHECK(cell_int_rem(sign, UINT64_MAX, width, true) == 0);
        CHECK(cell_int_div(mask, 2, width, false) == mask >> 1 && cell_int_rem(mask, 2, width, false) == 1);
        CHECK(cell_int_div(sign, mask, width, false) == 0 && cell_int_rem(sign, mask, width, false) == sign);
    }
}

typedef uint64_t (*int_op)(uint64_t, uint64_t, uint32_t, bool);

static void test_integer_arithmetic(void) {
    /* Every 8-bit pair whose exact result fits; the rest must panic. */
    for (int is_signed = 0; is_signed < 2; ++is_signed) {
        const int low = is_signed ? -128 : 0, high = is_signed ? 127 : 255;
        int wrong = 0;
        for (int a = low; a <= high; ++a) {
            for (int b = low; b <= high; ++b) {
                const uint64_t l = (uint64_t)(int64_t)a, r = (uint64_t)(int64_t)b;
                if (a + b >= low && a + b <= high) wrong += cell_int_add(l, r, 8, is_signed) != (uint8_t)(a + b);
                if (a - b >= low && a - b <= high) wrong += cell_int_sub(l, r, 8, is_signed) != (uint8_t)(a - b);
                if (a * b >= low && a * b <= high) wrong += cell_int_mul(l, r, 8, is_signed) != (uint8_t)(a * b);
            }
        }
        CHECK(wrong == 0);
    }
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        const uint32_t width = widths[i];
        const uint64_t mask = width == 64 ? UINT64_MAX : (UINT64_C(1) << width) - 1;
        const uint64_t min = UINT64_C(1) << (width - 1), max = min - 1;
        CHECK(cell_int_add(max, min, width, true) == mask);
        CHECK(cell_int_add(min, max, width, false) == mask);
        CHECK(cell_int_sub(UINT64_MAX, max, width, true) == min);
        CHECK(cell_int_sub(0, max, width, true) == min + 1);
        CHECK(cell_int_mul(min, 1, width, true) == min && cell_int_mul(max, UINT64_MAX, width, true) == min + 1);
        CHECK(cell_int_mul(mask, 1, width, false) == mask && cell_int_sub(mask, mask, width, false) == 0);
    }
}

#if CELL_RT_TEST_THREADS
static void expect_division_panic(bool rem, uint64_t left, uint64_t right, uint32_t width, bool is_signed) {
    const pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid < 0) return;
    if (pid == 0) {
        (void)freopen("/dev/null", "w", stderr);
        if (rem) (void)cell_int_rem(left, right, width, is_signed);
        else (void)cell_int_div(left, right, width, is_signed);
        _Exit(111); /* A returning invalid division is a failed refusal. */
    }
    int status = 0;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
    CHECK(waited == pid);
    if (waited == pid) CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
}

static void test_integer_division_panics(void) {
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        for (int is_signed = 0; is_signed < 2; ++is_signed) {
            expect_division_panic(false, 7, 0, widths[i], is_signed);
            expect_division_panic(true, 7, 0, widths[i], is_signed);
        }
        expect_division_panic(false, UINT64_C(1) << (widths[i] - 1), UINT64_MAX, widths[i], true);
    }
    expect_division_panic(false, 1, 1, 7, false);
}

static void expect_arithmetic_panic(int_op op, uint64_t left, uint64_t right, uint32_t width, bool is_signed) {
    const pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid < 0) return;
    if (pid == 0) {
        (void)freopen("/dev/null", "w", stderr);
        (void)op(left, right, width, is_signed);
        _Exit(111); /* A returning overflow is a failed refusal. */
    }
    int status = 0;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
    CHECK(waited == pid);
    if (waited == pid) CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
}

static void test_integer_arithmetic_panics(void) {
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        const uint32_t width = widths[i];
        const uint64_t mask = width == 64 ? UINT64_MAX : (UINT64_C(1) << width) - 1;
        const uint64_t min = UINT64_C(1) << (width - 1), max = min - 1;
        expect_arithmetic_panic(cell_int_add, max, 1, width, true);
        expect_arithmetic_panic(cell_int_add, min, UINT64_MAX, width, true);
        expect_arithmetic_panic(cell_int_sub, min, 1, width, true);
        expect_arithmetic_panic(cell_int_sub, 0, min, width, true);
        expect_arithmetic_panic(cell_int_mul, min, UINT64_MAX, width, true);
        expect_arithmetic_panic(cell_int_mul, max, 2, width, true);
        expect_arithmetic_panic(cell_int_add, mask, 1, width, false);
        expect_arithmetic_panic(cell_int_sub, 0, 1, width, false);
        expect_arithmetic_panic(cell_int_mul, mask, 2, width, false);
    }
    expect_arithmetic_panic(cell_int_add, 1, 1, 7, true);
}

static void expect_shift_panic(bool right, uint64_t count, uint32_t width) {
    const pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid < 0) return;
    if (pid == 0) {
        (void)freopen("/dev/null", "w", stderr);
        if (right) (void)cell_bits_shr(1, count, width, true);
        else (void)cell_bits_shl(1, count, width);
        _Exit(111); /* A returning invalid shift is a failed refusal. */
    }
    int status = 0;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
    CHECK(waited == pid);
    if (waited == pid) CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
}

static void test_integer_shift_panics(void) {
    const uint32_t widths[] = { 8, 16, 32, 64 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        expect_shift_panic(false, widths[i], widths[i]);
        expect_shift_panic(true, widths[i], widths[i]);
        expect_shift_panic(false, UINT64_MAX, widths[i]);
        expect_shift_panic(true, UINT64_MAX, widths[i]);
    }
    const uint32_t invalid[] = { 0, 7, 65, UINT32_MAX };
    for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); ++i) {
        expect_shift_panic(false, 0, invalid[i]);
        expect_shift_panic(true, 0, invalid[i]);
    }
}
#else
static void test_integer_division_panics(void) {
    fprintf(stderr, "cell_rt tests: division panic subprocess checks skipped (no POSIX fork)\n");
}

static void test_integer_arithmetic_panics(void) {
    fprintf(stderr, "cell_rt tests: arithmetic panic subprocess checks skipped (no POSIX fork)\n");
}

static void test_integer_shift_panics(void) {
    fprintf(stderr, "cell_rt tests: shift panic subprocess checks skipped (no POSIX fork)\n");
}
#endif

int main(void) {
    test_integer_shifts();
    test_integer_shift_panics();
    test_integer_division();
    test_integer_division_panics();
    test_integer_arithmetic();
    test_integer_arithmetic_panics();
    test_version();
    test_arena_alignment();
    test_arena_exhaustion();
    test_arena_overflow();
    test_arc_retain_release();
    test_arc_null_cases();
    test_arc_is_atomic();
    test_arc_from_string_roundtrip();
    test_arc_from_slice_roundtrip();
    test_arc_string_glue_frees_both_halves();
    test_arc_slice_glue_frees_both_halves();
    test_drop_glue_null_is_noop();
    test_str_views();
    test_owned_string();
    test_guarded_release();
    test_slice();
    test_optionals();
    test_result();
    test_intrinsics();
    test_weak_bridge_fallbacks();
    test_prelude_numeric();
    test_prelude_strings();
    test_list_scalar_at();
    test_list_scalar_push();
    test_prelude_bytes_and_arc();

    if (g_failures != 0) {
        fprintf(stderr, "cell_rt tests: %d/%d checks FAILED\n", g_failures, g_checks);
        return 1;
    }
    fprintf(stderr, "cell_rt tests: %d checks passed\n", g_checks);
    return 0;
}
