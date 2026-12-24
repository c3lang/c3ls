#ifndef CONSTANTS_H
#define CONSTANTS_H

#include <float.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>

typedef struct { int8_t a; int16_t b[3]; float f; double d; } record;
typedef struct { record r[2]; union { int i; float f; } u; struct { short x; short y; } p; } deep;
typedef uint8_t byte;
typedef void *handle;
typedef void (*destructor)(void *);
enum kind { KIND_A = -1, KIND_B = 5 };

#define DECIMAL 42
#define HEXADECIMAL 0xFFu
#define OCTAL 0755
#define SMALLEST_INT INT_MIN
#define LARGEST_U64 UINT64_MAX
#define SMALLEST_I64 INT64_MIN
#define TOP_BIT (1u << 31)
#define ALL_BITS (~0u)
#define NARROWED ((int8_t)-1)
#define TRUNCATED ((byte)300)
#define SHIFTED_DOWN (-8 >> 1)
#define DIVIDED (-7 / 2)
#define REMAINDER (-7 % 3)
#define PRECEDENCE (1 | 2 + 3 << 1 & 6)
#define CHOSEN (1 ? 2 : 3)
#define COMPARED (3 > 2)
#define ENUMERATOR KIND_B
#define TYPE_SIZE sizeof(record)
#define MEMBER_OFFSET offsetof(record, d)
#define LETTER 'a'
#define NEWLINE '\n'

#define PI 3.14159265358979323846
#define TWO_PI (2 * PI)
#define ONE_THIRD (1.0f / 3)
#define NEGATIVE_ZERO (-0.0)
#define NO_LEADING_DIGIT .5
#define NO_TRAILING_DIGIT 1.
#define HEXADECIMAL_FLOAT 0x1.8p3
#define LARGEST_FLOAT FLT_MAX
#define LARGEST_DOUBLE DBL_MAX
#define SMALLEST_DOUBLE DBL_MIN
#define MIXED_TYPES (1 + 2.5f)

#define TEXT "tab\tquote\"octal\001hex\x7f"
#define JOINED "a" "b" "1"
#define EMPTY_TEXT ""

#define NO_HANDLE ((handle)0)
#define INVALID_HANDLE ((handle)(intptr_t)-1)
#define TRANSIENT ((destructor)-1)
#define REGISTER ((volatile uint32_t *)0x40021000)

static const int8_t LOWEST = -128;
static const float ROUNDED = 1.0 / 3;
static const record RECORD = { -128, { -1, 2, 3 }, 1.0f / 3, 1e300 };
static const deep DEEP = { { { 1, { 2, 3, 4 }, 5, 6 }, { 7, { 8, 9, 10 }, 11, 12 } }, { .f = 8 }, { 9, 10 } };
static const int GRID[2][3] = { { 1, 2, 3 }, { 4 } };
static const int GAPS[6] = { [2] = 5, [4] = 7 };
static const double DOUBLES[] = { 1, 1.0f / 3, -0.0, 1e-300 };
static const uint8_t BYTES[] = { 0xff, 'a', 1 + 2, sizeof(int) };
static const int COMPUTED[] = { 1 << 4, ~0, sizeof(record), 5 / 2, 3 > 2, !0, 1 ? 7 : 8 };
static const long long WIDE[] = { 1u << 31, -1, 0x7fffffffffffffff };
static const handle HANDLES[] = { (handle)(intptr_t)-2, 0 };

#endif
