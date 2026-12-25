#ifndef _TB_COMPAT_BLUETOOTH_H
#define _TB_COMPAT_BLUETOOTH_H
#include <endian.h>
#include <stdint.h>
#ifndef htobs
#define htobs(d) htole16(d)
#endif
#ifndef htobl
#define htobl(d) htole32(d)
#endif
#ifndef btohs
#define btohs(d) le16toh(d)
#endif
#ifndef btohl
#define btohl(d) le32toh(d)
#endif
#endif
