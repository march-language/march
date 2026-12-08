/* hcr_stub_long_name.h -- a function name longer than 255 characters, shared
 * by the stub patch (hcr_stub_so.c, which exports and declares it) and the
 * reload test (test_reload_activate4.c, "new-slots" mode).  Large programs
 * generate names of 300 to 500 characters; the reload server once parsed
 * names into 256-byte buffers and refused them with a misleading error.
 *
 * HCR_LONG_NAME is "long_name_x" doubled six times: 64 copies, 704
 * characters, a valid C identifier (the patch's symbol is the slot name). */
#ifndef HCR_STUB_LONG_NAME_H
#define HCR_STUB_LONG_NAME_H
#define HCR_LN_CAT(x) x##x
#define HCR_LN_DBL(x) HCR_LN_CAT(x)
#define HCR_LONG_NAME \
    HCR_LN_DBL(HCR_LN_DBL(HCR_LN_DBL(HCR_LN_DBL(HCR_LN_DBL(HCR_LN_DBL(long_name_x))))))
#define HCR_LN_STR1(x) #x
#define HCR_LN_STR(x) HCR_LN_STR1(x)
#define HCR_LONG_NAME_STR HCR_LN_STR(HCR_LONG_NAME)
#define HCR_LONG_NAME_LEN 704
/* Its ABI hash in the stub's __march_hcr_sigs table. */
#define HCR_LONG_SIG "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
#endif
