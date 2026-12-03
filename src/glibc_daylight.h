// SPDX-License-Identifier: Apache-2.0 AND LicenseRef-Commons-Clause-1.0
// Off Windows, <time.h> declares the System V variable `int daylight` (tzset), and no namespace daylight can share a
// translation unit with it. So there the namespace is daylightcore, and `daylight` a macro for it: <time.h> is read
// first, under its own names (a later #include of it is a no-op), then every `daylight` in this code and its users'
// means the namespace. daylight.h includes this before anything else, so the include order of a user's file does not
// matter; the CMake build also puts it in front of every translation unit of the core (-include).
#pragma once
#ifndef _WIN32
#include <time.h>
#define daylight daylightcore
#endif
