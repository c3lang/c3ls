#ifndef DECLARATIONS_H
#define DECLARATIONS_H

/* Each kind of type in each place that a declaration can have it. */

struct leaf { int id; double weight; };
typedef int (*unary)(int);
typedef int binary(int, int);

extern struct { char tag; int value; } lone;
extern struct { short low; long high; } several[3], one_more;
extern struct { int id; struct { char c; double d; } inner; } *pointed;
extern union { int whole; char bytes[4]; } mixed;
extern struct { unsigned head : 3; unsigned rest : 13; short last; } packed_flags;
extern enum { MODE_OFF, MODE_ON = 5 } mode;
extern enum { STEP_ONE = 1, STEP_TWO } steps[2];
extern int unsized_list[];
extern const char unsized_text[];
extern int unsized_grid[][3];

typedef struct { char c; long n; } *leaf_pointer;
typedef struct { int x; } leaf_list[2];
typedef enum { TONE_LOW, TONE_HIGH } *tone_pointer;

struct members {
	struct { char a; int b; } *pointer;
	struct { short a; } list[2][3];
	enum { INSIDE_A, INSIDE_B } choice;
	int (*call)(int);
	int (*calls[2])(int);
	int (**indirect)(int);
	int (*(*chooser)(int))(int);
	unary named;
	binary *plain;
};

extern int (*callback)(int);
extern int (*callbacks[2])(int);
extern int (**callback_list)(int);
extern unary named_callbacks[2];
typedef int (*unary_pair[2])(int);
extern unary_pair pair_of_callbacks;

int (*choose(int which))(int);
int (*(*choose_chooser(void))(int which))(int);
int (*(*list_of_callbacks(void))[2])(int);
int run_all(int (*functions[])(int), int count, int value);
int run_nested(int (*outer)(int (*inner)(int), int), int value);
int run_function(int function(int), int value);
struct leaf *leaf_at(struct leaf leaves[2], int index);
const struct leaf *const *leaf_table(void);
int (*grid_row(int row))[3];

#endif
