#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>
#include "ops.h"
#include "tweaks.h"

static struct {
    int busy;
    char op[32];
    char tweak_id[64];
    pid_t child_pid;
    time_t started;
    /* last completed result (kept briefly for polling) */
    int has_result;
    char result[4096];
    char done_op[32];
    char done_tweak[64];
    time_t finished;
} st;

void ops_init(void) {
    memset(&st, 0, sizeof(st));
    unlink(OP_RESULT_FILE);
}

static void reap_child(void) {
    if (!st.busy || st.child_pid <= 0) return;
    int wstatus;
    pid_t w = waitpid(st.child_pid, &wstatus, WNOHANG);
    if (w <= 0) return;

    st.busy = 0;
    st.has_result = 1;
    snprintf(st.done_op, sizeof(st.done_op), "%s", st.op);
    snprintf(st.done_tweak, sizeof(st.done_tweak), "%s", st.tweak_id);
    st.finished = time(NULL);
    st.result[0] = '\0';

    FILE *f = fopen(OP_RESULT_FILE, "r");
    if (f) {
        int n = fread(st.result, 1, sizeof(st.result) - 1, f);
        st.result[n] = '\0';
        while (n > 0 && (st.result[n-1] == '\n' || st.result[n-1] == '\r'))
            st.result[--n] = '\0';
        fclose(f);
        unlink(OP_RESULT_FILE);
    } else {
        int ok = WIFEXITED(wstatus) && WEXITSTATUS(wstatus) == 0;
        snprintf(st.result, sizeof(st.result),
                 "{\"ok\":%s}", ok ? "true" : "false");
    }
}

int ops_is_busy(void) {
    if (st.busy) reap_child();
    return st.busy;
}

void ops_set_running(const char *op, const char *tweak_id, pid_t child) {
    st.busy = 1;
    snprintf(st.op, sizeof(st.op), "%s", op);
    snprintf(st.tweak_id, sizeof(st.tweak_id), "%s", tweak_id ? tweak_id : "");
    st.child_pid = child;
    st.started = time(NULL);
    st.has_result = 0;
}

void ops_check(void) { reap_child(); }

void ops_child_done(const char *result_json) {
    FILE *f = fopen(OP_RESULT_FILE, "w");
    if (f) {
        fputs(result_json, f);
        fputc('\n', f);
        fclose(f);
    }
    _exit(0);
}

void ops_get_status(char *out, int outlen) {
    reap_child();

    if (st.has_result && !st.busy &&
        time(NULL) - st.finished > OP_RESULT_KEEP)
        st.has_result = 0;

    if (st.busy) {
        char esc_op[64], esc_id[128];
        json_escape(st.op, esc_op, sizeof(esc_op));
        json_escape(st.tweak_id, esc_id, sizeof(esc_id));
        if (st.tweak_id[0])
            snprintf(out, outlen,
                     "{\"busy\":true,\"op\":\"%s\",\"tweak_id\":\"%s\"}",
                     esc_op, esc_id);
        else
            snprintf(out, outlen,
                     "{\"busy\":true,\"op\":\"%s\"}", esc_op);
    } else if (st.has_result) {
        char esc_op[64], esc_id[128];
        json_escape(st.done_op, esc_op, sizeof(esc_op));
        json_escape(st.done_tweak, esc_id, sizeof(esc_id));
        snprintf(out, outlen,
                 "{\"busy\":false,\"last_op\":\"%s\",\"tweak_id\":\"%s\","
                 "\"last_result\":%s}",
                 esc_op, esc_id, st.result);
    } else {
        snprintf(out, outlen, "{\"busy\":false}");
    }
}
