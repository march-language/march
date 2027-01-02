/* Call the March frontend, a shared library, from OCaml.  See inproc.ml. */
#define CAML_NAME_SPACE
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/signals.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef void *(*lit_fn)(const char *, int64_t);
typedef void (*dec_fn)(void *);
typedef int (*answer_fn)(const void *, const void *, const void *, void **, void **);

static lit_fn str_new;
static dec_fn str_release;
static answer_fn answer;

typedef struct {
    char *entry, *name, *src, *out;
    size_t entry_len, name_len, src_len, out_len;
    int panicked; /* `out` is the panic's message */
} job;

/* The March call itself, on a thread of its own: the parser recurses deeper
   than an OCaml thread's stack allows. */
static void *run(void *p) {
    job *j = p;
    void *entry = str_new(j->entry, (int64_t)j->entry_len);
    void *name = str_new(j->name, (int64_t)j->name_len);
    void *src = str_new(j->src, (int64_t)j->src_len);
    void *result = NULL, *error = NULL;
    j->panicked = answer(entry, name, src, &result, &error);
    str_release(entry);
    str_release(name);
    str_release(src);
    char *r = j->panicked ? error : result;
    int64_t len;
    memcpy(&len, r + 16, 8); /* march_string: header(16), len, data */
    j->out = malloc((size_t)len + 1);
    if (j->out) { memcpy(j->out, r + 24, (size_t)len); j->out_len = (size_t)len; }
    str_release(r);
    return NULL;
}

/* One thread is kept for the calls that follow: a new one costs as much as
   parsing a small file, because its stack and its part of the allocator's heap
   start cold.  A call that finds it busy gets a thread of its own. */
static struct {
    pthread_mutex_t busy, m;
    pthread_cond_t cv;
    job *todo; /* set by the caller, cleared by the worker when it is done */
    int alive;
} worker = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, NULL, 0 };

static void *serve(void *p) {
    (void)p;
    pthread_mutex_lock(&worker.m);
    for (;;) {
        while (!worker.todo) pthread_cond_wait(&worker.cv, &worker.m);
        job *j = worker.todo;
        pthread_mutex_unlock(&worker.m);
        run(j);
        pthread_mutex_lock(&worker.m);
        worker.todo = NULL;
        pthread_cond_broadcast(&worker.cv);
    }
    return NULL;
}

/* A forked child (bin/proof_overlap.ml) has the memory of the worker but not
   the thread, and the locks as the parent left them. */
static void after_fork(void) {
    pthread_mutex_init(&worker.busy, NULL);
    pthread_mutex_init(&worker.m, NULL);
    pthread_cond_init(&worker.cv, NULL);
    worker.todo = NULL;
    worker.alive = 0;
}

static int start(pthread_t *t, void *(*body)(void *), void *arg, size_t stack) {
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, stack);
    int e = pthread_create(t, &a, body, arg);
    pthread_attr_destroy(&a);
    return e;
}

/* Run `j` off this thread and wait for it.  0, or an errno. */
static int call(job *j, size_t stack) {
    pthread_t t;
    int e = 0;
    if (pthread_mutex_trylock(&worker.busy)) {
        e = start(&t, run, j, stack);
        if (!e) pthread_join(t, NULL);
        return e;
    }
    if (!worker.alive) {
        e = start(&t, serve, NULL, stack);
        if (!e) { pthread_detach(t); worker.alive = 1; }
    }
    if (!e) {
        pthread_mutex_lock(&worker.m);
        worker.todo = j;
        pthread_cond_broadcast(&worker.cv);
        while (worker.todo) pthread_cond_wait(&worker.cv, &worker.m);
        pthread_mutex_unlock(&worker.m);
    }
    pthread_mutex_unlock(&worker.busy);
    return e;
}

/* The library has its own copy of the March runtime inside, and exports only
   what is looked up here. */
CAMLprim value inproc_open(value v_lib) {
    CAMLparam1(v_lib);
    void *lib = dlopen(String_val(v_lib), RTLD_NOW | RTLD_LOCAL);
    if (!lib) caml_failwith(dlerror());
    str_new = (lit_fn)dlsym(lib, "march_string_lit");
    str_release = (dec_fn)dlsym(lib, "march_decrc");
    answer = (answer_fn)dlsym(lib, "FrontLib_answer");
    if (!str_new || !str_release || !answer) caml_failwith("not a March frontend library");
    pthread_atfork(NULL, NULL, after_fork);
    CAMLreturn(Val_unit);
}

CAMLprim value inproc_answer(value v_stack, value v_entry, value v_name, value v_src) {
    CAMLparam4(v_stack, v_entry, v_name, v_src);
    CAMLlocal1(res);
    job j = {0};
    j.entry_len = caml_string_length(v_entry);
    j.name_len = caml_string_length(v_name);
    j.src_len = caml_string_length(v_src);
    j.entry = malloc(j.entry_len + 1);
    j.name = malloc(j.name_len + 1);
    j.src = malloc(j.src_len + 1);
    if (!j.entry || !j.name || !j.src) caml_raise_out_of_memory();
    memcpy(j.entry, String_val(v_entry), j.entry_len);
    memcpy(j.name, String_val(v_name), j.name_len);
    memcpy(j.src, String_val(v_src), j.src_len);
    size_t stack = (size_t)Long_val(v_stack);
    caml_enter_blocking_section();
    int e = call(&j, stack);
    caml_leave_blocking_section();
    free(j.entry);
    free(j.name);
    free(j.src);
    if (e) caml_failwith(strerror(e));
    if (!j.out) caml_raise_out_of_memory();
    res = caml_alloc_initialized_string(j.out_len, j.out);
    free(j.out);
    if (j.panicked) caml_failwith_value(caml_alloc_sprintf("the March frontend panicked: %s", String_val(res)));
    CAMLreturn(res);
}
