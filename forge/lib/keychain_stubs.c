/* keychain_stubs.c — macOS Keychain access for forge's credential store
   (credential_store.ml). See forgepm specs/2026-12-04-forge-login-key-expiry.md §14.3.

   Items are generic passwords in the user's login keychain, written with
   SecItemAdd and no explicit access object. On the file-based login keychain
   that gives the item the default ACL, which trusts only the application that
   created it: this forge binary. Any other process that asks for the secret,
   `security find-generic-password -w` included, makes macOS show the user an
   allow/deny prompt instead of handing it over silently.

   The secret travels only as OCaml string <-> CFData; it is never in argv or
   the environment of any process. On non-Apple platforms every call reports
   "unsupported" and credential_store.ml uses secret-tool instead. */

#include <string.h>
#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/alloc.h>

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

static CFStringRef cf_of_value(value v) {
  return CFStringCreateWithBytes(NULL, (const UInt8 *)String_val(v),
                                 (CFIndex)caml_string_length(v),
                                 kCFStringEncodingUTF8, false);
}

/* kSecClassGenericPassword + service + account. Caller releases. */
static CFMutableDictionaryRef item_query(value service, value account) {
  CFMutableDictionaryRef q = CFDictionaryCreateMutable(
      NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFStringRef s = cf_of_value(service);
  CFStringRef a = cf_of_value(account);
  CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
  CFDictionarySetValue(q, kSecAttrService, s);
  CFDictionarySetValue(q, kSecAttrAccount, a);
  CFRelease(s);
  CFRelease(a);
  return q;
}

CAMLprim value forge_keychain_supported(value unit) {
  (void)unit;
  return Val_true;
}

/* Replace any existing item, then add a fresh one. Re-adding (rather than
   SecItemUpdate) also resets the ACL to the forge binary doing the write. */
CAMLprim value forge_keychain_set(value service, value account, value label, value secret) {
  CAMLparam4(service, account, label, secret);
  CFMutableDictionaryRef q = item_query(service, account);
  OSStatus st = SecItemDelete(q);
  if (st == errSecSuccess || st == errSecItemNotFound) {
    CFStringRef l = cf_of_value(label);
    CFDataRef d = CFDataCreate(NULL, (const UInt8 *)String_val(secret),
                               (CFIndex)caml_string_length(secret));
    CFDictionarySetValue(q, kSecAttrLabel, l);
    CFDictionarySetValue(q, kSecValueData, d);
    st = SecItemAdd(q, NULL);
    CFRelease(l);
    CFRelease(d);
  }
  CFRelease(q);
  CAMLreturn(Val_int(st));
}

/* Returns (status, secret); secret is "" unless status = 0. */
CAMLprim value forge_keychain_get(value service, value account) {
  CAMLparam2(service, account);
  CAMLlocal2(res, str);
  CFMutableDictionaryRef q = item_query(service, account);
  CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
  CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
  CFTypeRef out = NULL;
  OSStatus st = SecItemCopyMatching(q, &out);
  CFRelease(q);
  if (st == errSecSuccess && out != NULL && CFGetTypeID(out) == CFDataGetTypeID()) {
    CFIndex n = CFDataGetLength((CFDataRef)out);
    str = caml_alloc_string((mlsize_t)n);
    memcpy((char *)Bytes_val(str), CFDataGetBytePtr((CFDataRef)out), (size_t)n);
  } else {
    if (st == errSecSuccess) st = errSecDecode;
    str = caml_copy_string("");
  }
  if (out != NULL) CFRelease(out);
  res = caml_alloc_tuple(2);
  Store_field(res, 0, Val_int(st));
  Store_field(res, 1, str);
  CAMLreturn(res);
}

CAMLprim value forge_keychain_delete(value service, value account) {
  CAMLparam2(service, account);
  CFMutableDictionaryRef q = item_query(service, account);
  OSStatus st = SecItemDelete(q);
  CFRelease(q);
  CAMLreturn(Val_int(st));
}

CAMLprim value forge_keychain_error_message(value status) {
  CAMLparam1(status);
  CAMLlocal1(res);
  CFStringRef msg = SecCopyErrorMessageString((OSStatus)Int_val(status), NULL);
  char buf[512];
  if (msg != NULL && CFStringGetCString(msg, buf, sizeof buf, kCFStringEncodingUTF8)) {
    res = caml_copy_string(buf);
  } else {
    snprintf(buf, sizeof buf, "OSStatus %d", Int_val(status));
    res = caml_copy_string(buf);
  }
  if (msg != NULL) CFRelease(msg);
  CAMLreturn(res);
}

#else /* not __APPLE__ */

#include <stdio.h>

#define UNSUPPORTED (-4) /* errSecUnimplemented */

CAMLprim value forge_keychain_supported(value unit) { (void)unit; return Val_false; }

CAMLprim value forge_keychain_set(value s, value a, value l, value d) {
  (void)s; (void)a; (void)l; (void)d;
  return Val_int(UNSUPPORTED);
}

CAMLprim value forge_keychain_get(value s, value a) {
  CAMLparam2(s, a);
  CAMLlocal1(res);
  res = caml_alloc_tuple(2);
  Store_field(res, 0, Val_int(UNSUPPORTED));
  Store_field(res, 1, caml_copy_string(""));
  CAMLreturn(res);
}

CAMLprim value forge_keychain_delete(value s, value a) {
  (void)s; (void)a;
  return Val_int(UNSUPPORTED);
}

CAMLprim value forge_keychain_error_message(value status) {
  CAMLparam1(status);
  char buf[64];
  snprintf(buf, sizeof buf, "keychain unsupported on this platform (%d)", Int_val(status));
  CAMLreturn(caml_copy_string(buf));
}

#endif
