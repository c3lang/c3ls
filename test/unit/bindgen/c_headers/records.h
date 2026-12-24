#ifndef RECORDS_H
#define RECORDS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct scalars { char c; short s; int i; long l; long long ll; float f; double d; bool b; void *p; long double ld; };
struct fixed { uint8_t a; int16_t b; uint32_t c; int64_t d; size_t e; ptrdiff_t f; };
struct arrays { char name[5]; int grid[2][3]; double last; };
struct point { int x; int y; };
struct nested { char tag; struct point at; struct { short a; long b; } named; struct point list[2]; };
struct unnamed { char kind; union { int i; double d; struct { char lo; char hi; }; }; char end; };
union value { char bytes[7]; short s; float f; };
struct holder { union value v; char after; };

struct bits { unsigned a : 1; unsigned : 7; unsigned b : 9; unsigned : 0; unsigned c : 3; int d : 5; bool e : 1; int tail; };
struct mixed_bits { char x; int a : 3; short y; unsigned b : 31; unsigned c : 2; char z; };
struct only_bits { unsigned low : 4; unsigned high : 12; };

struct over_aligned { char c; _Alignas(16) int i; short s; };
struct flexible { int count; double data[]; };
struct callbacks { int (*compare)(const void *, const void *); void (*handlers[3])(int); char end; };

typedef struct _item { struct _item *next; int value; } Item;
typedef struct { char c; int i; } First, Second;
struct hidden;
struct user { struct hidden *hidden; First first; Second second; };
struct same_name { char a; double b; };
typedef struct { short c; } same_name;
struct both_names { struct same_name first; same_name second; };

extern const struct bits some_bits;
extern const struct mixed_bits some_mixed_bits;
extern const struct only_bits some_only_bits;

#endif
