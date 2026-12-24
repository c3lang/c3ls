#ifndef EXTENSIONS_H
#define EXTENSIONS_H

struct __attribute__((packed)) packed { char c; int i; double d; };
struct __attribute__((packed, aligned(2))) packed_aligned { char c; int i; };
struct __attribute__((aligned(32))) aligned_record { char c; };
struct aligned_member { char c; int i __attribute__((aligned(8))); char end; };

#pragma pack(push, 2)
struct pack_two { char c; int i; double d; struct { char k; long l; } in; };
#pragma pack(pop)
struct after_pack { char c; double d; };

typedef int wide_int __attribute__((aligned(16)));
typedef wide_int wide_alias;
typedef long narrow_long __attribute__((aligned(2)));
typedef struct { int a; char b; } wide_record __attribute__((aligned(16)));
struct aligned_types { char c; wide_alias w; narrow_long n[2]; char d; wide_record r; char e; };
struct packed_member { char c; int i __attribute__((packed)); char d; long l; };
struct packed_inside {
	char c;
	union {
		struct { long major; char minor; void *pointer; } __attribute__((packed));
		short words[2];
	} __attribute__((packed));
	char end;
};
struct packed_bits { char c; unsigned a : 3; unsigned b : 13; } __attribute__((packed));

typedef float float4 __attribute__((vector_size(16)));
struct with_vector { char c; float4 v; };
struct zero_length { short count; long items[0]; };

enum big { BIG_TOP = 0x80000000u, BIG_ONE = 1 };
enum huge { HUGE_TOP = 1ULL << 40, HUGE_ONE = 1 };
struct enum_bits { enum big top; unsigned rest : 3; };

struct origin { int x; };
extern struct origin center;
extern __typeof__(center.x) offset;
struct typeof_members { char c; __typeof__(center) list[3]; __typeof__(&center) end; };
__typeof__(struct origin) shift(__typeof__(struct origin *) by);

int renamed(int value) __asm__("actual_symbol");
extern int renamed_variable __asm__("actual_variable");
extern __thread int per_thread;

typedef int _8bits;
struct _3d { _8bits _2; int cost$; };
int $dollar(struct _3d value);

#define INFINITE __builtin_inff()
#define NEGATIVE_INFINITE (-__builtin_inf())
#define BINARY 0b1010
enum { REPLACED = 4, KEPT = 5 };
#define REPLACED (REPLACED - 1)
#define KEPT KEPT
#define STATEMENT __extension__ 5

#endif
