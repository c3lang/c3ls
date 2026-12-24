#ifndef ENUMS_H
#define ENUMS_H

enum sequential { SEQUENTIAL_A, SEQUENTIAL_B, SEQUENTIAL_C };
enum negative { NEGATIVE_LOW = -5, NEGATIVE_HIGH = 5 };
typedef enum { SPARSE_ONE = 1, SPARSE_TEN = 10, SPARSE_ELEVEN } sparse;
typedef enum _level { LEVEL_LOW, LEVEL_HIGH } Level;
enum flags { FLAGS_READ = 1 << 0, FLAGS_WRITE = 1 << 1, FLAGS_EXEC = 1 << 2, FLAGS_ALL = FLAGS_READ | FLAGS_WRITE | FLAGS_EXEC };
enum twins { TWINS_FIRST = 3, TWINS_SAME = 3, TWINS_NEXT };
enum { LOOSE_ONE = 1, LOOSE_LAST = 0x7fffffff };

struct with_enums { char c; enum sequential s; sparse list[2]; Level level; };

enum sequential next_sequential(enum sequential value);
sparse next_sparse(sparse value);

#endif
