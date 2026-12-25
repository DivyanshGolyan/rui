// Zig 0.17.1: the incremental ELF linker does not resolve common symbols from
// archives, so OpenSSL's common OPENSSL_ia32cap_P needs a strong definition.
#include "internal/cryptlib.h"

__attribute__((visibility("hidden"))) unsigned int OPENSSL_ia32cap_P[OPENSSL_IA32CAP_P_MAX_INDEXES];
