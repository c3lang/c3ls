#include <stdarg.h>
#include <string.h>
#include "records.h"
#include "enums.h"
#include "functions.h"
#include "extensions.h"
#include "declarations.h"

const struct bits some_bits = { .a = 1, .b = 300, .c = 5, .d = -9, .e = true, .tail = 77 };
const struct mixed_bits some_mixed_bits = { .x = 1, .a = -3, .y = 1234, .b = 0x7ffffff1, .c = 2, .z = 9 };
const struct only_bits some_only_bits = { .low = 9, .high = 0xabc };

enum sequential next_sequential(enum sequential value) { return value + 1; }
sparse next_sparse(sparse value) { return value == SPARSE_ONE ? SPARSE_TEN : SPARSE_ELEVEN; }

struct pair swap_pair(struct pair p) { return (struct pair){ p.y, p.x }; }
struct reals double_reals(struct reals r) { return (struct reals){ r.a * 2, r.b * 2 }; }
struct floats rotate_floats(struct floats f) { return (struct floats){ f.y, f.z, f.x }; }
struct large reverse_large(struct large l) { return (struct large){ { l.values[4], l.values[3], l.values[2], l.values[1], l.values[0] } }; }
struct tiny next_tiny(struct tiny t) { return (struct tiny){ (char)(t.c + 1) }; }
union number half_number(union number n) { return (union number){ .d = n.d / 2 }; }
long sum_many(char a, short b, int c, long d, unsigned char e, bool f, int g, int h, int i) { return a + b + c + d + e + f + g * 2 + h * 3 + i * 4; }
double mix(int a, float b, long c, double d) { return a + b * 2 + (double)c * 3 + d * 4; }
bool negate(bool value) { return !value; }
signed char signed_result(int value) { return (signed char)value; }
unsigned short unsigned_result(int value) { return (unsigned short)value; }
int apply(operation op, int a, int b) { return op(a, b); }
int sum_grid(int grid[2][3]) { return grid[0][0] + 2 * grid[0][2] + 3 * grid[1][0] + 4 * grid[1][2]; }
int length(const char *text) { return (int)strlen(text); }
int status(struct status *status) { return status->code; }
int getValue(void) { return 1; }
int get_value(void) { return 2; }
int fn(int module, int import) { return module - import; }

int sum_variadic(int count, ...)
{
	va_list values;
	va_start(values, count);
	int sum = 0;
	while (count-- > 0) sum += va_arg(values, int);
	va_end(values);
	return sum;
}

int counter = 11;
int table[3] = { 1, 2, 3 };
const char *const greeting = "hello";

struct origin center = { 21 };
int offset = 22;
struct origin shift(struct origin *by) { return (struct origin){ by->x + center.x }; }
int renamed(int value) { return value * 3; }
int renamed_variable = 23;
__thread int per_thread = 24;
int $dollar(struct _3d value) { return value._2 * value.cost$; }

static int add_one(int value) { return value + 1; }
static int add_two(int value) { return value + 2; }
static unary choose_by_number(int which) { return which == 2 ? add_two : add_one; }

__typeof__(lone) lone = { 'l', 31 };
__typeof__(several) several = { { 1, 2 }, { 3, 4 }, { 5, 6 } };
__typeof__(one_more) one_more = { 7, 8 };
static __typeof__(*pointed) pointed_object = { 9, { 'p', 1.5 } };
__typeof__(pointed) pointed = &pointed_object;
__typeof__(mixed) mixed = { 0x01020304 };
__typeof__(packed_flags) packed_flags = { 5, 4000, -3 };
__typeof__(mode) mode = MODE_ON;
__typeof__(steps) steps = { STEP_TWO, STEP_ONE };
int unsized_list[] = { 10, 20, 30, 40 };
const char unsized_text[] = "unsized";
int unsized_grid[][3] = { { 1, 2, 3 }, { 4, 5, 6 } };

int (*callback)(int) = add_one;
int (*callbacks[2])(int) = { add_one, add_two };
int (**callback_list)(int) = callbacks;
unary named_callbacks[2] = { add_two, add_one };
unary_pair pair_of_callbacks = { add_one, add_two };

int (*choose(int which))(int) { return choose_by_number(which); }
int (*(*choose_chooser(void))(int which))(int) { return choose_by_number; }
int (*(*list_of_callbacks(void))[2])(int) { return &callbacks; }
int run_all(int (*functions[])(int), int count, int value)
{
	for (int i = 0; i < count; i++) value = functions[i](value) * 2;
	return value;
}
int run_nested(int (*outer)(int (*inner)(int), int), int value) { return outer(add_two, value); }
int run_function(int function(int), int value) { return function(value); }

static struct leaf leaf_object = { 12, 2.5 };
static const struct leaf *const leaf_pointers[2] = { &leaf_object, &leaf_object };
static int grid_rows[2][3] = { { 1, 2, 3 }, { 4, 5, 6 } };
struct leaf *leaf_at(struct leaf leaves[2], int index) { return &leaves[index]; }
const struct leaf *const *leaf_table(void) { return leaf_pointers; }
int (*grid_row(int row))[3] { return &grid_rows[row]; }
