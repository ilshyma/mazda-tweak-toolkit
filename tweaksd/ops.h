#ifndef OPS_H
#define OPS_H

#include <sys/types.h>

#define OP_RESULT_FILE "/tmp/tweaksd_op_result.json"
#define OP_RESULT_KEEP 30

void ops_init(void);
int  ops_is_busy(void);
void ops_set_running(const char *op, const char *tweak_id, pid_t child);
void ops_check(void);
void ops_get_status(char *out, int outlen);
void ops_child_done(const char *result_json);

#endif
