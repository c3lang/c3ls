#ifndef FUNCTIONS_H
#define FUNCTIONS_H

#include <stdbool.h>

struct pair { int x; int y; };
struct reals { float a; double b; };
struct floats { float x; float y; float z; };
struct large { long values[5]; };
struct tiny { char c; };
union number { int i; double d; };
struct status { int code; };
typedef int (*operation)(int, int);

struct pair swap_pair(struct pair p);
struct reals double_reals(struct reals r);
struct floats rotate_floats(struct floats f);
struct large reverse_large(struct large l);
struct tiny next_tiny(struct tiny t);
union number half_number(union number n);
long sum_many(char a, short b, int c, long d, unsigned char e, bool f, int g, int h, int i);
double mix(int a, float b, long c, double d);
int sum_variadic(int count, ...);
bool negate(bool value);
signed char signed_result(int value);
unsigned short unsigned_result(int value);
int apply(operation op, int a, int b);
int sum_grid(int grid[2][3]);
int length(const char *text);

int status(struct status *status);
int getValue(void);
int get_value(void);
int fn(int module, int import);

extern int counter;
extern int table[3];
extern const char *const greeting;

#endif
