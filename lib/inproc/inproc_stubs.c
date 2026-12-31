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
typedef void *(*answer_fn)(void *, void *);

static lit_fn str_new;
static dec_fn str_release;
static answer_fn answer;

typedef struct {
    char *name, *src, *out;
    size_t name_len, src_len, out_len;
} job;

/* The March call itself, on a thread of its own: the parser recurses deeper
   than an OCaml thread's stack allows. */
static void *run(void *p) {
    job *j = p;
    /* `answer` owns both arguments. */
    char *r = answer(str_new(j->name, (int64_t)j->name_len), str_new(j->src, (int64_t)j->src_len));
    int64_t len;
    memcpy(&len, r + 16, 8); /* march_string: header(16), len, data */
    j->out = malloc((size_t)len + 1);
    if (j->out) { memcpy(j->out, r + 24, (size_t)len); j->out_len = (size_t)len; }
    str_release(r);
    return NULL;
}

/* The library names the March runtime it was linked with, so opening it opens
   both, and `dlsym` on it finds the runtime's functions too. */
CAMLprim value inproc_open(value v_lib) {
    CAMLparam1(v_lib);
    void *lib = dlopen(String_val(v_lib), RTLD_NOW | RTLD_LOCAL);
    if (!lib) caml_failwith(dlerror());
    str_new = (lit_fn)dlsym(lib, "march_string_lit");
    str_release = (dec_fn)dlsym(lib, "march_decrc");
    answer = (answer_fn)dlsym(lib, "march_frontend_answer");
    void (*init)(void) = (void (*)(void))dlsym(lib, "march_frontend_init");
    if (!str_new || !str_release || !answer || !init) caml_failwith("inproc: missing symbol");
    init();
    CAMLreturn(Val_unit);
}

CAMLprim value inproc_answer(value v_stack, value v_name, value v_src) {
    CAMLparam3(v_stack, v_name, v_src);
    CAMLlocal1(res);
    job j = {0};
    j.name_len = caml_string_length(v_name);
    j.src_len = caml_string_length(v_src);
    j.name = malloc(j.name_len + 1);
    j.src = malloc(j.src_len + 1);
    if (!j.name || !j.src) caml_raise_out_of_memory();
    memcpy(j.name, String_val(v_name), j.name_len);
    memcpy(j.src, String_val(v_src), j.src_len);
    size_t stack = (size_t)Long_val(v_stack);
    pthread_attr_t a;
    pthread_t t;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, stack);
    caml_enter_blocking_section();
    int e = pthread_create(&t, &a, run, &j);
    if (e == 0) pthread_join(t, NULL);
    caml_leave_blocking_section();
    pthread_attr_destroy(&a);
    free(j.name);
    free(j.src);
    if (e) caml_failwith(strerror(e));
    if (!j.out) caml_raise_out_of_memory();
    res = caml_alloc_initialized_string(j.out_len, j.out);
    free(j.out);
    CAMLreturn(res);
}
